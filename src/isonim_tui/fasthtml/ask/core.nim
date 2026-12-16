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
## Time is injected (`clock` for deadlines, monotonic seconds; `wallClock`
## for the timestamps written), so tests drive the window without sleeping.

import std/[json, tables, times, options, algorithm, os, monotimes, strutils]
import ../forms
import ./store, ./question, ./notify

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
    ssBadValues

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
    clock*: proc(): float {.closure.}
    wallClock*: proc(): Time {.closure.}
    nextOrder: int
    lastScan: float

proc monoSeconds*(): float =
  float(getMonoTime().ticks) / 1e9

proc newAskCore*(store: Store; undoWindow = 15.0; notify: NotifyRunner = nil;
                 clock: proc(): float {.closure.} = nil;
                 wallClock: proc(): Time {.closure.} = nil): AskCore =
  result = AskCore(store: store, undoWindow: max(0.0, undoWindow),
                   notify: notify,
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

proc sortQuestions(c: AskCore) =
  c.questions.sort(proc(a, b: Question): int =
    result = cmp(a.request.createdAt, b.request.createdAt)
    if result == 0: result = cmp(a.id, b.id))

proc ensureCurrent(c: AskCore; preferIndex = 0) =
  ## Keep `current` naming a question in the list: the first one that is
  ## not held at or after `preferIndex`, else any.
  if c.find(c.current) != nil: return
  if c.questions.len == 0:
    if c.current.len > 0: c.changed()
    c.current = ""
    return
  let start = max(0, min(preferIndex, c.questions.len - 1))
  for k in 0 ..< c.questions.len:
    let q = c.questions[(start + k) mod c.questions.len]
    if not c.held.hasKey(q.id):
      c.current = q.id
      c.changed()
      return
  c.current = c.questions[start].id
  c.changed()

# ----------------------------------------------------------------------------
# The queue
# ----------------------------------------------------------------------------

proc rescan*(c: AskCore) =
  ## Bring the list in line with the state directory: load new questions,
  ## drop answered and withdrawn ones. A held send whose question left the
  ## queue is dropped without writing anything.
  c.lastScan = c.clock()
  # Questions already loaded are not read again: a scan is a directory
  # listing plus a request.json read for each new entry.
  let scan = c.store.scan(proc(id: string): bool = c.find(id) != nil)
  var seen = initTable[string, QuestionDir]()
  for qd in scan.pending: seen[qd.id] = qd
  var removedAt = -1
  var kept: seq[Question] = @[]
  for i, q in c.questions:
    if seen.hasKey(q.id):
      kept.add q
    else:
      if q.id == c.current: removedAt = i
      if c.held.hasKey(q.id):
        c.held.del q.id
        let why = if c.store.isWithdrawn(q.id): "withdrawn" else: "answered elsewhere"
        c.say("Dropped the held answer to \"" & q.title & "\": the question was " & why)
      c.drafts.del q.id
      c.changed()
  c.questions = kept
  var added = 0
  for id, qd in seen:
    if c.find(id) == nil:
      c.questions.add loadPage(qd)
      inc added
  if added > 0:
    c.sortQuestions()
    c.changed()
  if scan.invalid != c.invalid:
    c.invalid = scan.invalid
    if scan.invalid.len > 0:
      let (name, why) = scan.invalid[0]
      c.say("Skipped queue/" & name & ": " & why &
            (if scan.invalid.len > 1: " (+" & $(scan.invalid.len - 1) & " more)" else: ""))
  c.ensureCurrent(if removedAt >= 0: removedAt else: 0)

proc rescanIfDue*(c: AskCore; intervalSecs = 0.5) =
  if c.clock() - c.lastScan >= intervalSecs: c.rescan()

# ----------------------------------------------------------------------------
# Navigation
# ----------------------------------------------------------------------------

proc select*(c: AskCore; id: string): bool =
  if c.find(id) == nil: return false
  if c.current != id:
    c.current = id
    c.changed()
  true

proc step(c: AskCore; delta: int) =
  if c.questions.len == 0: return
  let i = c.indexOf(c.current)
  let n = c.questions.len
  let j = if i < 0: 0 else: (i + delta + n) mod n
  discard c.select(c.questions[j].id)

proc next*(c: AskCore) = c.step(1)
proc prev*(c: AskCore) = c.step(-1)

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
                  "comment": h.comment}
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
  c.changed()
  c.ensureCurrent(max(0, i))

proc recordNotify(c: AskCore; outcomes: seq[NotifyOutcome]) =
  for o in outcomes:
    let qd = try: some(c.store.loadQuestion(o.id)) except StoreError: none(QuestionDir)
    var req = if qd.isSome: qd.get.request else: Request(id: o.id)
    try:
      c.store.appendEvent(makeEvent(if o.delivered: "notify.delivered" else: "notify.failed",
                                    req, c.store.answerPath(o.id), o.detail, c.wallClock()))
    except StoreError, OSError, IOError:
      discard
    if not o.delivered:
      c.say("Notification for " & o.id & " failed: " & o.detail)

proc pollNotify*(c: AskCore) =
  if c.notify == nil: return
  c.recordNotify(c.notify.poll())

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
  # Move on to the next question still waiting for an answer.
  let i = c.indexOf(id)
  let n = c.questions.len
  for k in 1 .. n:
    let cand = c.questions[(i + k) mod n]
    if not c.held.hasKey(cand.id):
      discard c.select(cand.id)
      break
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

# ----------------------------------------------------------------------------
# State for the surfaces
# ----------------------------------------------------------------------------

proc stateJson*(c: AskCore): JsonNode =
  ## The model both surfaces draw, as the web shell receives it.
  var qs = newJArray()
  for q in c.questions:
    qs.add %*{"id": q.id, "title": q.title, "type": q.qtype,
              "created_at": q.request.createdAt, "asker": q.request.asker,
              "manager": q.request.manager, "portable": q.portable,
              "held": c.held.hasKey(q.id)}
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
             "held": c.held.hasKey(q.id)}
    if c.held.hasKey(q.id):
      cur["draft"] = %*{"values": c.held[q.id].values, "comment": c.held[q.id].comment}
    elif c.drafts.hasKey(q.id):
      cur["draft"] = %*{"values": c.drafts[q.id].values, "comment": c.drafts[q.id].comment,
                        "epoch": c.drafts[q.id].epoch}
  %*{"version": c.version, "current": cur, "position": c.position,
     "total": c.questions.len, "pending": c.pendingCount, "questions": qs,
     "held": held, "undo_window_secs": c.undoWindow, "notice": c.notice}
