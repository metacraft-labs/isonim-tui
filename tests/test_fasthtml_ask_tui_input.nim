## test_fasthtml_ask_tui_input — FHA-M7: the terminal surface's mouse and
## keyboard (docs/fasthtml-ask.md, "The terminal surface").
##
## The real isonim-tui stack on the headless harness, the real state
## directory; events go through the same `handleEvent` the PosixDriver
## feeds, mouse coordinates 0-based as `events.MouseEvent` defines them
## (the PosixDriver's 1-based SGR reports are converted in
## `input/parser.translate`, proved by test_input_mouse_sgr_corpus and, end
## to end, by test_real_fasthtml_ask). Only the clock is the `FakeClock`.
##
## Every click is aimed the way an operator aims it: at the screen row and
## column where the test FINDS the control's text on the screen. A click
## that resolved against anything but what is drawn there (an off-by-one
## row, a stale map after scrolling, a body that did not move down under
## the error row) selects a neighbour and fails the exact-value checks.
##
## falsifying_mutation: in `AskTui.paint`, record each body row one screen
##   row lower (`t.shown.add (top + used + 1, …)`) — every click check fails
##   (the click lands on the row above's control).
## falsifying_mutation: in `AskTui.paint`, keep `top = 2` when the error row is
##   drawn — "with the error row visible" fails.
## falsifying_mutation: in `clickBody`, select `vr.sub + 1` for a radio —
##   the three radio cases fail.
## falsifying_mutation: make `isBackTab` ignore "shift+tab" (the old
##   behaviour) — "Shift+Tab as the PosixDriver spells it" fails.
## vacuity_guard: each click asserts the row it aims at shows the option's
##   text (and that the scroll offset / banner state is the one under test)
##   before clicking, and that the value was something else before.
## negative_control: a click one column left of `◀ Prev` and a click on the
##   file text beside the viewer's list change nothing.

import std/[unittest, json, os, strutils, sequtils, options]
import isonim_tui
import isonim_tui/events
import isonim_tui/text/width
import isonim_tui/fasthtml/ask/[store, core, tui]
import ./fasthtml_ask_fixtures

const DeployForm = """<!doctype html>
<html><head><meta charset="utf-8"><title>Deploy plan</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body>
<h1>Deploy plan</h1>
<p>The release train leaves on Thursday. Pick how the new build rolls out.</p>
<p>Rolling replaces hosts a batch at a time; canary sends a slice of traffic first;
blue/green switches all traffic at once after a full second fleet is up.</p>
<p>The on-call engineer is paged when the rollout starts if you ask for it.</p>
<form class="ah-stack">
  <label for="region">Region</label>
  <input id="region" type="text" name="region" value="eu-1">
  <fieldset><legend>Strategy</legend>
    <label><input type="radio" name="strategy" value="rolling" checked> Rolling</label>
    <label><input type="radio" name="strategy" value="canary"> Canary</label>
    <label><input type="radio" name="strategy" value="bluegreen"> Blue/green</label>
  </fieldset>
  <label><input type="checkbox" name="notify"> Notify on-call</label>
  <label for="envs">Environments</label>
  <select id="envs" name="envs" multiple>
    <option value="dev">Dev</option><option value="stage">Stage</option><option value="prod">Prod</option>
  </select>
  <label for="size">Batch size</label>
  <select id="size" name="size">
    <option value="s">Small</option><option value="m" selected>Medium</option><option value="l">Large</option>
  </select>
  <label for="notes">Notes</label>
  <textarea id="notes" name="notes"></textarea>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""

proc rowOf(t: AskTui; needle: string): int =
  for i, r in t.screenText:
    if needle in r: return i
  -1

proc colOf(t: AskTui; row: int; needle: string): int =
  ## The cell column of `needle` on `row` (the rows are drawn from cells, so
  ## count runes before the match).
  let s = t.screenText[row]
  let b = s.find(needle)
  if b < 0: return -1
  displayWidth(s[0 ..< b])

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)

proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc click(t: AskTui; row, col: int) =
  t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
  t.paint()

proc clickText(t: AskTui; needle: string; offset = 0) =
  ## Click on `needle` where it is drawn (checked to be on screen).
  let r = t.rowOf(needle)
  doAssert r >= 0, "not on screen: " & needle & "\n" & t.screenText.join("\n")
  t.click(r, t.colOf(r, needle) + offset)

proc wheel(t: AskTui; down: bool; row = 10) =
  var ev = newMouseTerminalEvent("scroll", newMouseEvent(
    (if down: mbWheelDown else: mbWheelUp), row, 5))
  ev.kind = ekScroll
  t.handleEvent(ev)
  t.paint()

proc bodyFocusRows(t: AskTui): seq[int] =
  ## The body rows whose gutter shows the focus marker `▶`.
  for sr in t.screenRows:
    if t.screenText[sr.row].startsWith("▶"): result.add sr.row

proc setup(name: string; rows = 26; cols = 100; second = false):
    (string, AskCore, AskTui, FakeClock) =
  let dir = freshDir(name)
  if second:
    discard addQuestion(dir, "q-000", "Retry budget", createdAt = "2026-12-16T09:00:00Z")
  discard addQuestion(dir, "q-001", "Deploy plan", html = DeployForm,
                      createdAt = "2026-12-16T10:00:00Z")
  let clock = newFakeClock()
  let core = newAskCore(initStore(dir), 3, nil, clock.fn)
  core.rescan()
  # One row more than asked for: the fixtures name their session, so row 2 is
  # the origin row (FHA-AREQ25) and the body keeps the height these cases were
  # measured at.
  let t = newAskTui(newTerminalTestHarness(cols, rows + 1), core, "http://example.test/t/abc/", dir)
  t.paint()
  doAssert t.screenText[2].startsWith(" From host-a:window-1"), t.screenText[2]
  (dir, core, t, clock)

template pickEachRadio(t: AskTui) =
  ## Click every radio option where it is drawn; each click selects exactly it.
  ## A template, so its checks fail the test that uses it.
  let all = ["Rolling", "Canary", "Blue/green"]
  let start = all.find(t.fieldValue("strategy"))
  var order: seq[string] = @[]
  for k in 1 .. 4: order.add all[(start + k) mod all.len]   # never the current one first
  for label in order:
    let before = t.fieldValue("strategy")
    check before != label                                 # vacuity: it changes
    let r = t.rowOf(") " & label)
    check r >= t.bodyTop
    check label in t.screenText[r]                        # aimed at its own row
    t.clickText(") " & label, offset = 3)
    check t.fieldValue("strategy") == label
    check t.focusedKind == some(fkRadios)
    check t.focusedOption == ["Rolling", "Canary", "Blue/green"].find(label)
    check ("(•) " & label) in t.screenText[t.rowOf(") " & label)]
    for other in ["Rolling", "Canary", "Blue/green"]:
      if other != label: check t.anyRow("( ) " & other)

suite "FHA-M7: mouse clicks hit the control drawn under them":
  test "radio options at scrollTop 0":
    let (_, _, t, _) = setup("click-radio-top", rows = 40)
    check t.scrollTop == 0
    check t.bodyTop == 3                                  # below the origin row
    t.pickEachRadio()

  test "radio options when scrolled down (scrollTop > 0), by wheel and by offset":
    let (_, _, t, _) = setup("click-radio-scrolled", rows = 22)
    t.wheel(down = true)
    check t.scrollTop == 3
    check t.anyRow("more above")
    t.pickEachRadio()
    t.setScrollTop(7)
    t.paint()
    check t.scrollTop == 7
    t.pickEachRadio()
    # The wheel moved the view only: focus stayed on the radios after the
    # clicks, and the first row of the page is off screen.
    check not t.anyRow("The release train leaves")

  test "radio options with the error row visible (the body starts on row 4)":
    let (_, core, t, _) = setup("click-radio-banner", rows = 30, second = true)
    t.press("s", {modCtrl})                               # hold q-000, move to q-001
    check core.isHeld("q-000")
    check core.current == "q-001"
    check t.bodyTop == 3                                  # no Undo banner (FHA-AREQ14)
    core.sayError("a background failure")                 # the error row (FHA-AREQ15)
    t.paint()
    check t.bodyTop == 4                                  # under the origin row
    check "a background failure" in t.screenText[3]
    t.pickEachRadio()
    t.wheel(down = true)
    check t.scrollTop > 0
    t.pickEachRadio()

  test "the checkbox, the multi-select and the select":
    let (_, _, t, _) = setup("click-controls", rows = 44)
    check t.fieldValue("Notify on-call") == "false"
    t.clickText("[ ] Notify on-call", offset = 1)
    check t.fieldValue("Notify on-call") == "true"
    check t.focusedKind == some(fkCheckbox)
    t.clickText("[x] Notify on-call", offset = 6)
    check t.fieldValue("Notify on-call") == "false"
    # Multi-select: each click toggles exactly the option under it.
    t.clickText("[ ] Stage")
    check t.fieldValue("Environments") == "Stage"
    t.clickText("[ ] Prod", offset = 5)
    check t.fieldValue("Environments") == "Stage,Prod"
    t.clickText("[x] Stage")
    check t.fieldValue("Environments") == "Prod"
    check t.focusedKind == some(fkMultiCheck)
    check t.focusedOption == 1
    # Select: a click on its face opens it, a click on an option picks it.
    check t.fieldValue("Batch size") == "Medium"
    t.clickText("Medium")
    check t.focusedKind == some(fkSelect)
    check t.anyRow("Large")
    check t.anyRow("Small")
    t.clickText("Large")
    check t.fieldValue("Batch size") == "Large"
    check not t.anyRow("Small")                           # closed again

  test "text fields focus and put the caret where they are clicked":
    let (_, _, t, _) = setup("click-text", rows = 44)
    check t.focusedLabel == "Region"
    t.press("tab")                                        # away from Region
    check t.focusedKind == some(fkRadios)
    let r = t.rowOf("│eu-1")
    check r > 0
    let c0 = t.colOf(r, "eu-1")
    t.click(r, c0 + 2)                                    # on the "-"
    check t.focusedLabel == "Region"
    check t.caretCol == c0 + 2
    t.typeText("X")
    t.paint()
    check t.fieldValue("Region") == "euX-1"
    # Right of the text: the caret goes to the end.
    t.click(r, c0 + 30)
    t.typeText("9")
    t.paint()
    check t.fieldValue("Region") == "euX-19"
    # The textarea: focus on click, typing goes in.
    let nr = t.rowOf("Notes") + 2
    check t.screenRows.anyIt(it.row == nr and it.fieldKind == fkTextArea)
    t.click(nr, 6)
    check t.focusedKind == some(fkTextArea)
    t.typeText("go")
    t.handleEvent(keyEvent("enter"))
    t.typeText("slowly")
    t.paint()
    check t.fieldValue("Notes") == "go\nslowly"
    # A click on the first text row, after "go", puts the caret there.
    t.click(nr, 4 + 2)
    t.typeText("!")
    t.paint()
    check t.fieldValue("Notes") == "go!\nslowly"

  test "Send Answer and Send Message buttons":
    let (dir, core, t, _) = setup("click-buttons", rows = 44)
    # Send Message with an empty comment says so and focuses the comment.
    t.clickText("[ Send Message (^O) ]", offset = 4)
    check t.anyRow("Type a message in the comment field first.")
    check t.focusedKind == some(fkComment)
    t.typeText("why Thursday?")
    t.paint()
    t.clickText("[ Send Message (^O) ]", offset = 4)
    check t.anyRow("Messages (1)")
    check not core.isHeld("q-001")
    check readFile(dir / "queue" / "q-001" / "comments.jsonl").contains("why Thursday?")
    t.clickText("[ Send Answer (^S) ]", offset = 2)
    check core.isHeld("q-001")
    check t.anyRow("This answer is being sent")

  test "header and banner controls; a click beside them does nothing":
    let (_, core, t, _) = setup("click-header", rows = 30, second = true)
    check core.current == "q-000"
    let prev = t.colOf(0, "◀ Prev")
    let next = t.colOf(0, "Next ▶")
    t.click(0, prev - 1)                                  # negative control
    check core.current == "q-000"
    t.click(0, next + 5)                                  # the last cell of "Next ▶"
    check core.current == "q-001"
    t.click(0, next + 6)                                  # just right of it: nothing
    check core.current == "q-001"
    t.click(0, prev)
    check core.current == "q-000"
    t.press("s", {modCtrl})
    check core.isHeld("q-000")
    check not t.anyRow("Undo")                            # no Undo button (FHA-AREQ14)
    t.press("z", {modCtrl})                               # the quiet shortcut
    check not core.isHeld("q-000")
    check t.bodyTop == 3
    # The error row's Dismiss (under the origin row), at its own cells only.
    core.sayError("hook failed")
    t.paint()
    let dismiss = t.colOf(3, "[ Dismiss ^E ]")
    check dismiss > 0
    t.click(3, dismiss - 2)                               # beside it: nothing
    check t.bodyTop == 4
    t.click(3, dismiss + 3)
    t.paint()
    check t.bodyTop == 3
    # Cancel send on the held question's own screen.
    t.press("s", {modCtrl})
    t.press("p", {modCtrl})
    check core.current == "q-000"
    t.clickText("[ Cancel send: u ]", offset = 2)
    check not core.isHeld("q-000")

  test "the more-below and more-above rows scroll":
    let (_, _, t, _) = setup("click-more", rows = 20)
    check t.scrollTop == 0
    t.clickText("more below")
    let s = t.scrollTop
    check s > 0
    t.clickText("more above")
    check t.scrollTop < s

  test "the referenced-files viewer: switcher, Close, list; a click on the text is not on the list":
    let dir = freshDir("click-files")
    let qdir = addQuestion(dir, "q-001", "Deploy plan", html = DeployForm,
      createdAt = "2026-12-16T10:00:00Z",
      extra = %*{"referenced_files": [
        %*{"id": "f-01", "label": "plan.md", "origin": "host-x:~/r", "rev": "abc", "kind": "file",
           "src": "files/f-01", "size": 10, "truncated": false},
        %*{"id": "f-02", "label": "notes.md", "origin": "host-x:~/r", "rev": "abc", "kind": "file",
           "src": "files/f-02", "size": 10, "truncated": false}]})
    createDir(qdir / "files")
    var lines = ""
    for i in 1 .. 80: lines.add "plan line " & $i & "\n"
    writeFile(qdir / "files" / "f-01", lines)
    writeFile(qdir / "files" / "f-02", "notes line 1\n")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(110, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    t.clickText("[Files (2)]", offset = 3)
    check t.filesOpen and t.fileIdx == 0
    check t.anyRow("plan line 1")
    # The file text on the list's second row: not a list click.
    let r2 = t.rowOf("notes.md")
    t.click(r2, t.colOf(r2, "plan line") + 2)
    check t.fileIdx == 0
    t.click(r2, 4)                                        # the list entry itself
    check t.fileIdx == 1
    let sw = t.rowOf("[ Close Esc ]")
    t.click(sw, t.colOf(sw, "▶"))                         # ▶ wraps to the first
    check t.fileIdx == 0
    t.click(sw, t.colOf(sw, "◀"))
    check t.fileIdx == 1
    t.press("[")
    check t.fileIdx == 0
    t.wheel(down = true)
    check t.fileTop == 3
    t.clickText("[ Close Esc ]", offset = 2)
    check not t.filesOpen
    check t.anyRow("Region")

suite "FHA-M7: the keyboard":
  test "a whole form answered from the keyboard, undone, and sent":
    let (dir, core, t, clock) = setup("keys-form", rows = 24)
    check t.focusedLabel == "Region"
    t.press("backspace")
    t.typeText("2")
    t.paint()
    check t.fieldValue("Region") == "eu-2"
    t.press("enter")                                      # Enter: the next field
    check t.focusedKind == some(fkRadios)
    check t.focusedOption == 0
    t.press("down")
    t.press("down")
    check t.focusedOption == 2
    check t.fieldValue("strategy") == "Rolling"           # moving does not select
    t.press("space")
    check t.fieldValue("strategy") == "Blue/green"
    t.press("up")
    t.press("enter")                                      # Enter selects a radio too
    check t.fieldValue("strategy") == "Canary"
    t.press("tab")
    check t.focusedKind == some(fkCheckbox)
    t.press("space")
    check t.fieldValue("Notify on-call") == "true"
    t.press("down")                                       # into the multi-select
    check t.focusedKind == some(fkMultiCheck)
    check t.focusedOption == 0
    t.press("space")
    t.press("down")
    t.press("down")
    t.press("space")
    check t.fieldValue("Environments") == "Dev,Prod"
    t.press("tab")
    check t.focusedKind == some(fkSelect)
    t.press("enter")                                      # open
    check t.anyRow("Small")
    t.press("up")
    t.press("enter")                                      # pick Small, close
    check t.fieldValue("Batch size") == "Small"
    t.press("right")                                      # ←→ change it in place
    check t.fieldValue("Batch size") == "Medium"
    t.press("tab")
    check t.focusedKind == some(fkTextArea)
    t.typeText("after 18:00")
    t.press("tab")
    check t.focusedKind == some(fkButton)
    t.press("tab")
    check t.focusedKind == some(fkComment)
    t.typeText("ok")
    # Every move kept the focused row on screen.
    check t.bodyFocusRows.len == 1
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    t.press("z", {modCtrl})                               # Undo restores every field
    check not core.isHeld("q-001")
    check t.fieldValue("Region") == "eu-2"
    check t.fieldValue("strategy") == "Canary"
    check t.fieldValue("Environments") == "Dev,Prod"
    check t.fieldValue("Batch size") == "Medium"
    check t.fieldValue("Notes") == "after 18:00"
    check t.fieldValue("Comment — sent with the answer, or alone with Send Message (^O)") == "ok"
    t.press("s", {modCtrl})
    clock.advance(3.5)
    core.tick()
    let ans = parseFile(dir / "answers" / "q-001.json")
    let resp = ans["response"]
    check resp["region"].getStr == "eu-2"
    check resp["strategy"].getStr == "canary"
    check resp["notify"].getBool == true
    check resp["envs"] == %*["dev", "prod"]
    check resp["size"].getStr == "m"
    check resp["notes"].getStr == "after 18:00"
    check ans["comment"].getStr == "ok"

  test "Shift+Tab as the PosixDriver spells it, and Tab order":
    let (_, _, t, _) = setup("keys-backtab", rows = 44)
    var order: seq[FieldKind] = @[]
    for _ in 0 ..< 9:
      order.add t.focusedKind.get
      t.press("tab")
    check order == @[fkInput, fkRadios, fkCheckbox, fkMultiCheck, fkSelect, fkTextArea,
                     fkButton, fkComment, fkSendMessage]
    check t.focusedKind == some(fkInput)                  # wrapped
    # The driver's "shift+tab" (kcBackTab), then Tab with Shift.
    t.handleEvent(newKeyTerminalEvent("keydown", newKeyEvent("shift+tab", 0, {}, kkNamed)))
    t.paint()
    check t.focusedKind == some(fkSendMessage)
    t.press("tab", {modShift})
    check t.focusedKind == some(fkComment)

  test "the real driver's control chords: ctrl+s, ctrl+o, ctrl+z, ctrl+f":
    let (_, core, t, _) = setup("keys-chords", rows = 30)
    proc chord(c: char) =
      t.handleEvent(newKeyTerminalEvent("keydown", newKeyEvent("ctrl+" & c, uint32(c.ord), {modCtrl})))
      t.paint()
    for _ in 0 ..< 7: t.press("tab")
    check t.focusedKind == some(fkComment)
    t.typeText("question for you")
    chord('o')
    check t.anyRow("Messages (1)")
    check not core.isHeld("q-001")
    chord('s')
    check core.isHeld("q-001")
    chord('z')
    check not core.isHeld("q-001")
    chord('f')
    check t.anyRow("This question references no files.")

  test "the focus marker: exactly one ▶ in the body, on the focused control":
    let (_, _, t, _) = setup("keys-marker", rows = 44)
    for _ in 0 ..< 9:
      let rows = t.bodyFocusRows
      check rows.len == 1
      let sr = t.screenRows.filterIt(it.row == rows[0])[0]
      check sr.fieldKind == t.focusedKind.get
      t.press("tab")
    # The caret is drawn in reverse video in the focused input.
    check t.focusedLabel == "Region"
    let r = t.rowOf("│eu-1")
    check t.caretCol == t.colOf(r, "eu-1") + 4             # after "eu-1"
    check attrReverse in t.h.cellAt(r, t.caretCol).attrs
    check attrReverse notin t.h.cellAt(r, t.caretCol - 1).attrs

  test "PgDn / PgUp keep the focus on screen; the wheel leaves it":
    let (_, _, t, _) = setup("keys-scroll", rows = 16)
    check t.focusedLabel == "Region"
    t.press("pagedown")
    check t.scrollTop > 0
    check t.bodyFocusRows.len == 1                        # focus moved into view
    t.press("pageup")
    t.press("pageup")
    check t.scrollTop == 0
    check t.bodyFocusRows.len == 1
    check t.focusedLabel == "Region"
    # The wheel scrolls the focused field off screen without moving focus...
    for _ in 0 ..< 5: t.wheel(down = true)
    check t.scrollTop == 15
    check not t.anyRow("Region")
    check t.focusedLabel == "Region"
    check t.bodyFocusRows.len == 0
    # ...and the next key on it brings it back into view.
    t.typeText("x")
    t.paint()
    check t.bodyFocusRows.len == 1
    check t.fieldValue("Region") == "eu-1x"

  test "the key help follows the focused control":
    let (_, _, t, _) = setup("keys-help", rows = 44)
    let last = t.h.rows - 1
    check "type to edit" in t.screenText[last]
    t.press("tab")
    check "↑↓ choose" in t.screenText[last]
    check "Space select" in t.screenText[last]
    t.press("tab")
    check "Space toggle" in t.screenText[last]
    for _ in 0 ..< 4: t.press("tab")
    check "Enter send answer" in t.screenText[last]
    check "^S send" in t.screenText[last]
    check "^Q quit" in t.screenText[last]
