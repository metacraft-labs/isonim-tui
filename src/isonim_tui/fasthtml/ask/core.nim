## fasthtml/ask/core.nim — the state both surfaces of FastHTML Ask share.
##
## One `AskCore` holds the pending questions, the question on screen and
## the held sends; the terminal and the web server only read it and call
## its operations, so an answer given on one surface shows on the other at
## the next paint or server-sent event.
##
## **Undo Send.** Submitting does not write anything. It holds the answer
## for the undo window (default 15 s) and moves on to the next question.
## Within the window the operator can undo it (the most recent one, or the
## one on screen after going back with Prev); the draft is restored and
## nothing was written or sent. When the window expires, `tick` commits
## the answer: `answers/<id>.json` (atomically), then the
## `question.answered` event, then the notify hook. This mirrors an email
## client's undo-send, where a message is held, not recalled.
##
## **Priority**: the list is ordered
## by effective priority (`priority.nim`), re-resolved on every scan from
## `session-priorities.json` and each `request.json`. The question on
## screen is never replaced because another one outranks it: priority
## decides where Next and the move after a Send go, not what is shown now.
## Next prefers the highest-ranked question that is not held and not yet
## seen in the current sweep; Prev walks back through the questions the
## operator actually visited, so Prev after a Send lands on the held
## question and its Cancel send.
##
## Time is injected (`clock` for deadlines, monotonic seconds; `wallClock`
## for the timestamps written), so tests drive the window without sleeping.

import std/[json, tables, times, options, algorithm, os, monotimes, strutils, sets]
import ../forms
import ./store, ./question, ./notify, ./priority

export priority

type
  Surface* = enum
    sfTui = "tui"
    sfWeb = "web"

  HeldSend* = object
    id*: string
    values*: JsonNode     ## the typed form values: the draft to restore
    response*: JsonNode   ## the response that will be written
    comment*: string
    surface*: Surface
    deadline*: float      ## `clock()` time at which it is committed
    order*: int           ## submission order (Undo takes the latest)
    retries*: int         ## failed commit attempts (I/O errors)

  Draft* = object
    values*: JsonNode
    comment*: string
    epoch*: int           ## distinct per Undo, so a surface applies it once

  SubmitStatus* = enum
    ssHeld, ssCommitted, ssUnknownQuestion, ssAlreadyHeld, ssMissingRequired,
    ssBadValues, ssEmptyChoice

  SubmitResult* = object
    status*: SubmitStatus
    missing*: seq[string]
    message*: string

  AskCore* = ref object
    store*: Store
    undoWindow*: float
    questions*: seq[Question]          ## pending, including held ones
    current*: string                   ## id on screen ("" when none)
    held*: Table[string, HeldSend]
    drafts*: Table[string, Draft]      ## restored by Undo, consumed by surfaces
    invalid*: seq[(string, string)]    ## queue entries that failed to load
    notice*: string                    ## the latest status-line message
    version*: int                      ## bumped on every visible change
    notify*: NotifyRunner
    commentNotify*: NotifyRunner       ## `--on-comment-cmd`
    priorityNotify*: NotifyRunner      ## `--on-priority-cmd`
    clock*: proc(): float {.closure.}
    wallClock*: proc(): Time {.closure.}
    overrides*: PriorityOverrides      ## the last good `session-priorities.json`
    overridesStamp: string             ## its `statStamp` when read ("" = never)
    history*: seq[string]              ## questions visited before `current` (Prev pops)
    swept*: HashSet[string]            ## seen in the current Next sweep
    nextOrder: int
    lastScan: float

proc monoSeconds*(): float =
  float(getMonoTime().ticks) / 1e9

proc newAskCore*(store: Store; undoWindow = 15.0; notify: NotifyRunner = nil;
                 clock: proc(): float {.closure.} = nil;
                 wallClock: proc(): Time {.closure.} = nil;
                 commentNotify: NotifyRunner = nil;
                 priorityNotify: NotifyRunner = nil): AskCore =
  result = AskCore(store: store, undoWindow: max(0.0, undoWindow),
                   notify: notify, commentNotify: commentNotify,
                   priorityNotify: priorityNotify,
                   clock: (if clock != nil: clock else: monoSeconds),
                   wallClock: (if wallClock != nil: wallClock else: getTime),
                   lastScan: -1e18)

proc changed(c: AskCore) {.inline.} = inc c.version

proc say*(c: AskCore; msg: string) =
  c.notice = msg
  c.changed()

proc indexOf*(c: AskCore; id: string): int =
  for i, q in c.questions:
    if q.id == id: return i
  -1

proc find*(c: AskCore; id: string): Question =
  let i = c.indexOf(id)
  if i >= 0: c.questions[i] else: nil

proc currentQuestion*(c: AskCore): Question = c.find(c.current)
proc isHeld*(c: AskCore; id: string): bool = c.held.hasKey(id)

proc pendingCount*(c: AskCore): int =
  ## Questions still waiting for an answer (held ones excluded).
  for q in c.questions:
    if not c.held.hasKey(q.id): inc result

proc remaining*(c: AskCore; id: string): float =
  if not c.held.hasKey(id): return 0
  max(0.0, c.held[id].deadline - c.clock())

proc latestHeld*(c: AskCore): Option[HeldSend] =
  var best = -1
  for _, h in c.held:
    if h.order > best:
      best = h.order
      result = some(h)

proc priorityOf*(c: AskCore; q: Question): PriorityInfo =
  ## The question's resolved session priority, boost and effective priority.
  resolve(c.overrides, q.request)

proc sortQuestions(c: AskCore): bool =
  ## Order the list by rank (`priority.rankCmp`); true when the order changed.
  var before: seq[string] = @[]
  for q in c.questions: before.add q.id
  var keyed: seq[(PriorityInfo, Question)] = @[]
  for q in c.questions: keyed.add (c.priorityOf(q), q)
  keyed.sort(proc(a, b: (PriorityInfo, Question)): int =
    rankCmp(a[0], b[0], a[1].request.createdAt, b[1].request.createdAt, a[1].id, b[1].id))
  c.questions.setLen(0)
  for (_, q) in keyed: c.questions.add q
  for i, q in c.questions:
    if before[i] != q.id: return true

proc topUnheld(c: AskCore; exclude = ""): string =
  ## The highest-ranked question that is not held (and not `exclude`).
  for q in c.questions:
    if q.id != exclude and not c.held.hasKey(q.id): return q.id
  ""

proc moveTo(c: AskCore; id: string; remember: bool) =
  ## Put `id` on screen. `remember` pushes the question it replaces onto the
  ## visit history (what Prev walks back through).
  if id.len == 0 or id == c.current: return
  if remember and c.current.len > 0 and c.find(c.current) != nil:
    c.history.add c.current
    if c.history.len > 256: c.history.delete(0)
  c.current = id
  c.swept.incl id
  c.changed()

proc ensureCurrent(c: AskCore) =
  ## Keep `current` naming a question in the list. Only when it left the
  ## list: the highest-ranked question not held, else the first.
  if c.find(c.current) != nil: return
  if c.questions.len == 0:
    if c.current.len > 0: c.changed()
    c.current = ""
    return
  var pick = c.topUnheld()
  if pick.len == 0: pick = c.questions[0].id
  c.current = pick
  c.swept.incl pick
  c.changed()

proc loadOverrides(c: AskCore): bool =
  ## Read `session-priorities.json` when its stamp changed; true when the
  ## tables changed. A malformed file keeps the last good tables and is
  ## reported once (until the file changes again).
  let path = c.store.sessionPrioritiesPath
  let stamp = statStamp(path)
  if stamp == c.overridesStamp: return false
  c.overridesStamp = stamp
  let r = c.store.readOverrides()
  if not r.ok:
    c.say("Ignored session-priorities.json (" & r.error & "); keeping the previous priorities")
    return false
  if r.ignored.len > 0:
    c.say("session-priorities.json: ignored " & r.ignored.join(", ") &
          " (the level must be urgent, high, normal or low)")
  result = r.overrides.bySession != c.overrides.bySession or
           r.overrides.byAsker != c.overrides.byAsker
  c.overrides = r.overrides

proc warnPriority(c: AskCore; q: Question) =
  if q.request.priorityProblems.len > 0:
    c.say("queue/" & q.id & "/request.json: ignored " & q.request.priorityProblems.join("; "))

# ----------------------------------------------------------------------------
# The queue
# ----------------------------------------------------------------------------

proc rescan*(c: AskCore) =
  ## Bring the list in line with the state directory: load new questions,
  ## drop answered and withdrawn ones. A held send whose question left the
  ## queue is dropped without writing anything.
  c.lastScan = c.clock()
  let overridesChanged = c.loadOverrides()
  # Questions already loaded are not read again: a scan is a directory
  # listing plus a request.json read for each new entry.
  let scan = c.store.scan(proc(id: string): bool = c.find(id) != nil)
  var seen = initTable[string, QuestionDir]()
  for qd in scan.pending: seen[qd.id] = qd
  var kept: seq[Question] = @[]
  var resort = false
  for q in c.questions:
    if seen.hasKey(q.id):
      # Edited in place? Only `stat`s here; the page is read again only
      # when one of its files changed.
      if pageStampOf(q.qd.dir, q.request) != q.pageStamp:
        let fresh = try: some(c.store.loadQuestion(q.id)) except StoreError, OSError: none(QuestionDir)
        if fresh.isSome:
          let nq = loadPage(fresh.get)
          nq.reloads = q.reloads + 1
          if nq.request.createdAt != q.request.createdAt: resort = true
          kept.add nq
          c.say("Updated \"" & nq.title & "\" (rev " & $nq.request.revision & ")")
          c.warnPriority(nq)
        else:
          # A half-written or broken edit: keep showing the last good
          # version, and try again on the next scan.
          kept.add q
          c.say("queue/" & q.id & " was edited but cannot be loaded; showing the previous version")
          # Retried when the files change again, not on every scan.
          q.pageStamp = pageStampOf(q.qd.dir, q.request)
      elif commentsStampOf(q.qd.dir) != q.commentsStamp:
        q.loadComments()
        kept.add q
        c.changed()
      else:
        kept.add q
    else:
      if c.held.hasKey(q.id):
        c.held.del q.id
        let why = if c.store.isWithdrawn(q.id): "withdrawn" else: "answered elsewhere"
        c.say("Dropped the held answer to \"" & q.title & "\": the question was " & why)
      c.drafts.del q.id
      c.swept.excl q.id
      c.changed()
  c.questions = kept
  var added = 0
  for id, qd in seen:
    if c.find(id) == nil:
      let nq = loadPage(qd)
      c.questions.add nq
      c.warnPriority(nq)
      inc added
  # Re-ranked on every scan: an override, an edit or an arrival may move
  # questions, but never `current` (it is an id, not a position).
  if c.sortQuestions() or added > 0 or resort or overridesChanged:
    c.changed()
  if scan.invalid != c.invalid:
    c.invalid = scan.invalid
    if scan.invalid.len > 0:
      let (name, why) = scan.invalid[0]
      c.say("Skipped queue/" & name & ": " & why &
            (if scan.invalid.len > 1: " (+" & $(scan.invalid.len - 1) & " more)" else: ""))
  c.ensureCurrent()

proc rescanIfDue*(c: AskCore; intervalSecs = 0.5) =
  if c.clock() - c.lastScan >= intervalSecs: c.rescan()

# ----------------------------------------------------------------------------
# Navigation
# ----------------------------------------------------------------------------

proc select*(c: AskCore; id: string): bool =
  ## Put `id` on screen (a click, `POST /api/select`); the question it
  ## replaces goes onto the visit history.
  if c.find(id) == nil: return false
  c.moveTo(id, remember = true)
  true

proc step(c: AskCore; delta: int): string =
  ## The question `delta` places from `current` in the ranked list, wrapping.
  if c.questions.len == 0: return ""
  let i = c.indexOf(c.current)
  let n = c.questions.len
  let j = if i < 0: 0 else: (i + delta + n) mod n
  c.questions[j].id

proc next*(c: AskCore) =
  ## The highest-ranked question that is not held and not yet seen in this
  ## sweep. When every one has been seen, a new sweep starts from the top.
  ## From a held question with none unseen, and when every other question
  ## is held, Next steps through the ranked list (so it cycles through the
  ## held ones instead of bouncing back to the one it came from).
  if c.questions.len == 0: return
  var pick = ""
  for q in c.questions:
    if q.id != c.current and not c.held.hasKey(q.id) and q.id notin c.swept:
      pick = q.id
      break
  if pick.len == 0 and not c.held.hasKey(c.current):
    pick = c.topUnheld(exclude = c.current)
    if pick.len > 0:
      c.swept.clear()
      c.swept.incl c.current
  if pick.len == 0: pick = c.step(1)
  c.moveTo(pick, remember = true)

proc prev*(c: AskCore) =
  ## Back to the question visited before this one (a held one included, so
  ## Prev after a Send reaches its Cancel send). With no history left, the
  ## question before this one in the ranked list.
  while c.history.len > 0:
    let id = c.history.pop()
    if id != c.current and c.find(id) != nil:
      c.moveTo(id, remember = false)
      return
  c.moveTo(c.step(-1), remember = false)

proc position*(c: AskCore): int =
  ## 1-based position of the current question (0 when none).
  c.indexOf(c.current) + 1

# ----------------------------------------------------------------------------
# Committing
# ----------------------------------------------------------------------------

proc commit(c: AskCore; h: HeldSend) =
  let q = c.find(h.id)
  if q == nil:
    c.held.del h.id
    return
  let req = q.request
  let answer = %*{"id": h.id, "answered_at": rfc3339Utc(c.wallClock()),
                  "surface": $h.surface, "response": h.response,
                  # The submitted values, verbatim, beside the mapped response:
                  # a mapping defect can then never lose an answer (spec §3).
                  "values": h.values,
                  "comment": h.comment, "revision": req.revision}
  var written = false
  try:
    written = c.store.writeAnswerAtomically(h.id, answer)
  except StoreError, OSError, IOError:
    # Keep it held and retry: losing an answer is worse than a late one.
    var again = h
    inc again.retries
    again.deadline = c.clock() + min(30.0, 2.0 * float(again.retries))
    c.held[h.id] = again
    c.say("Could not write the answer to \"" & q.title & "\" (" &
          getCurrentExceptionMsg() & "); retrying")
    return
  c.held.del h.id
  c.drafts.del h.id
  let path = c.store.answerPath(h.id)
  try:
    if written:
      c.store.appendEvent(makeEvent("question.answered", req, path, $h.surface, c.wallClock()))
      if c.notify.enabled:
        c.notify.enqueue NotifyJob(id: h.id, env: @[
          ("FASTHTML_ASK_ID", h.id), ("FASTHTML_ASK_DIR", c.store.root),
          ("FASTHTML_ASK_ANSWER_PATH", path),
          ("FASTHTML_ASK_REQUEST_PATH", q.qd.dir / "request.json"),
          ("FASTHTML_ASK_SURFACE", $h.surface)])
      c.say("Sent the answer to \"" & q.title & "\"")
    else:
      c.store.appendEvent(makeEvent("answer.conflict", req, path,
        "an answer already existed; this one was not written", c.wallClock()))
      c.say("\"" & q.title & "\" was already answered; this answer was not written")
  except StoreError, OSError, IOError:
    c.say("The answer to \"" & q.title & "\" is written, but events.jsonl could not be appended: " &
          getCurrentExceptionMsg())
  let i = c.indexOf(h.id)
  if i >= 0:
    c.questions.delete(i)
  c.swept.excl h.id
  c.changed()
  c.ensureCurrent()

type HookKind = enum hkAnswer, hkComment, hkPriority

proc recordNotify(c: AskCore; outcomes: seq[NotifyOutcome]; kind = hkAnswer) =
  ## `notify.*` events for answer hooks; `comment.notify.*` for comment
  ## hooks and `priority.sync.*` for priority hooks (their detail starts
  ## with the comment id / the priority).
  for o in outcomes:
    let qd = try: some(c.store.loadQuestion(o.id)) except StoreError, OSError: none(QuestionDir)
    var req = if qd.isSome: qd.get.request else: Request(id: o.id)
    let prefix = case kind
                 of hkAnswer: "notify."
                 of hkComment: "comment.notify."
                 of hkPriority: "priority.sync."
    let path = case kind
               of hkAnswer: c.store.answerPath(o.id)
               of hkComment: c.store.commentsPath(o.id)
               of hkPriority: c.store.sessionPrioritiesPath
    let detail = if kind != hkAnswer and o.args.len > 0: o.args[0] & ": " & o.detail else: o.detail
    try:
      c.store.appendEvent(makeEvent(prefix & (if o.delivered: "delivered" else: "failed"),
                                    req, path, detail, c.wallClock()))
    except StoreError, OSError, IOError:
      discard
    if not o.delivered:
      let what = case kind
                 of hkAnswer: "Notification for "
                 of hkComment: "Message notification for "
                 of hkPriority: "Priority sync for "
      c.say(what & o.id & " failed: " & o.detail)

proc pollNotify*(c: AskCore) =
  if c.notify != nil: c.recordNotify(c.notify.poll())
  if c.commentNotify != nil: c.recordNotify(c.commentNotify.poll(), hkComment)
  if c.priorityNotify != nil: c.recordNotify(c.priorityNotify.poll(), hkPriority)

proc tick*(c: AskCore) =
  ## Commit every held send whose window has expired (in deadline order)
  ## and collect finished notify hooks. Call often from the loop.
  let now = c.clock()
  var due: seq[HeldSend] = @[]
  for _, h in c.held:
    if h.deadline <= now: due.add h
  due.sort(proc(a, b: HeldSend): int = cmp(a.deadline, b.deadline))
  for h in due: c.commit(h)
  c.pollNotify()

# ----------------------------------------------------------------------------
# Submit and Undo
# ----------------------------------------------------------------------------

proc submit*(c: AskCore; id: string; values: JsonNode; comment = "";
             surface = sfTui): SubmitResult =
  ## Hold an answer for the undo window and move on. `values` are the
  ## typed form values (`forms.collectValues`); they are checked against the page's form
  ## (`data-ah-required`) before anything is held.
  let q = c.find(id)
  if q == nil: return SubmitResult(status: ssUnknownQuestion, message: "no pending question " & id)
  if c.held.hasKey(id):
    return SubmitResult(status: ssAlreadyHeld, message: "an answer to this question is already being sent")
  if values == nil or values.kind != JObject:
    return SubmitResult(status: ssBadValues, message: "the response must be a JSON object")
  let missing = q.form.missingRequired(values)
  if missing.len > 0:
    return SubmitResult(status: ssMissingRequired, missing: missing,
                        message: "required: " & missing.join(", "))
  if q.emptyChoice(values, comment):
    return SubmitResult(status: ssEmptyChoice, message: EmptyChoiceMessage)
  let h = HeldSend(id: id, values: values, response: q.mapResponse(values),
                   comment: comment, surface: surface,
                   deadline: c.clock() + c.undoWindow, order: c.nextOrder)
  inc c.nextOrder
  c.held[id] = h
  c.drafts.del id
  c.changed()
  if c.undoWindow <= 0:
    c.commit(h)
    if c.held.hasKey(id):        # the write failed; it is retried
      return SubmitResult(status: ssHeld, message: c.notice)
    return SubmitResult(status: ssCommitted)
  # Move on to the highest-ranked question still waiting for an answer;
  # the held one goes onto the history, so Prev comes back to it.
  c.moveTo(c.topUnheld(), remember = true)
  c.say("Sending the answer to \"" & q.title & "\" in " & $int(c.undoWindow) & " s")
  SubmitResult(status: ssHeld)

proc undo*(c: AskCore; id = ""): Option[HeldSend] =
  ## Cancel a held send — `id`'s, or the most recent one — before it is
  ## written. Its draft is restored and the question is put on screen.
  ## Nothing is written or sent.
  var target = id
  if target.len == 0:
    let l = c.latestHeld()
    if l.isNone: return none(HeldSend)
    target = l.get.id
  if not c.held.hasKey(target): return none(HeldSend)
  let h = c.held[target]
  c.held.del target
  c.drafts[target] = Draft(values: h.values, comment: h.comment, epoch: c.version + 1)
  discard c.select(target)
  let q = c.find(target)
  c.say("Cancelled sending the answer to \"" & (if q != nil: q.title else: target) & "\"")
  c.changed()
  some(h)

proc draftFor*(c: AskCore; id: string): Option[Draft] =
  ## The draft Undo restored for `id`. It stays until the question is
  ## submitted again or leaves the queue, so every surface can apply it;
  ## `epoch` tells a surface whether it already has.
  if c.drafts.hasKey(id):
    result = some(c.drafts[id])

type
  CommentResult* = object
    ok*: bool
    commentId*: string
    message*: string

proc comment*(c: AskCore; id, text: string; surface = sfTui): CommentResult =
  ## Message the asker about `id` without answering it: append to
  ## `queue/<id>/comments.jsonl`, log `question.commented` and start the
  ## `--on-comment-cmd` hook. The question stays pending, no undo window
  ## starts and any draft or held send is untouched.
  let q = c.find(id)
  if q == nil: return CommentResult(message: "no pending question " & id)
  let body = text.strip
  if body.len == 0: return CommentResult(message: "the message is empty")
  if text.len > MaxCommentBytes: return CommentResult(message: "the message is larger than 64 KiB")
  let now = c.wallClock()
  let cid = newCommentId(now)
  # The asking side's line schema: id ts author surface revision text
  # (`revision`: the question's revision the message was written against).
  let entry = %*{"id": cid, "ts": rfc3339Utc(now), "author": "operator",
                 "surface": $surface, "revision": q.request.revision, "text": body}
  try:
    c.store.appendComment(id, entry)
  except StoreError, OSError, IOError:
    return CommentResult(message: "could not write the message: " & getCurrentExceptionMsg())
  let path = c.store.commentsPath(id)
  try:
    c.store.appendEvent(makeEvent("question.commented", q.request, path, cid, now))
  except StoreError, OSError, IOError:
    c.say("The message is written, but events.jsonl could not be appended: " & getCurrentExceptionMsg())
  if c.commentNotify.enabled:
    c.commentNotify.enqueue NotifyJob(id: id, args: @[cid], env: @[
      ("FASTHTML_ASK_ID", id), ("FASTHTML_ASK_COMMENT_ID", cid),
      ("FASTHTML_ASK_DIR", c.store.root), ("FASTHTML_ASK_COMMENTS_PATH", path),
      ("FASTHTML_ASK_REQUEST_PATH", q.qd.dir / "request.json"),
      ("FASTHTML_ASK_SURFACE", $surface)])
  q.loadComments()
  c.say("Sent a message about \"" & q.title & "\"")
  CommentResult(ok: true, commentId: cid)

type
  PriorityStatus* = enum
    psOk, psUnknownQuestion, psBadLevel, psNoSession, psWriteFailed

  PriorityResult* = object
    status*: PriorityStatus
    message*: string
    fromLevel*, toLevel*: Priority

proc setSessionPriority*(c: AskCore; id, level: string; surface = sfTui): PriorityResult =
  ## The operator sets the priority of `id`'s session: `by_session[its
  ## ah_session_id]` and `by_asker[its asker]` (each when non-empty) in
  ## `session-priorities.json`, so every pending question of that session
  ## takes it at once. Logs `priority.changed` and starts the
  ## `--on-priority-cmd` hook. The list is re-ranked; `current` stays.
  let q = c.find(id)
  if q == nil: return PriorityResult(status: psUnknownQuestion, message: "no pending question " & id)
  let p = parsePriority(level)
  if p.isNone:
    return PriorityResult(status: psBadLevel,
                          message: "priority must be urgent, high, normal or low, not " & level)
  let req = q.request
  if req.ahSessionId.len == 0 and req.asker.len == 0:
    return PriorityResult(status: psNoSession,
                          message: "the question names no ah_session_id or asker to set a priority for")
  # Merge onto the file as it is now (the asking side may have written it).
  discard c.loadOverrides()
  let fromLevel = c.priorityOf(q).session
  var o = c.overrides
  if req.ahSessionId.len > 0: o.bySession[req.ahSessionId] = p.get
  if req.asker.len > 0: o.byAsker[req.asker] = p.get
  try:
    c.store.writeOverridesAtomically(o)
  except StoreError, OSError, IOError:
    let msg = "could not write session-priorities.json: " & getCurrentExceptionMsg()
    c.say(msg)
    return PriorityResult(status: psWriteFailed, message: msg)
  c.overrides = o
  c.overridesStamp = statStamp(c.store.sessionPrioritiesPath)
  discard c.sortQuestions()
  let now = c.wallClock()
  try:
    c.store.appendEvent(makeEvent("priority.changed", req, c.store.sessionPrioritiesPath,
                                  $fromLevel & " -> " & $p.get, now))
  except StoreError, OSError, IOError:
    c.say("The priority is set, but events.jsonl could not be appended: " & getCurrentExceptionMsg())
  if c.priorityNotify.enabled:
    c.priorityNotify.enqueue NotifyJob(id: id, args: @[$p.get], omitId: true, env: @[
      ("FASTHTML_ASK_ID", id), ("FASTHTML_ASK_DIR", c.store.root),
      ("FASTHTML_ASK_PRIORITY", $p.get), ("FASTHTML_ASK_AH_SESSION_ID", req.ahSessionId),
      ("FASTHTML_ASK_ASKER", req.asker), ("FASTHTML_ASK_SURFACE", $surface)])
  let who = if req.ahSessionId.len > 0: "session " & req.ahSessionId else: req.asker
  c.say(label(p.get) & " priority for " & who & " (was " & $fromLevel & ")")
  c.changed()
  PriorityResult(status: psOk, fromLevel: fromLevel, toLevel: p.get)

proc flushAll*(c: AskCore) =
  ## Commit every held send now (used on quit), then let the notify hooks
  ## finish (bounded by their timeout).
  var all: seq[HeldSend] = @[]
  for _, h in c.held: all.add h
  all.sort(proc(a, b: HeldSend): int = cmp(a.order, b.order))
  for h in all:
    var now = h
    now.deadline = c.clock()
    c.commit(now)
  if c.notify != nil:
    c.recordNotify(c.notify.drain(c.notify.timeoutSecs))
  if c.commentNotify != nil:
    c.recordNotify(c.commentNotify.drain(c.commentNotify.timeoutSecs), hkComment)
  if c.priorityNotify != nil:
    c.recordNotify(c.priorityNotify.drain(c.priorityNotify.timeoutSecs), hkPriority)

# ----------------------------------------------------------------------------
# State for the surfaces
# ----------------------------------------------------------------------------

proc addPriority*(c: AskCore; j: JsonNode; q: Question) =
  ## The priority fields of a question's JSON (§3, §8).
  let p = c.priorityOf(q)
  j["ah_session_id"] = %q.request.ahSessionId
  j["session_priority"] = %($p.session)
  j["session_priority_source"] = %($p.source)
  j["priority_boost"] = %p.boostRequested
  j["boost_reason"] = %p.boostReason
  j["effective_priority"] = %($p.effective)
  j["boosted"] = %p.boosted
  j["priority_explanation"] = %p.explanation

proc stateJson*(c: AskCore): JsonNode =
  ## The model both surfaces draw, as the web shell receives it.
  var qs = newJArray()
  for q in c.questions:
    let e = %*{"id": q.id, "title": q.title, "type": q.qtype,
              "created_at": q.request.createdAt, "asker": q.request.asker,
              "manager": q.request.manager, "portable": q.portable,
              "held": c.held.hasKey(q.id), "revision": q.request.revision,
              "files": q.files.len, "comments": q.comments.len}
    c.addPriority(e, q)
    qs.add e
  var held = newJArray()
  var hs: seq[HeldSend] = @[]
  for _, h in c.held: hs.add h
  hs.sort(proc(a, b: HeldSend): int = cmp(b.order, a.order))
  for h in hs:
    let q = c.find(h.id)
    held.add %*{"id": h.id, "title": (if q != nil: q.title else: h.id),
                "remaining_ms": int(c.remaining(h.id) * 1000), "surface": $h.surface}
  var cur: JsonNode = newJNull()
  let q = c.currentQuestion
  if q != nil:
    cur = %*{"id": q.id, "title": q.title, "type": q.qtype, "portable": q.portable,
             "held": c.held.hasKey(q.id), "revision": q.request.revision,
             "updated_at": q.request.updatedAt,
             "page_key": q.id & ":" & $q.reloads, "reloads": q.reloads,
             "referenced_files": q.referencedFilesJson,
             "referenced_files_rejected": q.rejectedFilesJson,
             "comments": q.commentsJson}
    c.addPriority(cur, q)
    if c.held.hasKey(q.id):
      cur["draft"] = %*{"values": c.held[q.id].values, "comment": c.held[q.id].comment}
    elif c.drafts.hasKey(q.id):
      cur["draft"] = %*{"values": c.drafts[q.id].values, "comment": c.drafts[q.id].comment,
                        "epoch": c.drafts[q.id].epoch}
  %*{"version": c.version, "current": cur, "position": c.position,
     "total": c.questions.len, "pending": c.pendingCount, "questions": qs,
     "held": held, "undo_window_secs": c.undoWindow, "notice": c.notice}
