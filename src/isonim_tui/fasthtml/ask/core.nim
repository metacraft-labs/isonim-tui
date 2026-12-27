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
## **Tabs**: every browser tab keeps its own question, Next sweep and
## visit history (a `NavState`) and the server runs the same `navNext` /
## `navPrev` / `navAfterSubmit` over the tab's copy, so a tab never moves
## `current` (the terminal's question) and the terminal never moves a tab.
##
## Time is injected (`clock` for deadlines, monotonic seconds; `wallClock`
## for the timestamps written), so tests drive the window without sleeping.

import std/[json, tables, times, options, algorithm, os, monotimes, strutils, sets]
import ../forms
import ./store, ./question, ./notify, ./priority, ./tags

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

  CommentResult* = object
    ok*: bool
    commentId*: string
    message*: string

  PriorityStatus* = enum
    psOk, psUnknownQuestion, psBadLevel, psNoSession, psWriteFailed

  PriorityResult* = object
    status*: PriorityStatus
    message*: string
    fromLevel*, toLevel*: Priority

  AskRemote* = ref object
    ## Set on a core that mirrors another process's (`fasthtml-ask client`,
    ## `client.nim`): the mirror fills `questions`, `held`, `drafts` and the
    ## error from the server, and the operations that change state are sent
    ## to the server through these instead of applied here. Each is called
    ## after the core's own checks (required fields, an empty choice, an
    ## empty message, a known level), so a refusal shows at once.
    submit*: proc(id: string; values: JsonNode; comment: string): SubmitResult {.closure.}
    undo*: proc(id: string): Option[HeldSend] {.closure.}
    comment*: proc(id, text: string): CommentResult {.closure.}
    setPriority*: proc(id, level: string): PriorityResult {.closure.}

  AskCore* = ref object
    remote*: AskRemote                 ## nil: this process owns the state
    store*: Store
    undoWindow*: float
    questions*: seq[Question]          ## pending, including held ones
    current*: string                   ## id on screen ("" when none)
    held*: Table[string, HeldSend]
    drafts*: Table[string, Draft]      ## restored by Undo, consumed by surfaces
    invalid*: seq[(string, string)]    ## queue entries that failed to load
    notice*: string                    ## the latest status-line message
    errorId*: int                      ## errors so far; the latest is `errorMessage` (FHA-AREQ15)
    errorMessage*: string
    errorAt*: string                   ## RFC 3339, when it happened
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
    levels: Table[string, int]         ## each question's `levelRank` when last ranked
    filter*: QuestionFilter            ## the terminal's tag / session filter (FHA-REQ27)
    nextOrder: int
    lastScan: float

  NavState* = object
    ## Where one viewer is: its question, its visit history and its Next
    ## sweep. The core's own is `current` / `history` / `swept`; a browser
    ## tab sends its copy with each Prev / Next (spec §8 Tabs).
    current*: string
    history*: seq[string]
    swept*: HashSet[string]
    filter*: QuestionFilter   ## scopes Next / Prev / after Send (FHA-REQ27, spec §8 Filter)

const MaxHistory* = 256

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

proc changed*(c: AskCore) {.inline.} = inc c.version

proc say*(c: AskCore; msg: string) =
  c.notice = msg
  c.changed()

proc sayError*(c: AskCore; msg: string) =
  ## A failure (spec §8 `error`, FHA-AREQ15): on the status line like any
  ## notice, and kept as the latest error — with a new id, so every surface
  ## shows it until dismissed there — whatever question each one shows.
  c.notice = msg
  inc c.errorId
  c.errorMessage = msg
  c.errorAt = rfc3339Utc(c.wallClock())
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
  ## A question that rose since it was last ranked counts as not yet seen, so
  ## Next goes to it before any lower one; the one on screen stays seen.
  var before: seq[string] = @[]
  for q in c.questions: before.add q.id
  var keyed: seq[(PriorityInfo, Question)] = @[]
  for q in c.questions: keyed.add (c.priorityOf(q), q)
  keyed.sort(proc(a, b: (PriorityInfo, Question)): int =
    rankCmp(a[0], b[0], a[1].request.createdAt, b[1].request.createdAt, a[1].id, b[1].id))
  c.questions.setLen(0)
  var levels = initTable[string, int]()
  for (p, q) in keyed:
    c.questions.add q
    levels[q.id] = p.levelRank
    if q.id != c.current and levels[q.id] > c.levels.getOrDefault(q.id, high(int)):
      c.swept.excl q.id
  c.levels = levels
  for i, q in c.questions:
    if before[i] != q.id: return true

proc topUnheld*(c: AskCore; exclude = ""): string =
  ## The highest-ranked question that is not held (and not `exclude`).
  for q in c.questions:
    if q.id != exclude and not c.held.hasKey(q.id): return q.id
  ""

proc navMove*(c: AskCore; n: var NavState; id: string; remember: bool): bool =
  ## Put `id` on `n`'s screen; true when it moved. `remember` pushes the
  ## question it replaces onto the visit history (what Prev walks back
  ## through).
  if id.len == 0 or id == n.current: return false
  if remember and n.current.len > 0 and c.find(n.current) != nil:
    n.history.add n.current
    if n.history.len > MaxHistory: n.history.delete(0)
  n.current = id
  n.swept.incl id
  true

proc nav*(c: AskCore): NavState =
  ## The terminal's own `NavState`.
  NavState(current: c.current, history: c.history, swept: c.swept, filter: c.filter)

proc setNav(c: AskCore; n: NavState) =
  c.current = n.current
  c.history = n.history
  c.swept = n.swept
  c.changed()

proc inScope*(n: NavState; q: Question): bool =
  ## `q` is one of the questions `n`'s filter matches (all without one).
  n.filter.filterMatches(q.request)

proc filterIds*(c: AskCore; f: QuestionFilter): seq[string] =
  ## The pending questions `f` matches, in queue order (all without terms).
  for q in c.questions:
    if f.filterMatches(q.request): result.add q.id

proc topUnheldIn(c: AskCore; n: NavState; exclude = ""): string =
  ## `topUnheld` within `n`'s filter.
  for q in c.questions:
    if q.id != exclude and not c.held.hasKey(q.id) and n.inScope(q): return q.id
  ""

proc moveTo(c: AskCore; id: string; remember: bool) =
  var n = c.nav
  if c.navMove(n, id, remember): c.setNav(n)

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
    c.sayError("Ignored session-priorities.json (" & r.error & "); keeping the previous priorities")
    return false
  if r.ignored.len > 0:
    c.sayError("session-priorities.json: ignored " & r.ignored.join(", ") &
          " (the level must be urgent, high, normal or low)")
  result = r.overrides.bySession != c.overrides.bySession or
           r.overrides.byAsker != c.overrides.byAsker
  c.overrides = r.overrides

proc warnPriority(c: AskCore; q: Question) =
  if q.request.priorityProblems.len > 0:
    c.sayError("queue/" & q.id & "/request.json: ignored " & q.request.priorityProblems.join("; "))

# ----------------------------------------------------------------------------
# The queue
# ----------------------------------------------------------------------------

proc stampRest(stamp: string): string =
  ## A page stamp without its `request.json` part: the entry's and the
  ## referenced files' stamps.
  let i = stamp.find(" e:")
  if i < 0: stamp else: stamp[i .. ^1]

proc withoutTags(raw: JsonNode): JsonNode =
  result = if raw == nil: newJObject() else: raw.copy
  if result.kind == JObject:
    if result.hasKey("tags"): result.delete("tags")
    if result.hasKey("updated_at"): result.delete("updated_at")

proc tagsOnlyChange(q: Question; fresh: QuestionDir): bool =
  ## `fresh` differs from what `q` was loaded from in `tags` and
  ## `updated_at` at most, with the same entry and referenced files.
  stampRest(pageStampOf(fresh.dir, fresh.request, fresh.requestStamp)) == stampRest(q.pageStamp) and
    withoutTags(fresh.request.raw) == withoutTags(q.request.raw)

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
        if fresh.isSome and tagsOnlyChange(q, fresh.get):
          # Only `tags` (and `updated_at`) changed (FHA-REQ27, spec §3.4):
          # the question keeps its page, `page_key` and the operator's draft.
          q.qd.request = fresh.get.request
          q.qd.requestStamp = fresh.get.requestStamp
          q.pageStamp = pageStampOf(q.qd.dir, q.request, fresh.get.requestStamp)
          if commentsStampOf(q.qd.dir) != q.commentsStamp: q.loadComments()
          kept.add q
          c.changed()
        elif fresh.isSome:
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
          c.sayError("queue/" & q.id & " was edited but cannot be loaded; showing the previous version")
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
      c.sayError("Skipped queue/" & name & ": " & why &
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

proc step(c: AskCore; current: string; delta: int): string =
  ## The question `delta` places from `current` in the ranked list, wrapping.
  if c.questions.len == 0: return ""
  let i = c.indexOf(current)
  let n = c.questions.len
  let j = if i < 0: 0 else: (i + delta + n) mod n
  c.questions[j].id

proc stepIn(c: AskCore; n: NavState; delta: int): string =
  ## `step` within `n`'s filter: the matching question `delta` (±1) places
  ## from `n.current` in queue order, wrapping; from a question that does
  ## not match, the nearest matching one that way. "" when none matches.
  if not n.filter.active: return c.step(n.current, delta)
  var members: seq[int] = @[]
  for i, q in c.questions:
    if n.inScope(q): members.add i
  if members.len == 0: return ""
  let i = c.indexOf(n.current)
  let k = members.find(i)
  if k >= 0: return c.questions[members[(k + delta + members.len) mod members.len]].id
  if delta > 0:
    for m in members:
      if m > i: return c.questions[m].id
    return c.questions[members[0]].id
  for j in countdown(members.high, 0):
    if i >= 0 and members[j] < i: return c.questions[members[j]].id
  c.questions[members[^1]].id

proc navNext*(c: AskCore; n: var NavState): bool =
  ## The highest-ranked question that is not held and not yet seen in this
  ## sweep. When every one has been seen, a new sweep starts from the top.
  ## From a held question with none unseen, and when every other question
  ## is held, Next steps through the ranked list (so it cycles through the
  ## held ones instead of bouncing back to the one it came from).
  ## With a filter, all of this happens within the questions it matches.
  if c.questions.len == 0: return false
  var pick = ""
  for q in c.questions:
    if q.id != n.current and not c.held.hasKey(q.id) and q.id notin n.swept and n.inScope(q):
      pick = q.id
      break
  if pick.len == 0 and not c.held.hasKey(n.current):
    pick = c.topUnheldIn(n, exclude = n.current)
    if pick.len > 0:
      # A new sweep: the question on screen is not counted as seen in it, so
      # Next comes back to it once every other one was shown — a whole cycle
      # (`[H1, H2, N1, L1]`: H1 → H2 → N1 → L1 → H1 → … → L1 → H1).
      n.swept.clear()
  if pick.len == 0: pick = c.stepIn(n, 1)
  c.navMove(n, pick, remember = true)

proc navPrev*(c: AskCore; n: var NavState): bool =
  ## Back to the question visited before this one (a held one included, so
  ## Prev after a Send reaches its Cancel send). With no history left, the
  ## question before this one in the ranked list. With a filter, history
  ## entries it does not match are skipped (a held one is still reached)
  ## and the step is within the matches.
  while n.history.len > 0:
    let id = n.history.pop()
    let q = c.find(id)
    if id != n.current and q != nil and (n.inScope(q) or c.held.hasKey(id)):
      return c.navMove(n, id, remember = false)
  c.navMove(n, c.stepIn(n, -1), remember = false)

proc navAfterSubmit*(c: AskCore; n: var NavState): bool =
  ## The move after a Send from `n.current`: the highest-ranked question
  ## still waiting for an answer; the held one goes onto the history, so
  ## Prev comes back to it. With a filter, the highest-ranked unheld
  ## question it matches; none: `n` stays on the held one.
  c.navMove(n, c.topUnheldIn(n), remember = true)

proc activateFilter*(c: AskCore; n: var NavState): bool =
  ## A filter just set (Enter, a pill, spec §8 Filter): a viewer whose
  ## question it does not match goes to the highest-ranked unheld question
  ## it matches, else the first it matches; true when it moved.
  if not n.filter.active: return false
  let q = c.find(n.current)
  if q != nil and n.inScope(q): return false
  var pick = c.topUnheldIn(n)
  if pick.len == 0:
    let ids = c.filterIds(n.filter)
    if ids.len > 0: pick = ids[0]
  c.navMove(n, pick, remember = true)

proc setFilter*(c: AskCore; query: string; activate = true): int =
  ## The terminal's filter (FHA-REQ27): set (and activated) or, with no
  ## terms, cleared. The number of pending questions it matches.
  c.filter = parseFilter(query)
  var n = c.nav
  if activate and c.activateFilter(n): c.setNav(n)
  c.changed()
  c.filterIds(c.filter).len

proc next*(c: AskCore) =
  var n = c.nav
  if c.navNext(n): c.setNav(n)

proc prev*(c: AskCore) =
  var n = c.nav
  if c.navPrev(n): c.setNav(n)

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
    c.sayError("Could not write the answer to \"" & q.title & "\" (" &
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
      c.sayError("\"" & q.title & "\" was already answered; this answer was not written")
  except StoreError, OSError, IOError:
    c.sayError("The answer to \"" & q.title & "\" is written, but events.jsonl could not be appended: " &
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
      c.sayError(what & o.id & " failed: " & o.detail)

proc pollNotify*(c: AskCore) =
  if c.notify != nil: c.recordNotify(c.notify.poll())
  if c.commentNotify != nil: c.recordNotify(c.commentNotify.poll(), hkComment)
  if c.priorityNotify != nil: c.recordNotify(c.priorityNotify.poll(), hkPriority)

proc tick*(c: AskCore) =
  ## Commit every held send whose window has expired (in deadline order)
  ## and collect finished notify hooks. Call often from the loop. A mirror
  ## (`remote`) commits nothing: its server does.
  if c.remote != nil: return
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
             surface = sfTui; moveCurrent = true): SubmitResult =
  ## Hold an answer for the undo window and move on. `values` are the
  ## typed form values (`forms.collectValues`); they are checked against the page's form
  ## (`data-ah-required`) before anything is held. With `moveCurrent`
  ## false (a `fasthtml-ask client` pane) the terminal's `current` stays
  ## even when it shows this question.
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
  if c.remote != nil: return c.remote.submit(id, values, comment)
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
  # The terminal moves on only when it was showing this question: a Send
  # from a browser tab on another question leaves `current` where it is
  # (FHA-AREQ13; the tab moves itself, `navAfterSubmit`).
  if c.current == id and moveCurrent:
    var n = c.nav
    if c.navAfterSubmit(n): c.setNav(n)
  c.say("Sending the answer to \"" & q.title & "\" in " & $int(c.undoWindow) & " s")
  SubmitResult(status: ssHeld)

proc undo*(c: AskCore; id = ""; selectInCore = true): Option[HeldSend] =
  ## Cancel a held send — `id`'s, or the most recent one — before it is
  ## written. Its draft is restored and, with `selectInCore`, the question
  ## is put on the terminal's screen (a browser tab passes false: it shows
  ## the question itself). Nothing is written or sent.
  if c.remote != nil:
    let r = c.remote.undo(id)
    if r.isSome: c.changed()
    return r
  var target = id
  if target.len == 0:
    let l = c.latestHeld()
    if l.isNone: return none(HeldSend)
    target = l.get.id
  if not c.held.hasKey(target): return none(HeldSend)
  let h = c.held[target]
  c.held.del target
  c.drafts[target] = Draft(values: h.values, comment: h.comment, epoch: c.version + 1)
  if selectInCore: discard c.select(target)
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

const BlockingNoMessages* =
  "a blocking native question takes no messages: its session reads nothing until it is answered"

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
  if c.priorityOf(q).blocking:
    # A live native question (FHA-AREQ20): its session reads nothing until
    # its dialog is answered, so a message could never reach it.
    return CommentResult(message: BlockingNoMessages)
  if c.remote != nil: return c.remote.comment(id, text)
  let now = c.wallClock()
  let cid = newCommentId(now)
  # The asking side's line schema: id ts author surface revision text
  # (`revision`: the question's revision the message was written against).
  let entry = %*{"id": cid, "ts": rfc3339Utc(now), "author": "operator",
                 "surface": $surface, "revision": q.request.revision, "text": body}
  try:
    c.store.appendComment(id, entry)
  except StoreError, OSError, IOError:
    let msg = "could not write the message: " & getCurrentExceptionMsg()
    c.sayError("Message about \"" & q.title & "\": " & msg)
    return CommentResult(message: msg)
  let path = c.store.commentsPath(id)
  try:
    c.store.appendEvent(makeEvent("question.commented", q.request, path, cid, now))
  except StoreError, OSError, IOError:
    c.sayError("The message is written, but events.jsonl could not be appended: " & getCurrentExceptionMsg())
  if c.commentNotify.enabled:
    c.commentNotify.enqueue NotifyJob(id: id, args: @[cid], env: @[
      ("FASTHTML_ASK_ID", id), ("FASTHTML_ASK_COMMENT_ID", cid),
      ("FASTHTML_ASK_DIR", c.store.root), ("FASTHTML_ASK_COMMENTS_PATH", path),
      ("FASTHTML_ASK_REQUEST_PATH", q.qd.dir / "request.json"),
      ("FASTHTML_ASK_SURFACE", $surface)])
  q.loadComments()
  c.say("Sent a message about \"" & q.title & "\"")
  CommentResult(ok: true, commentId: cid)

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
  if c.remote != nil: return c.remote.setPriority(id, level)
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
    c.sayError(msg)
    return PriorityResult(status: psWriteFailed, message: msg)
  c.overrides = o
  c.overridesStamp = statStamp(c.store.sessionPrioritiesPath)
  discard c.sortQuestions()
  let now = c.wallClock()
  try:
    c.store.appendEvent(makeEvent("priority.changed", req, c.store.sessionPrioritiesPath,
                                  $fromLevel & " -> " & $p.get, now))
  except StoreError, OSError, IOError:
    c.sayError("The priority is set, but events.jsonl could not be appended: " & getCurrentExceptionMsg())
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
  j["effective_priority"] = %p.level
  j["boosted"] = %p.boosted
  j["priority_explanation"] = %p.explanation
  j["blocking"] = %p.blocking           # FHA-AREQ20: a live native question
  if p.blocking:
    j["badge"] = %BlockingBadge
    j["native_source"] = %q.request.nativeSource
    j["native_tool"] = %q.request.nativeTool

proc pageKey*(q: Question): string = q.id & ":" & $q.reloads

proc otherFieldsJson(q: Question): JsonNode =
  ## `{group: its Other text field's name}` (spec §4.4): the shell's empty
  ## choice check reads a group's `__other__` through it.
  result = newJObject()
  for (g, name) in q.form.otherFields: result[g] = %name

proc questionDetailJson*(c: AskCore; q: Question): JsonNode =
  ## One question as a surface shows it: the state's `current` and
  ## `GET /api/questions/<id>` (spec §5.2, §8). `draft` is the held answer
  ## while held, else the draft an Undo restored.
  result = %*{"id": q.id, "title": q.title, "type": q.qtype, "portable": q.portable, "scripted": q.scripted,
              "held": c.held.hasKey(q.id), "revision": q.request.revision,
              "updated_at": q.request.updatedAt,
              "page_key": q.pageKey, "reloads": q.reloads,
              "referenced_files": q.referencedFilesJson,
              "referenced_files_rejected": q.rejectedFilesJson,
              "comments": q.commentsJson, "choice_fields": %q.choiceFields,
              "other_fields": q.otherFieldsJson}
  c.addPriority(result, q)
  result.addOrigin(q.request)         # FHA-AREQ25
  if c.held.hasKey(q.id):
    result["draft"] = %*{"values": c.held[q.id].values, "comment": c.held[q.id].comment}
  elif c.drafts.hasKey(q.id):
    result["draft"] = %*{"values": c.drafts[q.id].values, "comment": c.drafts[q.id].comment,
                         "epoch": c.drafts[q.id].epoch}

proc commentsKey(q: Question): string =
  ## Changes whenever the thread does: its length and last message id.
  $q.comments.len & ":" &
    (if q.comments.len > 0 and q.comments[^1].kind == JObject: q.comments[^1]{"id"}.getStr else: "")

type
  QuestionStatus* = enum
    qsPending = "pending", qsAnswered = "answered", qsWithdrawn = "withdrawn",
    qsUnknown = "unknown"

proc questionStatusJson*(c: AskCore; id: string): JsonNode =
  ## Why `id` is not pending (spec §5.2): answered (with `answered_at`),
  ## withdrawn, or unknown; with its title when its request is still on
  ## disk. Only an id of §3's pattern touches the filesystem.
  result = %*{"id": id}
  if c.find(id) != nil:
    result["status"] = %($qsPending)
    return
  if not isValidId(id):
    result["status"] = %($qsUnknown)
    return
  var status = qsUnknown
  if c.store.isAnswered(id):
    status = qsAnswered
    let a = c.store.readAnswer(id)
    if a.isSome and a.get.kind == JObject and a.get.hasKey("answered_at"):
      result["answered_at"] = a.get["answered_at"]
  elif c.store.isWithdrawn(id):
    status = qsWithdrawn
  result["status"] = %($status)
  for dir in [c.store.questionDir(id), c.store.withdrawnDir / id]:
    let p = dir / "request.json"
    if fileExists(p):
      try:
        if getFileSize(p) <= MaxRequestBytes:
          let r = parseRequest(readFile(p), id)
          if r.title.len > 0:
            result["title"] = %r.title
            break
      except CatchableError:
        discard

proc heldJson*(c: AskCore): JsonNode =
  ## The held sends, latest first, with their remaining time: the state's
  ## `held`, and the whole of a countdown `tick` (server.nim).
  result = newJArray()
  var hs: seq[HeldSend] = @[]
  for _, h in c.held: hs.add h
  hs.sort(proc(a, b: HeldSend): int = cmp(b.order, a.order))
  for h in hs:
    let q = c.find(h.id)
    result.add %*{"id": h.id, "title": (if q != nil: q.title else: h.id),
                  "remaining_ms": int(c.remaining(h.id) * 1000), "surface": $h.surface}

proc blockingWaiting*(c: AskCore): seq[string] =
  ## The blocking questions not being sent, in queue order (FHA-AREQ20): what
  ## the surfaces' "N blocking" chip counts and goes to.
  for q in c.questions:
    if not c.held.hasKey(q.id) and c.priorityOf(q).blocking: result.add q.id

proc stateJson*(c: AskCore): JsonNode =
  ## The model both surfaces draw, as the web shell receives it.
  var qs = newJArray()
  for q in c.questions:
    let e = %*{"id": q.id, "title": q.title, "type": q.qtype,
              "created_at": q.request.createdAt, "asker": q.request.asker,
              "manager": q.request.manager, "portable": q.portable, "scripted": q.scripted,
              "held": c.held.hasKey(q.id), "revision": q.request.revision,
              "files": q.files.len, "comments": q.comments.len,
              "page_key": q.pageKey, "reloads": q.reloads,
              "comments_key": q.commentsKey,
              "draft_epoch": (if c.drafts.hasKey(q.id): c.drafts[q.id].epoch else: 0)}
    c.addPriority(e, q)
    e.addOrigin(q.request)            # FHA-AREQ25
    qs.add e
  let held = c.heldJson
  var cur: JsonNode = newJNull()
  let q = c.currentQuestion
  if q != nil: cur = c.questionDetailJson(q)
  %*{"version": c.version, "current": cur, "position": c.position,
     "total": c.questions.len, "pending": c.pendingCount, "questions": qs,
     "held": held, "undo_window_secs": c.undoWindow, "notice": c.notice,
     "blocking_waiting": (let bw = c.blockingWaiting; %*{"count": bw.len,
                          "next": (if bw.len > 0: bw[0] else: "")}),
     "error": (if c.errorId > 0: %*{"id": c.errorId, "message": c.errorMessage, "at": c.errorAt}
               else: newJNull())}
