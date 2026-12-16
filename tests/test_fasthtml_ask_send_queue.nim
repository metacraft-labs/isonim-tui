## test_fasthtml_ask_send_queue — the Undo Send window of FastHTML Ask
## (docs/fasthtml-ask.md, "Undo Send").
##
## Real state directory, real question files, real `/bin/sh` hook; only
## the clock is a stand-in (`FakeClock`, see fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: make `AskCore.submit` call `commit` immediately
##   (ignore `undoWindow`) — "submit holds" and "undo cancels" fail.
## falsifying_mutation: drop the `c.drafts[target] = …` line in `undo` —
##   "undo restores the draft" fails.
## vacuity_guard: every "nothing written" check is paired with a check
##   that the same path IS written after the window expires.

import std/[unittest, json, os, options, strutils, times]
import isonim_tui/fasthtml/ask/[store, core, notify, question]
import ./fasthtml_ask_fixtures

proc setup(name: string; window = 15.0; hook = ""): (string, AskCore, FakeClock) =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  discard addQuestion(dir, "q-002", "Cache size", createdAt = "2026-12-16T10:01:00Z")
  discard addQuestion(dir, "q-003", "Rollout", createdAt = "2026-12-16T10:02:00Z")
  let clock = newFakeClock()
  let runner = if hook.len > 0: newNotifyRunner(hook, timeoutSecs = 20) else: nil
  let core = newAskCore(initStore(dir), window, runner, clock.fn)
  core.rescan()
  (dir, core, clock)

proc waitForHooks(core: AskCore) =
  for _ in 0 ..< 500:
    core.tick()
    if not core.notify.busy: break
    sleep(10)
  core.tick()

suite "FastHTML Ask: the Undo Send window":
  test "rescan orders the queue and starts on the oldest question":
    let (_, core, _) = setup("order")
    check core.questions.len == 3
    check core.current == "q-001"
    check core.pendingCount == 3

  test "submit holds the answer and writes nothing during the window":
    let (dir, core, clock) = setup("holds")
    let r = core.submit("q-001", %*{"budget": 5, "alert": true, "why": "flaky"})
    check r.status == ssHeld
    check core.isHeld("q-001")
    check core.current == "q-002"          # moved on
    check core.pendingCount == 2
    clock.advance(14.9)
    core.tick()
    check not fileExists(dir / "answers" / "q-001.json")
    check eventsNamed(dir, "question.answered").len == 0
    # vacuity guard: the same path is written once the window expires.
    clock.advance(0.2)
    core.tick()
    check fileExists(dir / "answers" / "q-001.json")

  test "undo within the window cancels: nothing written, draft restored":
    let (dir, core, clock) = setup("undo")
    discard core.submit("q-001", %*{"budget": 7, "alert": false, "why": "x"},
                        comment = "first try")
    clock.advance(10)
    core.tick()
    let h = core.undo()
    check h.isSome and h.get.id == "q-001"
    check not core.isHeld("q-001")
    check core.current == "q-001"          # back on screen
    let d = core.draftFor("q-001")
    check d.isSome
    check d.get.values["budget"].getInt == 7
    check d.get.comment == "first try"
    clock.advance(60)
    core.tick()
    check not fileExists(dir / "answers" / "q-001.json")
    check readEvents(dir).len == 0
    check core.pendingCount == 3

  test "prev back to a held question, then cancel that send":
    let (dir, core, clock) = setup("prev-cancel")
    discard core.submit("q-001", %*{"budget": 1, "alert": true, "why": ""})
    discard core.submit("q-002", %*{"budget": 2, "alert": true, "why": ""})
    check core.current == "q-003"
    core.prev()
    check core.current == "q-002"
    core.prev()
    check core.current == "q-001"
    check core.isHeld("q-001")
    let h = core.undo(core.current)        # "Cancel send" on that question
    check h.isSome and h.get.id == "q-001"
    clock.advance(16)
    core.tick()
    check not fileExists(dir / "answers" / "q-001.json")
    check fileExists(dir / "answers" / "q-002.json")   # the other one went

  test "expiry writes the answer, logs question.answered, runs the hook":
    let marker = freshDir("hook-marker") / "ran"
    let (dir, core, clock) = setup("expiry",
      hook = "printf '%s %s\\n' \"$FASTHTML_ASK_SURFACE\" \"$FASTHTML_ASK_ANSWER_PATH\" > " &
             quoteShell(marker) & "; echo delivered-to")
    discard core.submit("q-002", %*{"budget": 9, "alert": true, "why": "ok"},
                        comment = "go", surface = sfWeb)
    clock.advance(15.01)
    core.tick()
    let ans = parseFile(dir / "answers" / "q-002.json")
    check ans["id"].getStr == "q-002"
    check ans["surface"].getStr == "web"
    check ans["response"]["budget"].getInt == 9
    check ans["comment"].getStr == "go"
    check ans["answered_at"].getStr.endsWith("Z")
    let answered = eventsNamed(dir, "question.answered")
    check answered.len == 1
    check answered[0]["id"].getStr == "q-002"
    check answered[0]["ah_session_id"].getStr == "session-123"
    check answered[0]["answer_path"].getStr == dir / "answers" / "q-002.json"
    waitForHooks(core)
    check readFile(marker).strip == "web " & dir / "answers" / "q-002.json"
    let delivered = eventsNamed(dir, "notify.delivered")
    check delivered.len == 1
    check delivered[0]["detail"].getStr == "delivered-to q-002"
    check core.find("q-002") == nil         # left the list

  test "a failing hook is logged as notify.failed":
    let (dir, core, clock) = setup("hook-fails", hook = "fail() { echo nope >&2; exit 3; }; fail")
    discard core.submit("q-001", %*{"budget": 1, "alert": false, "why": ""})
    clock.advance(16)
    core.tick()
    waitForHooks(core)
    let failed = eventsNamed(dir, "notify.failed")
    check failed.len == 1
    check "exit 3" in failed[0]["detail"].getStr
    check "nope" in failed[0]["detail"].getStr

  test "required fields block the submit":
    let (_, core, _) = setup("required")
    let r = core.submit("q-001", %*{"budget": nil, "alert": false, "why": ""})
    check r.status == ssMissingRequired
    check r.missing == @["Retries"]
    check not core.isHeld("q-001")

  test "a withdrawn question drops its held send without writing":
    let (dir, core, clock) = setup("withdrawn")
    discard core.submit("q-003", %*{"budget": 4, "alert": true, "why": ""})
    createDir(dir / "withdrawn")
    moveDir(dir / "queue" / "q-003", dir / "withdrawn" / "q-003")
    core.rescan()
    check not core.isHeld("q-003")
    check core.find("q-003") == nil
    clock.advance(20)
    core.tick()
    check not fileExists(dir / "answers" / "q-003.json")
    check "withdrawn" in core.notice

  test "quitting commits held sends at once":
    let (dir, core, _) = setup("quit")
    discard core.submit("q-001", %*{"budget": 2, "alert": true, "why": ""})
    core.flushAll()
    check fileExists(dir / "answers" / "q-001.json")
    check eventsNamed(dir, "question.answered").len == 1

  test "an existing answer is never overwritten":
    let (dir, core, clock) = setup("conflict")
    discard core.submit("q-001", %*{"budget": 2, "alert": true, "why": ""})
    writeFile(dir / "answers" / "q-001.json", "{\"id\": \"q-001\", \"by\": \"another\"}")
    clock.advance(16)
    core.tick()
    check parseFile(dir / "answers" / "q-001.json")["by"].getStr == "another"
    check eventsNamed(dir, "answer.conflict").len == 1
    check eventsNamed(dir, "question.answered").len == 0

  test "a zero window commits on submit":
    let (dir, core, _) = setup("zero", window = 0)
    let r = core.submit("q-001", %*{"budget": 2, "alert": true, "why": ""})
    check r.status == ssCommitted
    check fileExists(dir / "answers" / "q-001.json")

  test "structured types map to their response shapes":
    let dir = freshDir("structured")
    discard addQuestion(dir, "c-1", "Ship it?", html = "", qtype = "confirmation",
                        createdAt = "2026-12-16T09:00:00Z")
    discard addQuestion(dir, "o-1", "Pick", html = "", qtype = "options",
                        createdAt = "2026-12-16T09:01:00Z",
                        extra = %*{"options": [{"label": "Per run", "description": "d"}, "Global"]})
    discard addQuestion(dir, "t-1", "Why", html = "", qtype = "question",
                        createdAt = "2026-12-16T09:02:00Z", extra = %*{"prompt": "Explain"})
    let clock = newFakeClock()
    let core = newAskCore(initStore(dir), 1, nil, clock.fn)
    core.rescan()
    check core.questions.len == 3
    for q in core.questions: check q.portable
    discard core.submit("c-1", %*{"confirmed": "approve"})
    discard core.submit("o-1", %*{"selectedOptions": "Global"})
    check core.submit("t-1", %*{"text": ""}).status == ssMissingRequired
    discard core.submit("t-1", %*{"text": "because"})
    clock.advance(2)
    core.tick()
    check parseFile(dir / "answers" / "c-1.json")["response"] == %*{"confirmed": true}
    check parseFile(dir / "answers" / "o-1.json")["response"] == %*{"selectedOptions": ["Global"]}
    check parseFile(dir / "answers" / "t-1.json")["response"] == %*{"text": "because"}

  test "an html_entry that is not an .html file is refused":
    let dir = freshDir("entry-ext")
    discard addQuestion(dir, "q-x", "X", extra = %*{"html_entry": "page.xhtml"})
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    check core.find("q-x") == nil
    check "html_entry" in core.notice

  test "a hook that leaves a background child does not block the loop":
    let (dir, core, clock) = setup("hook-bg", hook = "bg() { sleep 30 & echo started; }; bg")
    discard core.submit("q-001", %*{"budget": 1, "alert": false, "why": ""})
    clock.advance(16)
    let t0 = epochTime()
    core.tick()
    waitForHooks(core)
    check epochTime() - t0 < 5
    let delivered = eventsNamed(dir, "notify.delivered")
    check delivered.len == 1
    check delivered[0]["detail"].getStr == "started"

  test "quitting records the notify outcome of every flushed answer":
    let (dir, core, _) = setup("quit-hooks", hook = "printf ok")
    discard core.submit("q-001", %*{"budget": 2, "alert": true, "why": ""})
    discard core.submit("q-002", %*{"budget": 3, "alert": true, "why": ""})
    core.flushAll()
    check eventsNamed(dir, "question.answered").len == 2
    check eventsNamed(dir, "notify.delivered").len == 2

  test "hooks still running at the quit deadline are killed and reported":
    let dir = freshDir("quit-slow")
    discard addQuestion(dir, "q-001", "A", createdAt = "2026-12-16T10:00:00Z")
    let runner = newNotifyRunner("slow() { sleep 30; }; slow", timeoutSecs = 0.5)
    let core = newAskCore(initStore(dir), 15, runner, newFakeClock().fn)
    core.rescan()
    discard core.submit("q-001", %*{"budget": 2, "alert": true, "why": ""})
    let t0 = epochTime()
    core.flushAll()
    check epochTime() - t0 < 10
    let failed = eventsNamed(dir, "notify.failed")
    check failed.len == 1
    check "killed" in failed[0]["detail"].getStr
