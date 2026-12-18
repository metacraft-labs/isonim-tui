## fasthtml/ask/lookup.nim — one question by id, whatever state it is in.
##
## The web server's `GET /api/question/<id>` and the terminal client's
## offline mode (`fasthtml-ask client`, the server unreachable) both answer
## "what is question <id> now?" here, from the same rules:
##
## - **answered**: `answers/<id>.json` exists (the answer file is the
##   truth: the core drops the question at its next scan);
## - **pending**: the core lists it (a held send is still pending, with
##   `held: true`), or, without a core, `queue/<id>/request.json` exists;
## - **withdrawn**: `withdrawn/<id>/` exists;
## - **triage**: `triage/<id>/` exists (the manager's; never in the queue);
## - **not_found**: none of these, or an id outside the protocol's pattern.
##
## Whatever the state, the question's content is loaded from the first of
## `queue/`, `resolved/`, `withdrawn/`, `triage/` that holds it, so an
## answered or withdrawn question still shows its page and its referenced
## files. The record carries the recorded answer, its delivery (the last
## `notify.*` event) and, for a withdrawn question, when and why, from the
## end of `events.jsonl`. Nothing here writes anything.

import std/[json, options, os, strutils, tables]
import ./store, ./question, ./core

type
  LookupStatus* = enum
    lsPending = "pending", lsAnswered = "answered", lsWithdrawn = "withdrawn",
    lsTriage = "triage", lsNotFound = "not_found"

  Lookup* = object
    id*: string
    status*: LookupStatus
    location*: string        ## the directory the content came from: queue, resolved, withdrawn, triage, or ""
    question*: Question      ## the content; nil when there is none or it cannot be read
    problem*: string         ## why there is no content (an unreadable request.json, …)
    answer*: JsonNode        ## `answers/<id>.json`; nil when there is none
    pendingInCore*: bool     ## the question came from the core (held, drafts and all)
    events*: seq[JsonNode]   ## its `events.jsonl` records, oldest first

  LookupCache* = Table[string, Question]
    ## Content loaded for questions that are not pending, by id; reused
    ## while its location and page stamp are the same.

proc loadContent(store: Store; id, dir: string; cache: ptr LookupCache;
                 problem: var string): Question =
  if cache != nil and cache[].hasKey(id):
    let q = cache[][id]
    if q.qd.dir == dir and pageStampOf(dir, q.request) == q.pageStamp and
       commentsStampOf(dir) == q.commentsStamp:
      return q
  try:
    result = loadPage(store.loadQuestionAt(id, dir))
  except StoreError, OSError, IOError:
    problem = getCurrentExceptionMsg()
    return nil
  if cache != nil:
    if cache[].len >= 64: cache[].clear()
    cache[][id] = result

proc lookupQuestion*(store: Store; id: string; core: AskCore = nil;
                     cache: ptr LookupCache = nil): Lookup =
  ## What `id` is now (module doc). `core`: the running app's state (nil in
  ## the client's offline mode, which reads the directory only).
  result = Lookup(id: id, status: lsNotFound)
  if not isValidId(id):
    result.problem = "not a question id"
    return
  let answered = store.isAnswered(id)
  var q: Question = nil
  if core != nil and not answered:
    q = core.find(id)
    if q == nil and fileExists(store.questionDir(id) / "request.json") and
       not store.isWithdrawn(id):
      # Written since the last scan (they run every 500 ms): look now.
      core.rescan()
      q = core.find(id)
  let (location, dir) = store.locateQuestion(id)
  result.location = location
  if q != nil:
    result.status = lsPending
    result.question = q
    result.pendingInCore = true
  elif answered:
    result.status = lsAnswered
    let a = store.readAnswer(id)
    if a.isSome: result.answer = a.get
  elif location == "withdrawn" or store.isWithdrawn(id):
    result.status = lsWithdrawn
  elif location == "triage":
    result.status = lsTriage
  elif location == "queue" and core == nil:
    result.status = lsPending
  elif location == "resolved":
    # Moved out of triage by its manager's answer, its answer file missing.
    result.status = lsAnswered
  elif location == "queue":
    # The core could not load it: the scan names why on the status line.
    for (name, why) in core.invalid:
      if name == id: result.problem = why
    if result.problem.len == 0: result.problem = "the queue entry cannot be loaded"
    return
  else:
    return
  if result.question == nil and dir.len > 0:
    var problem = ""
    result.question = loadContent(store, id, dir, cache, problem)
    result.problem = problem
  result.events = store.questionEvents(id)

proc lastEvent(l: Lookup; names: openArray[string]): JsonNode =
  for i in countdown(l.events.high, 0):
    let e = l.events[i]
    if e{"event"}.getStr in names: return e
  nil

proc detailText(e: JsonNode): string =
  ## An event's `detail` as text: this app writes strings, the asking side
  ## objects (`{"error": …}`, `{"note": …}`, …).
  let d = e{"detail"}
  if d == nil: return ""
  case d.kind
  of JString: d.str
  of JNull: ""
  of JObject:
    for k in ["note", "reason", "error", "detail", "outcome", "message"]:
      if d.hasKey(k) and d[k].kind == JString and d[k].str.len > 0: return d[k].str
    $d
  else: $d

proc deliveryJson*(l: Lookup): JsonNode =
  ## The answer's delivery to the asker: the last `notify.delivered` /
  ## `notify.failed` event (`--on-answer-cmd`, or the asking side's own
  ## delivery), else `pending` while no attempt is recorded.
  let e = l.lastEvent(["notify.delivered", "notify.failed"])
  if e == nil: return %*{"status": "pending"}
  %*{"status": (if e{"event"}.getStr == "notify.delivered": "delivered" else: "failed"),
     "at": e{"ts"}.getStr, "detail": detailText(e)}

proc fileUrl(id, src: string): string = "api/question/" & id & "/" & src

proc recordJson*(l: Lookup; store: Store; core: AskCore = nil): JsonNode =
  ## The JSON of `GET /api/question/<id>`: the status, the question's
  ## metadata and content, and what its state adds (the recorded answer and
  ## its delivery; when and why it was withdrawn). A pending question also
  ## carries everything `GET /api/questions/<id>` does (held, draft, …).
  result = %*{"id": l.id, "status": $l.status, "location": l.location}
  let q = l.question
  if q != nil:
    let req = q.request
    if l.pendingInCore and core != nil:
      for k, v in core.questionDetailJson(q): result[k] = v
      if core.isHeld(q.id): result["remaining_ms"] = %int(core.remaining(q.id) * 1000)
    else:
      result["title"] = %q.title
      result["type"] = %q.qtype
      result["portable"] = %q.portable
      result["scripted"] = %q.scripted
      result["revision"] = %req.revision
      result["updated_at"] = %req.updatedAt
      result["comments"] = q.commentsJson
      result["referenced_files_rejected"] = q.rejectedFilesJson
      result["choice_fields"] = %q.choiceFields
      let o = if core != nil: core.overrides
              else: (let r = store.readOverrides(); if r.ok: r.overrides else: PriorityOverrides())
      let p = resolve(o, req)
      result["ah_session_id"] = %req.ahSessionId
      result["session_priority"] = %($p.session)
      result["session_priority_source"] = %($p.source)
      result["priority_boost"] = %p.boostRequested
      result["boost_reason"] = %p.boostReason
      result["effective_priority"] = %($p.effective)
      result["boosted"] = %p.boosted
      result["priority_explanation"] = %p.explanation
      result["blocking"] = %p.blocking     # FHA-AREQ20: no thread, no comment strip
      result["held"] = %false
    result["priority"] = result{"session_priority"}
    result.addOrigin(req)               # asker, manager, ah_session_id, origin (FHA-AREQ25)
    result["created_at"] = %req.createdAt
    result["prompt"] = %req.prompt
    # Every referenced file, served for any state by
    # `GET /api/question/<id>/files/<name>`.
    var files = newJArray()
    for f in q.files:
      var j = refFileJson(f.meta)
      j["available"] = %(f.path.len > 0)
      if f.problem.len > 0: j["problem"] = %f.problem
      j["url"] = %fileUrl(l.id, f.meta.src)
      files.add j
    result["files"] = files
    if not l.pendingInCore: result["referenced_files"] = files
    result["html"] = %q.html
    result["page_url"] = %("q/" & l.id & "/")
    result["request"] = (if req.raw != nil: req.raw else: newJObject())
  if l.problem.len > 0: result["problem"] = %l.problem
  case l.status
  of lsAnswered:
    let a = l.answer
    if a != nil and a.kind == JObject:
      result["answered_at"] = %a{"answered_at"}.getStr
      result["surface"] = %a{"surface"}.getStr
      result["answered_by"] = %a{"answered_by"}.getStr
      result["answer"] = %*{"response": (if a.hasKey("response"): a["response"] else: newJNull()),
                            "values": (if a.hasKey("values"): a["values"] else: newJNull()),
                            "comment": a{"comment"}.getStr,
                            "revision": (if a.hasKey("revision"): a["revision"] else: newJNull())}
    else:
      let e = l.lastEvent(["question.answered"])
      result["answered_at"] = %(if e != nil: e{"ts"}.getStr else: "")
      result["surface"] = %""
      result["answered_by"] = %""
      result["answer"] = newJNull()
    result["delivery"] = l.deliveryJson
  of lsWithdrawn:
    let e = l.lastEvent(["question.withdrawn"])
    result["withdrawn_at"] = %(if e != nil: e{"ts"}.getStr else: "")
    result["withdrawn_note"] = %(if e != nil: detailText(e) else: "")
  else: discard

proc questionRecord*(store: Store; id: string; core: AskCore = nil;
                     cache: ptr LookupCache = nil): JsonNode =
  ## `lookupQuestion` then `recordJson`.
  let l = lookupQuestion(store, id, core, cache)
  l.recordJson(store, core)
