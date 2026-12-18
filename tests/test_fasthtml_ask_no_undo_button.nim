## test_fasthtml_ask_no_undo_button — Undo Send without a button
## (docs/fasthtml-ask.md, "Undo Send"; FHA-AREQ14).
##
## The real terminal surface on the headless harness, a real state
## directory; only the clock is the `FakeClock` stand-in.
##
## falsifying_mutation: in `AskTui.paint` draw a "[ Undo ^Z ]" row while
##   anything is held — "after a Send no Undo button is on screen" fails.
## falsifying_mutation: in `AskTui.paint` print the held line's seconds once
##   (not `t.core.remaining` at each paint) — "the countdown ticks" fails.
## vacuity_guard: the held send is asserted held and its answer file absent
##   while the screen is checked, and the countdown is read at three clock
##   points that must give three different numbers.
## negative_control: with nothing held, row 0 has no "sending" count.

import std/[unittest, json, os, strutils, sequtils]
from std/unicode import runeLen
import isonim_tui
import isonim_tui/events
import isonim_tui/fasthtml/ask/[store, core, tui]
import ./fasthtml_ask_fixtures

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)

proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc setup(name: string): (string, AskCore, AskTui, FakeClock) =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  discard addQuestion(dir, "q-002", "Cache size", createdAt = "2026-12-16T10:01:00Z")
  let clock = newFakeClock()
  let core = newAskCore(initStore(dir), 15, nil, clock.fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(100, 32), core, "http://127.0.0.1:1/t/x/", dir)
  t.paint()
  (dir, core, t, clock)

proc countdown(t: AskTui): string =
  for r in t.screenText:
    let i = r.find("being sent in ")
    if i >= 0: return r[i + "being sent in ".len .. ^1].split(' ')[0]
  ""

suite "FastHTML Ask: Undo Send without a button (terminal)":
  test "after a Send no Undo button is on screen; row 0 counts the held send":
    let (dir, core, t, _) = setup("noundo-send")
    check "sending" notin t.screenText[0]          # negative control
    t.press("backspace")
    t.typeText("8")
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    check not fileExists(dir / "answers" / "q-001.json")
    check core.current == "q-002"
    check "Cache size" in t.screenText[1]
    check "1 pending · 1 sending" in t.screenText[0]
    check not t.anyRow("Undo")
    check not t.anyRow("^Z")                        # not even in the key help
    # No banner: only the originating-session row (FHA-AREQ25) is between the
    # title and the body.
    check t.screenText[2].startsWith(" From host-a:window-1")
    check t.bodyTop == 3

  test "Prev lands on the held question; the countdown ticks; u cancels with the draft":
    let (dir, core, t, clock) = setup("noundo-prev")
    t.press("backspace")
    t.typeText("8")
    t.press("s", {modCtrl})
    t.press("p", {modCtrl})
    check core.current == "q-001"
    check t.anyRow("This answer is being sent in 15 s")
    check t.anyRow("[ Cancel send: u ]")
    var seen: seq[string] = @[t.countdown]
    for _ in 0 ..< 2:
      clock.advance(1)
      core.tick()
      check t.needsPaint                            # repainted while anything is held
      t.paint()
      seen.add t.countdown
    check seen == @["15", "14", "13"]
    check core.isHeld("q-001") and not fileExists(dir / "answers" / "q-001.json")
    t.press("u")
    check not core.isHeld("q-001")
    check t.anyRow("│8 ")                            # the draft is back
    check not t.anyRow("being sent")

  test "a click on Cancel send, and Ctrl+Z with nothing drawn for it":
    let (_, core, t, _) = setup("noundo-click")
    t.press("s", {modCtrl})
    t.press("p", {modCtrl})
    var row = -1
    var col = -1
    for i, r in t.screenText:
      let c = r.find("[ Cancel send: u ]")
      if c >= 0:
        row = i
        col = r[0 ..< c].runeLen
    check row >= 0
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col + 3)))
    t.paint()
    check not core.isHeld("q-001")
    # Ctrl+Z still cancels the latest held send from another question.
    t.press("s", {modCtrl})
    check core.isHeld("q-001") and core.current == "q-002"
    t.press("z", {modCtrl})
    check not core.isHeld("q-001")
    check core.current == "q-001"
