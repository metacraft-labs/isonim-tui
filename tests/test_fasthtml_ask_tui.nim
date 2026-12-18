## test_fasthtml_ask_tui — the terminal surface of FastHTML Ask (spec
## docs/fasthtml-ask.md), headless.
##
## The real isonim-tui stack (renderer, widgets, compositor, focus
## manager) on a headless driver, the real state directory and hook; keys
## go through the same `handleEvent` the PosixDriver feeds. Only the clock
## is the `FakeClock` stand-in (fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `AskTui.paint`, stop drawing `headerLine` —
##   "the URL is on row 0" fails.
## falsifying_mutation: in `AskTui.currentView`, ignore a restored draft
##   (`draft.isSome` branch) — "Prev and cancel restores the draft" fails
##   (the field shows the page's initial value).
## falsifying_mutation: make `AskCore.submit` commit at once — "submit
##   holds" fails.
## vacuity_guard: the answer file is asserted absent before expiry and
##   present, with the typed value, after it.

import std/[unittest, json, os, strutils, sequtils]
import isonim_tui
import isonim_tui/events
import isonim_tui/fasthtml/ask/[store, core, notify, tui]
import ./fasthtml_ask_fixtures

proc anyRow(t: AskTui; needle: string): bool =
  t.screenText.anyIt(needle in it)

proc rowOf(t: AskTui; needle: string): int =
  for i, r in t.screenText:
    if needle in r: return i
  -1

proc setupTui(name: string; hook = ""): (string, AskCore, AskTui, FakeClock) =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  discard addQuestion(dir, "q-002", "Cache size", createdAt = "2026-12-16T10:01:00Z")
  let clock = newFakeClock()
  let runner = if hook.len > 0: newNotifyRunner(hook, timeoutSecs = 20) else: nil
  let core = newAskCore(initStore(dir), 3, runner, clock.fn)
  core.rescan()
  let h = newTerminalTestHarness(100, 40)
  let t = newAskTui(h, core, "http://example.test:8080/t/abc/", dir)
  t.paint()
  (dir, core, t, clock)

proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

suite "FastHTML Ask: the terminal surface":
  test "the URL is on row 0 and the rendered question below it":
    let (_, _, t, _) = setupTui("render")
    let rows = t.screenText
    check "http://example.test:8080/t/abc/" in rows[0]
    check "◀ Prev" in rows[0] and "Next ▶" in rows[0]
    check "1/2" in rows[0]
    check "2 pending" in rows[0]
    check "Retry budget" in rows[1]
    check t.rowOf("The importer retries failed uploads") > 1
    check t.rowOf("Retries") > t.rowOf("The importer")
    check t.anyRow("[x] Alert after the last retry")
    check t.anyRow("[ Send Answer (^S) ]")
    check t.anyRow("Comment — sent with the answer")
    check t.anyRow("[ Send Message (^O) ]")

  test "keyboard: submit holds the answer, nothing is written":
    let (dir, core, t, clock) = setupTui("hold")
    # Focus starts on the first field (Retries, value 3).
    t.press("backspace")
    t.typeText("5")
    t.paint()
    check t.anyRow("5")
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    check core.current == "q-002"
    # No Undo button or banner on the next question (FHA-AREQ14): row 0
    # counts the held send, and the body starts right under the origin row
    # (FHA-AREQ25).
    check "1 sending" in t.screenText[0]
    check not t.anyRow("Undo")
    check not t.anyRow("Sending “")
    check t.screenText[2].startsWith(" From host-a:window-1")
    check t.bodyTop == 3
    check "Cache size" in t.screenText[1]
    check not fileExists(dir / "answers" / "q-001.json")
    check eventsNamed(dir, "question.answered").len == 0
    clock.advance(2)
    core.tick()
    t.press("p", {modCtrl})              # Prev: the held question, its countdown
    check core.current == "q-001"
    check t.anyRow("This answer is being sent in 1 s")
    check not fileExists(dir / "answers" / "q-001.json")

  test "Prev back to the held question and cancel restores the draft":
    let (dir, core, t, clock) = setupTui("prev-cancel")
    t.press("backspace")
    t.typeText("7")
    t.press("tab")                       # to the checkbox
    t.press("space")                     # uncheck Alert
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    t.press("p", {modCtrl})              # Prev
    check core.current == "q-001"
    check t.anyRow("This answer is being sent")
    t.press("u")                         # Cancel send
    check not core.isHeld("q-001")
    t.paint()
    check t.anyRow("[ ] Alert after the last retry")
    check t.anyRow("7")
    clock.advance(30)
    core.tick()
    check not fileExists(dir / "answers" / "q-001.json")
    check readEvents(dir).len == 0
    # The restored draft is what gets sent next time.
    t.press("s", {modCtrl})
    clock.advance(3.5)
    core.tick()
    let ans = parseFile(dir / "answers" / "q-001.json")
    check ans["response"]["budget"].getInt == 7
    check ans["response"]["alert"].getBool == false

  test "Ctrl+Z undoes the latest send from any question":
    let (dir, core, t, clock) = setupTui("ctrl-z")
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    t.press("z", {modCtrl})
    check not core.isHeld("q-001")
    check core.current == "q-001"
    clock.advance(10)
    core.tick()
    check not fileExists(dir / "answers" / "q-001.json")

  test "expiry writes the answer, logs it and runs the hook":
    let marker = freshDir("tui-hook") / "ran"
    let (dir, core, t, clock) = setupTui("expiry",
      hook = "printf '%s %s' \"$1\" \"$FASTHTML_ASK_SURFACE\" > " & quoteShell(marker) & "; true")
    t.press("backspace")
    t.typeText("9")
    t.press("s", {modCtrl})
    check not fileExists(dir / "answers" / "q-001.json")
    clock.advance(3.1)
    core.tick()
    let ans = parseFile(dir / "answers" / "q-001.json")
    check ans["surface"].getStr == "tui"
    check ans["response"]["budget"].getInt == 9
    check ans["response"]["alert"].getBool == true
    check eventsNamed(dir, "question.answered").len == 1
    for _ in 0 ..< 300:
      core.tick()
      if not core.notify.busy: break
      sleep(10)
    check eventsNamed(dir, "notify.delivered").len == 1
    t.paint()
    check "1 pending" in t.screenText[0]

  test "a required field blocks the send and says so":
    let (dir, core, t, _) = setupTui("required")
    t.press("backspace")                 # empties Retries (data-ah-required)
    t.press("s", {modCtrl})
    check not core.isHeld("q-001")
    check t.anyRow("Required: Retries")
    check not fileExists(dir / "answers" / "q-001.json")

  test "Next and Prev buttons respond to the mouse":
    let (_, core, t, _) = setupTui("mouse")
    let row0 = t.screenText[0]
    let col = row0.find("Next ▶")
    check col > 0
    # Byte offset → cell column: the row is ASCII up to "Next".
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, 0, col + 1)))
    t.paint()
    check core.current == "q-002"

  test "a non-portable question shows its title and URL":
    let dir = freshDir("nonportable")
    discard addQuestion(dir, "q-np", "Live preview",
      html = "<html><body><h1>x</h1><iframe src='https://example.com'></iframe><script>1</script></body></html>")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 30), core, "http://h:1/t/x/", dir)
    t.paint()
    check t.anyRow("needs a web browser")
    check t.anyRow("http://h:1/t/x/q/q-np/")
    check t.anyRow("element  iframe")

  test "an empty queue says where questions come from":
    let dir = freshDir("empty")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 20), core, "http://h:1/t/x/", dir)
    t.paint()
    check t.anyRow("No pending questions")
    check "http://h:1/t/x/" in t.screenText[0]

  test "after a resize the whole screen is painted again":
    # tmux sends SIGWINCH when it creates the window, usually with the same
    # size. The app clears the screen; the next paint must then draw every
    # row, not only the rows that changed since the last frame.
    let (_, _, t, _) = setupTui("resize")
    t.h.clearBytesEmitted()
    let clear = t.resizeTo(t.h.cols, t.h.rows)
    check clear == "\x1b[2J"
    t.paint()
    let bytes = t.h.bytesEmitted
    check "http://example.test:8080/t/abc/" in bytes
    check "Retry budget" in bytes
    check "retries failed uploads" in bytes
    check "^Q" in bytes and " quit" in bytes   # the key help (styled per key)
    # The driver event takes the same path and leaves the clear to write.
    t.h.clearBytesEmitted()
    t.handleEvent(TerminalEvent(kind: ekResize, resize: ResizeEvent(cols: 90, rows: 30)))
    check t.pendingOutput == "\x1b[2J"
    t.paint()
    check "Retry budget" in t.h.bytesEmitted
    check t.screenText[0].len <= 90
