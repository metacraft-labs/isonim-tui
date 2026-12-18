## test_fasthtml_ask_errors — every error on the screen the operator is
## looking at (docs/fasthtml-ask.md, "Errors"; FHA-AREQ15).
##
## Real failures, not simulated ones: an `answers/` directory the process
## cannot write, a notify hook that exits 3 through /bin/sh, a malformed
## `session-priorities.json`, a queue entry without a request.json. The
## terminal surface runs on the headless harness; only the clock is the
## `FakeClock` stand-in.
##
## falsifying_mutation: make `AskCore.sayError` only set `notice` (no
##   `errorId`) — every "error row" check fails.
## falsifying_mutation: in `AskCore.recordNotify` call `say` for a failed
##   hook — "a failing notify hook for A shows on B" fails.
## falsifying_mutation: in `AskTui.paint` skip the error row — every
##   white-on-red check fails.
## vacuity_guard: each failure is first asserted real (the answer file
##   absent and the send still held, the hook's `notify.failed` event) and
##   the terminal asserted on the other question before the screen is read.
## negative_control: an informational notice (`say`) draws no error row and
##   leaves `error` unchanged.

import std/[unittest, json, os, strutils, sequtils]
import isonim_tui
import isonim_tui/events
import isonim_tui/fasthtml/ask/[store, core, notify, tui]
import ./fasthtml_ask_fixtures

const ErrBg = rgbColor(0xa3, 0x28, 0x3a)

proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc setup(name: string; hook = ""): (string, AskCore, AskTui, FakeClock) =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-a", "Question A", createdAt = "2026-12-16T10:00:00Z")
  discard addQuestion(dir, "q-b", "Question B", createdAt = "2026-12-16T10:01:00Z")
  let clock = newFakeClock()
  let runner = if hook.len > 0: newNotifyRunner(hook, timeoutSecs = 20) else: nil
  let core = newAskCore(initStore(dir), 2, runner, clock.fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(100, 30), core, "http://127.0.0.1:1/t/x/", dir)
  t.paint()
  (dir, core, t, clock)

proc originRows(t: AskTui): int =
  ## 1 when row 2 is the originating-session row (FHA-AREQ25; the fixtures'
  ## questions name their asker), which the error row goes below.
  if t.screenText[2].startsWith(" From "): 1 else: 0

proc errorRowShown(t: AskTui; needle: string): bool =
  ## The row under the title (and the origin row) names it, in white on the
  ## error red, and the body starts below.
  let r = 2 + t.originRows
  t.bodyTop == r + 1 and needle in t.screenText[r] and "⚠" in t.screenText[r] and
    t.h.cellAt(r, 2).bg == ErrBg and t.h.cellAt(r, 40).bg == ErrBg and
    "[ Dismiss ^E ]" in t.screenText[r]

proc sendAAndMoveToB(core: AskCore; t: AskTui) =
  t.press("s", {modCtrl})
  doAssert core.isHeld("q-a") and core.current == "q-b"

suite "FastHTML Ask: errors on the terminal, whatever question is shown":
  test "an answer to A that cannot be written shows on B":
    let (dir, core, t, clock) = setup("err-write")
    sendAAndMoveToB(core, t)
    setFilePermissions(dir / "answers", {fpUserRead, fpUserExec})
    defer: setFilePermissions(dir / "answers", {fpUserRead, fpUserWrite, fpUserExec})
    clock.advance(3)
    core.tick()
    t.paint()
    check not fileExists(dir / "answers" / "q-a.json")
    check core.isHeld("q-a")                        # kept and retried
    check "Question B" in t.screenText[1]
    check core.errorId == 1
    check t.errorRowShown("Could not write the answer to \"Question A\"")
    let st = core.stateJson
    check st["error"]["id"].getInt == 1
    check "Question A" in st["error"]["message"].getStr
    check st["error"]["at"].getStr.len > 0

  test "a failing notify hook for A shows on B; a later notice leaves it; Ctrl+E; a newer one again":
    let (dir, core, t, clock) = setup("err-hook", hook = "exit 3")
    sendAAndMoveToB(core, t)
    clock.advance(3)
    core.tick()
    check fileExists(dir / "answers" / "q-a.json")
    for _ in 0 ..< 500:
      core.tick()
      if not core.notify.busy: break
      sleep(10)
    core.tick()
    t.paint()
    check eventsNamed(dir, "notify.failed").len == 1
    check "Question B" in t.screenText[1]
    check t.errorRowShown("Notification for q-a failed")
    # An informational notice afterwards does not hide or replace it.
    core.say("Sent a message about \"Question B\"")
    t.paint()
    check core.errorId == 1
    check t.errorRowShown("Notification for q-a failed")
    t.press("e", {modCtrl})
    check t.bodyTop == 2 + t.originRows
    check not t.screenText.anyIt("Dismiss" in it)
    # A newer error shows again.
    writeFile(dir / "session-priorities.json", "{not json")
    clock.advance(1)
    core.rescan()
    t.paint()
    check core.errorId == 2
    check t.errorRowShown("session-priorities.json")

  test "a skipped queue entry and an edit that cannot be loaded":
    let (dir, core, t, _) = setup("err-queue")
    createDir(dir / "queue" / "q-broken")
    core.rescan()
    t.paint()
    check t.errorRowShown("Skipped queue/q-broken")
    t.press("e", {modCtrl})
    writeFile(dir / "queue" / "q-a" / "request.json", "{")
    core.rescan()
    t.paint()
    check t.errorRowShown("cannot be loaded")

  test "an informational notice alone draws no error row (negative control)":
    let (_, core, t, _) = setup("err-none")
    t.press("s", {modCtrl})                         # "Sending the answer to …"
    core.say("Updated \"Question B\" (rev 2)")
    t.paint()
    check core.errorId == 0
    check core.stateJson["error"].kind == JNull
    check t.originRows == 1                         # vacuity: the origin row is drawn
    check t.bodyTop == 2 + t.originRows
    check t.h.cellAt(2, 2).bg != ErrBg and t.h.cellAt(3, 2).bg != ErrBg
