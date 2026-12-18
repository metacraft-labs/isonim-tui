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
##
## **Partial ids** (FHA-AREQ26): `resolveQuestionId` finds the questions
## whose id contains a typed part of one (`2230a1`), in every state, for
## `GET /api/questions/resolve`, the terminal's `Ctrl+K` prompt and
## `fasthtml-ask client <id-or-partial>`.

import std/[algorithm, json, options, os, sets, strutils, tables, uri]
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

# ----------------------------------------------------------------------------
# Partial ids (FHA-AREQ26)
# ----------------------------------------------------------------------------

const MaxResolveMatches* = 20

type
  ResolveMatch* = object
    id*: string
    status*: string             ## pending | held | answered | withdrawn | triage
    title*: string
    originLabel*: string
    createdAt*: string
    updatedAt*: string
    effectivePriority*: string  ## "" when not pending
    rank: PriorityInfo

  ResolveResult* = object
    raw*: string                ## the text as typed or pasted
    query*: string              ## the id or part of one taken from it ("" when none)
    valid*: bool                ## false: empty, or characters outside `[A-Za-z0-9._-]`
    exact*: bool                ## one question's whole id, ignoring case
    total*: int                 ## every match (`matches` holds at most `MaxResolveMatches`)
    matches*: seq[ResolveMatch]

  ResolveMeta = object
    stamp: string
    title, originLabel, createdAt, updatedAt: string
    req: Request
    ok: bool

  ResolveCache* = Table[string, ResolveMeta]
    ## `request.json` metadata of questions that are not pending, by path;
    ## reused while the file's stamp is the same.

const
  OpenChars = ["`", "'", "\"", "\u201C", "\u201D", "\u2018", "\u2019", "<", "(", "["]
  CloseChars = ["`", "'", "\"", "\u201C", "\u201D", "\u2018", "\u2019", ">", ")", "]",
                ".", ",", ";", ":", "!"]

proc trimPaste(s: string): string =
  ## `s` without the whitespace, quotes, backticks, brackets around it and
  ## the punctuation after it (a paste from a chat or a log).
  result = s
  var changed = true
  while changed and result.len > 0:
    changed = false
    let t = result.strip
    if t.len != result.len:
      result = t
      changed = true
    for o in OpenChars:
      if result.startsWith(o):
        result = result[o.len .. ^1]
        changed = true
    for c in CloseChars:
      if result.endsWith(c):
        result = result[0 ..< result.len - c.len]
        changed = true

proc isQidAt(s: string; i: int): bool =
  ## `q-YYYYMMDDTHHMMSS-xxxxxx` (lower-case hex) starts at `s[i]`.
  const n = "q-20261218T115459-2230a1".len
  if i + n > s.len or s[i] != 'q' or s[i + 1] != '-': return false
  for k in 0 ..< 8:
    if s[i + 2 + k] notin Digits: return false
  if s[i + 10] != 'T': return false
  for k in 0 ..< 6:
    if s[i + 11 + k] notin Digits: return false
  if s[i + 17] != '-': return false
  for k in 0 ..< 6:
    if s[i + 18 + k] notin {'0'..'9', 'a'..'f'}: return false
  true

proc idQuery*(text: string): tuple[query: string, fromUrl: bool] =
  ## The id, or part of one, that `text` names: in a URL the `q` query
  ## parameter, else the segment after `/question/`, else the first
  ## `q-YYYYMMDDTHHMMSS-xxxxxx` in the text, else the trimmed text itself
  ## (§5.4 Go to). `fromUrl`: it came out of a URL or a longer text, where
  ## a whole id was meant. Not checked against the id pattern here.
  var t = trimPaste(text)
  if t.len == 0: return ("", false)
  var i = -1
  for key in ["?q=", "&q="]:
    let k = t.find(key)
    if k >= 0 and (i < 0 or k < i): i = k
  if i >= 0:
    var e = i + 3
    while e < t.len and t[e] notin {'&', '#', ' ', '\t', '\n', '\r'}: inc e
    var v = t[i + 3 ..< e]
    try: v = decodeUrl(v, decodePlus = false)
    except CatchableError: discard
    return (trimPaste(v), true)
  let qi = t.find("/question/")
  if qi >= 0:
    var e = qi + "/question/".len
    while e < t.len and t[e] notin {'/', '?', '#', ' ', '\t', '\n', '\r'}: inc e
    return (trimPaste(t[qi + "/question/".len ..< e]), true)
  for k in 0 ..< t.len:
    if isQidAt(t, k):
      let whole = k == 0 and t.len == "q-20261218T115459-2230a1".len
      return (t[k ..< k + "q-20261218T115459-2230a1".len], not whole)
  (t, false)

proc readMeta(path: string; id: string; cache: ptr ResolveCache): ResolveMeta =
  let stamp = statStamp(path)
  if cache != nil and cache[].hasKey(path) and cache[][path].stamp == stamp:
    return cache[][path]
  result = ResolveMeta(stamp: stamp, title: id)
  try:
    if stamp != "-" and getFileSize(path) <= MaxRequestBytes:
      let r = parseRequest(readFile(path), id)
      result = ResolveMeta(stamp: stamp, title: r.title, originLabel: r.originLabel,
                           createdAt: r.createdAt, updatedAt: r.updatedAt, req: r, ok: true)
  except CatchableError:
    discard
  if cache != nil:
    if cache[].len >= 4096: cache[].clear()
    cache[][path] = result

proc listIds(dir: string; suffix = ""): seq[string] =
  ## The question ids `dir` holds: its sub-directories (`suffix` ""), or its
  ## `<id><suffix>` files.
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    var name = extractFilename(path)
    if suffix.len == 0:
      if kind notin {pcDir, pcLinkToDir}: continue
    else:
      if kind notin {pcFile, pcLinkToFile} or not name.endsWith(suffix): continue
      name = name[0 ..< name.len - suffix.len]
    if name.startsWith(".") or not isValidId(name): continue
    result.add name

proc resolveQuestionId*(store: Store; text: string; core: AskCore = nil;
                        cache: ptr ResolveCache = nil): ResolveResult =
  ## The questions `text` names (FHA-AREQ26, §5.2): a whole id (any case)
  ## is the one match, `exact`; otherwise every question, in any state
  ## (pending or held, answered, withdrawn, triage), whose id contains the
  ## query ignoring case. Pending and held first, by priority then newest;
  ## then the others, newest first; at most `MaxResolveMatches`, `total`
  ## counting all. `core`: the running app's (nil: the directory only).
  result.raw = text
  let (q, _) = idQuery(text)
  result.query = q
  result.valid = isValidId(q)
  if not result.valid: return
  let needle = q.toLowerAscii
  var ids = initOrderedSet[string]()
  if core != nil:
    for cq in core.questions: ids.incl cq.id
  for sub in QuestionLocations:
    for id in listIds(store.root / sub): ids.incl id
  for id in listIds(store.answersDir, ".json"): ids.incl id
  var hits: seq[string] = @[]
  var exactId = ""
  for id in ids:
    let lower = id.toLowerAscii
    if lower == needle and (exactId.len == 0 or id == q): exactId = id
    if needle in lower: hits.add id
  if exactId.len > 0: hits = @[exactId]
  if core != nil:
    # Written since the last scan (they run every 500 ms): look now.
    for id in hits:
      if core.find(id) == nil and fileExists(store.questionDir(id) / "request.json") and
         not store.isAnswered(id) and not store.isWithdrawn(id):
        core.rescan()
        break
  let overrides = if core != nil: core.overrides
                  else: (let r = store.readOverrides(); if r.ok: r.overrides else: PriorityOverrides())
  var invalid = initHashSet[string]()
  if core != nil:
    for (name, _) in core.invalid: invalid.incl name
  var pending, others: seq[ResolveMatch] = @[]
  for id in hits:
    var m = ResolveMatch(id: id, title: id)
    let cq = if core != nil and not store.isAnswered(id): core.find(id) else: nil
    if cq != nil:
      m.status = if core.isHeld(id): "held" else: "pending"
      m.title = cq.title
      m.originLabel = cq.request.originLabel
      m.createdAt = cq.request.createdAt
      m.updatedAt = cq.request.updatedAt
      m.rank = core.priorityOf(cq)
      m.effectivePriority = m.rank.level
      pending.add m
      continue
    let (location, dir) = store.locateQuestion(id)
    if store.isAnswered(id): m.status = "answered"
    elif location == "withdrawn" or store.isWithdrawn(id): m.status = "withdrawn"
    elif location == "triage": m.status = "triage"
    elif location == "queue":
      if id in invalid: continue          # the core could not load it
      m.status = "pending"
    elif location == "resolved": m.status = "answered"
    else: continue
    if dir.len > 0:
      let meta = readMeta(dir / "request.json", id, cache)
      if meta.ok:
        m.title = meta.title
        m.originLabel = meta.originLabel
        m.createdAt = meta.createdAt
        m.updatedAt = meta.updatedAt
        if m.status == "pending":
          m.rank = resolve(overrides, meta.req)
          m.effectivePriority = m.rank.level
    if m.status == "pending": pending.add m
    else: others.add m
  pending.sort(proc(a, b: ResolveMatch): int =
    result = cmp(ord(b.rank.blocking), ord(a.rank.blocking))
    if result == 0: result = cmp(ord(b.rank.effective), ord(a.rank.effective))
    if result == 0: result = cmp(ord(b.rank.boosted), ord(a.rank.boosted))
    if result == 0: result = cmp(b.createdAt, a.createdAt)
    if result == 0: result = cmp(a.id, b.id))
  others.sort(proc(a, b: ResolveMatch): int =
    result = cmp(b.createdAt, a.createdAt)
    if result == 0: result = cmp(b.id, a.id))
  let all = pending & others
  result.exact = exactId.len > 0 and all.len == 1
  result.total = all.len
  result.matches = all[0 ..< min(all.len, MaxResolveMatches)]

proc toJson*(m: ResolveMatch): JsonNode =
  result = %*{"id": m.id, "status": m.status, "title": m.title, "origin_label": m.originLabel,
              "created_at": m.createdAt, "updated_at": m.updatedAt}
  if m.status in ["pending", "held"]: result["effective_priority"] = %m.effectivePriority

proc resolveJson*(r: ResolveResult): JsonNode =
  ## The body of `GET /api/questions/resolve` (§5.2).
  var ms = newJArray()
  for m in r.matches: ms.add m.toJson
  %*{"query": r.query, "exact": r.exact, "total_matches": r.total, "matches": ms}
