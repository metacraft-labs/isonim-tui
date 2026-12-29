## test_fasthtml_ask_tui_ux — FHA-M14 (FHA-AREQ18): the terminal surface of
## a `fleet-ask quick` page reads cleanly and answers the mouse and the
## keyboard exactly (docs/fasthtml-ask.md, "The terminal surface").
##
## The page is the one `fleet-ask quick` writes: a story with an inline
## file link, an `ah-card` fieldset with a `data-ah-choice` radio group and
## its "Other" field, the page's own `comment` textarea and a Send button.
## The real isonim-tui stack on the headless harness, the real state
## directory, the real rich HTML renderer for media mode; only the clock is
## the `FakeClock`. Clicks are aimed where the test FINDS the text on the
## screen, at scrolled offsets, so a click resolved against anything but
## what is drawn there fails the exact-value checks.
##
## falsifying_mutation: in `build`, ignore the page's comment control
##   (`commentCtl = -1` always) — "one Comment box" fails (two Comment
##   labels, two text boxes).
## falsifying_mutation: in `layout.boxed`, draw text lines only (do not add
##   the side frame to control blocks) — "every row of the card has both
##   borders" fails on the option rows.
## falsifying_mutation: in `layout.wrapRuns`, end a word at each run
##   boundary (flush `word` at the end of every run) — "`(` stays with the
##   file chip" fails at some width (an orphan `(` at a line end).
## falsifying_mutation: in `AskTui.paint`, draw `statusLine` on the last row
##   instead of a row of its own (`bodyHeight = rows - top - 1`) — "the key
##   help is never covered" fails.
## falsifying_mutation: in `fieldRows`, leave `textCol` / `xoff` without the
##   card's left border (`xoff = 0`) — the clicks on the scrolled "Other"
##   field put the caret two cells off, and a click on the card's border
##   selects an option.
## falsifying_mutation: drop the `optionDigit` branch of `handleEvent` — "1-9
##   pick an option" fails (the digits set the session priority instead).
## falsifying_mutation: in `vrButton` clicks, drop the face check — "a click
##   beside the Send Answer button sends nothing" fails.
## falsifying_mutation: in `layoutPage`, ignore `media` — "media mode" fails
##   (no half-block cells, the swatch colour nowhere on screen).
## vacuity_guard: every click first asserts the target text is on the aimed
##   row (and the scroll offset is the one under test) and that the value
##   was something else before; media mode first finds the swatch colour in
##   a cell before checking no picture escape was written.
## negative_control: a page without a comment control keeps the shell's
##   comment field; whole-page half blocks (`textProse` off) draw the
##   heading as a picture, not as text; a click on the card border, beside a
##   button or beside a file chip changes nothing.

import std/[unittest, json, os, strutils, sequtils, options, tables]
from std/unicode import `$`
import isonim_tui
import isonim_tui/cells
import isonim_tui/events
import isonim_tui/text/width
import isonim_tui/fasthtml/[graphics, layout, dom, forms]
import isonim_tui/fasthtml/rich_html/png
import isonim_tui/fasthtml/ask/[store, core, tui, priority]
import ./fasthtml_ask_fixtures

const QuickPage = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Add-on mode</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><section class="ah-stack">
<h1>ReproOS add-on mode: which layout?</h1>
<p>The v4 spec diff (<a class="ah-file-ref" href="files/f-01-spec#L2-L3">spec/ReproOS-Add-On-Mode.md</a>) moves the add-on store under <code>/var/lib/reproos</code>. Two layouts are viable; both keep the boot path unchanged and both were measured on the fleet's three host kinds last week.</p>
<form>
<fieldset class="ah-card"><legend>Question</legend>
<p>Which layout should the add-on store use?</p>
<div class="ah-stack" data-ah-choice>
<label><input type="radio" name="answer" value="Flat"> <strong>Flat</strong> - one directory per add-on</label>
<label><input type="radio" name="answer" value="Nested"> <strong>Nested</strong> - grouped by publisher</label>
<label><input type="radio" name="answer" value="Hybrid"> <strong>Hybrid</strong> - flat with publisher symlinks</label>
<label for="answer-other">Other</label>
<input type="text" name="answer_other" id="answer-other" placeholder="Another answer, in your words">
</div>
</fieldset>
<label for="comment">Comment</label>
<textarea name="comment" id="comment"></textarea>
<div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</section></body></html>
"""

const CommentLabel = "Comment — sent with the answer (^S), or alone as a message (^O)"

proc setup(name: string; rows = 40; cols = 100; html = QuickPage;
           gfx = GraphicsConfig(tier: gtAsciiFallback, cellW: DefaultCellW, cellH: DefaultCellH)):
    (string, AskCore, AskTui) =
  let dir = freshDir(name)
  let qdir = addQuestion(dir, "q-001", "ReproOS add-on mode", html = html,
                         createdAt = "2026-12-16T10:00:00Z",
                         extra = %*{"referenced_files": [
                           {"id": "f-01-spec", "label": "spec/ReproOS-Add-On-Mode.md",
                            "origin": "host-x:~/spec.md", "rev": "abc1234", "kind": "file",
                            "src": "files/f-01-spec", "size": 40, "truncated": false}]})
  createDir(qdir / "files")
  writeFile(qdir / "files" / "f-01-spec", "# Add-on mode\nthe store moves\nunder /var/lib\nend\n")
  let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(cols, rows), core, "http://example.test/t/abc/", dir, gfx)
  t.paint()
  (dir, core, t)

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)
proc countRows(t: AskTui; needle: string): int = t.screenText.countIt(needle in it)
proc rowOf(t: AskTui; needle: string): int =
  for i, r in t.screenText:
    if needle in r: return i
  -1
proc colOf(t: AskTui; row: int; needle: string): int =
  let s = t.screenText[row]
  let b = s.find(needle)
  if b < 0: -1 else: displayWidth(s[0 ..< b])
proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()
proc click(t: AskTui; row, col: int) =
  t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
  t.paint()
proc clickText(t: AskTui; needle: string; offset = 0) =
  let r = t.rowOf(needle)
  doAssert r >= 0, "not on screen: " & needle & "\n" & t.screenText.join("\n")
  t.click(r, t.colOf(r, needle) + offset)
proc wheel(t: AskTui; down: bool) =
  var ev = newMouseTerminalEvent("scroll", newMouseEvent(
    (if down: mbWheelDown else: mbWheelUp), 10, 5))
  ev.kind = ekScroll
  t.handleEvent(ev)
  t.paint()
proc typ(t: AskTui; text: string) =
  t.typeText(text)
  t.paint()
proc answer(t: AskTui): string =
  ## The chosen option's name (its label is "Name - description").
  t.fieldValue("answer").split(" - ")[0]
proc cell(t: AskTui; row, col: int): Cell = t.h.screenBuffer.rows[row].cells[col]
proc dump(t: AskTui): string = t.screenText.join("\n")

proc commentsFile(dir: string): string =
  let p = dir / "queue" / "q-001" / "comments.jsonl"
  if fileExists(p): readFile(p) else: ""

suite "what is sent is on the screen":
  proc sent(t: AskTui; core: AskCore): JsonNode =
    ## What Ctrl+S sends; nil when it sends nothing.
    t.press("s", {modCtrl})
    if not core.isHeld("q-001"):
      checkpoint "not sent: " & t.message
      return nil
    core.held["q-001"].values

  test "a button that the page hides is not pressed":
    for hide in ["<div style=\"display:none\">BUTTON</div>",
                 "<style>.h{display:none}</style><p class=\"h\">BUTTON</p>"]:
      for visible in ["", "<button data-ah-submit name=\"decision\" value=\"keep\">Keep</button>"]:
        for tier in [graphics.gtAsciiFallback, graphics.gtKittyPlaceholder]:
          checkpoint hide & visible & $tier
          let gfx = GraphicsConfig(tier: tier, cellW: DefaultCellW, cellH: DefaultCellH, theme: rtkDark,
                                   fonts: loadDefaultFontPack())
          let page = "<form><label for=\"x\">Why</label><input id=\"x\" name=\"x\" type=\"text\">" &
            hide.replace("BUTTON", "<button data-ah-submit name=\"decision\" value=\"other\">Other</button>") &
            visible & "</form>"
          let (_, core, t) = setup("ux-hidden-button", html = page, gfx = gfx)
          let v = t.sent(core)
          check not v.isNil
          if v != nil:
            check v.getOrDefault("decision").getStr == (if visible.len > 0: "keep" else: "")

  test "the buttons on the screen are, as before":
    const one = "<button data-ah-submit name=\"decision\" value=\"one\">One</button>"
    let (_, core, t) = setup("ux-shown-button", html = "<form>" & one & "</form>")
    let v = t.sent(core)
    check not v.isNil
    if v != nil: check v["decision"].getStr == "one"
    # Of several with a name the person chooses.
    let (_, core2, t2) = setup("ux-shown-buttons", html = "<form><label>a <input name=\"a\" type=\"text\"></label>" & one &
      one.replace("one", "two").replace("One", "Two") & "</form>")
    check t2.sent(core2).isNil
    check "Choose one of the buttons" in t2.message

suite "FHA-AREQ18: one comment field":
  test "a page with its own comment control shows one Comment box and one Send Message":
    let (_, _, t) = setup("ux-one-comment", rows = 60)
    check t.countRows("Comment") == 1
    check t.anyRow(CommentLabel)
    check not t.anyRow("a note or a message for the asker")     # the shell's box is gone
    check t.countRows("[ Send Answer (^S) ]") == 1
    check t.countRows("[ Send Message (^O) ]") == 1
    # Send Message right under the page's Send Answer.
    check t.rowOf("[ Send Message (^O) ]") == t.rowOf("[ Send Answer (^S) ]") + 1
    # One text box for the comment: four rows between its frame rows.
    let lbl = t.rowOf(CommentLabel)
    check "╭" in t.screenText[lbl + 1] and "╰" in t.screenText[lbl + 6]

  test "^O sends the page's comment as a message, and the field empties":
    let (dir, _, t) = setup("ux-msg", rows = 60)
    check t.fieldValue(CommentLabel) == ""
    t.clickText("Comment —")                       # the label focuses the field
    check t.focusedLabel == CommentLabel
    t.typ("which one is faster?")
    check t.fieldValue(CommentLabel) == "which one is faster?"
    check commentsFile(dir) == ""
    t.press("o", {modCtrl})
    check "which one is faster?" in commentsFile(dir)
    check t.fieldValue(CommentLabel) == ""
    # The Send Message button does the same, pressed on its face.
    t.clickText("Comment —")
    t.typ("and the cost?")
    t.clickText("[ Send Message (^O) ]", offset = 4)
    check "and the cost?" in commentsFile(dir)
    check t.fieldValue(CommentLabel) == ""

  test "^S answers with the comment in the page's values, not twice":
    let (_, core, t) = setup("ux-answer", rows = 60)
    t.press("2")                                   # Nested
    t.clickText("Comment —")
    t.typ("go nested")
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    let h = core.held["q-001"]
    check h.values["answer"].getStr == "Nested"
    check h.values["comment"].getStr == "go nested"
    check h.comment == ""                          # not repeated outside the values

  test "negative control: a page without a comment control keeps the shell's comment field":
    let (_, _, t) = setup("ux-shell-comment", rows = 50, html = SampleForm)
    check t.countRows("Comment —") == 1
    check t.anyRow("Comment — sent with the answer, or alone with Send Message (^O)")
    check t.countRows("[ Send Message (^O) ]") == 1

suite "FHA-AREQ18: clean text":
  test "every row of the card has both borders, aligned with its corners":
    let (_, _, t) = setup("ux-card", rows = 50)
    let top = t.rowOf("╭─ Question ")
    check top >= 0
    let right = t.colOf(top, "╮")
    check right > 10
    var bottom = -1
    for r in top + 1 ..< t.h.rows:
      if t.screenText[r].startsWith("╰"):
        bottom = r
        break
    check bottom > top + 5
    for r in top + 1 ..< bottom:
      let c0 = t.cell(r, 0)
      let c1 = t.cell(r, right)
      check $c0.rune == "│"
      check $c1.rune == "│"
    check t.colOf(bottom, "╯") == right
    # The options and the Other field are inside it.
    for needle in ["( ) Flat", "( ) Nested", "( ) Hybrid", "Other", "Another answer"]:
      let r = t.rowOf(needle)
      check r > top and r < bottom
    check not t.anyRow("┃")                        # no stray focus bar

  test "( stays with the file chip at every width; no raw files/ path":
    let doc = parseHtml(QuickPage)
    let form = extractForm(doc)
    for w in 30 .. 110:
      let text = renderPlain(layoutPage(doc, form, w), form)
      check "⟨files/" notin text
      check "([ReproOS-Add-On-Mode.md])" in text.replace("\n", "")
      for line in text.splitLines:
        check not line.strip.endsWith("(")
        check not line.strip.startsWith(")")
    let (_, _, t) = setup("ux-chip")
    check t.anyRow("([ReproOS-Add-On-Mode.md])")
    let r = t.rowOf("[ReproOS-Add-On-Mode.md]")
    let c = t.colOf(r, "[ReproOS-Add-On-Mode.md]")
    check attrUnderline in t.cell(r, c + 2).attrs

  test "a click on the file chip opens the file; beside it, nothing":
    let (_, _, t) = setup("ux-chip-click")
    let r = t.rowOf("[ReproOS-Add-On-Mode.md]")
    t.click(r, 2)                                  # "The v4 spec…"
    check not t.filesOpen
    t.clickText("[ReproOS-Add-On-Mode.md]", offset = 5)
    check t.filesOpen
    check t.anyRow("the store moves")

  test "the placeholder is dimmed, and gone at the first key":
    let (_, _, t) = setup("ux-placeholder")
    let r = t.rowOf("Another answer, in your words")
    let c = t.colOf(r, "Another answer")
    check attrDim in t.cell(r, c).attrs
    check attrItalic in t.cell(r, c).attrs
    t.clickText("Another answer")
    check t.focusedLabel == "Other"
    # Focused and empty: the caret on a blank cell, the placeholder after it.
    check t.caretCol == c
    check attrDim in t.cell(r, c + 1).attrs
    t.typ("x")
    check not t.anyRow("Another answer, in your words")
    check t.fieldValue("Other") == "x"
    check attrDim notin t.cell(r, c).attrs

  test "the key help is never covered by a message":
    let (_, _, t) = setup("ux-status", rows = 30)
    let last = t.h.rows - 1
    check "Tab next" in t.screenText[last] and "^S send" in t.screenText[last]
    t.press("o", {modCtrl})                        # empty comment: refused, said so
    check "Type a message in the comment field first." in t.screenText[last - 1]
    check "Tab next" in t.screenText[last] and "^S send" in t.screenText[last]
    t.core.notice = "Sent the answer to q-000"
    t.paint()
    check "Sent the answer" in t.screenText[last - 1] or "Type a message" in t.screenText[last - 1]
    check "^S send" in t.screenText[last]
    # The body ends above the status row.
    for sr in t.screenRows: check sr.row < last - 1

suite "FHA-AREQ18: the mouse at any scroll offset":
  template pickEach(t: AskTui) =
    let all = ["Flat", "Nested", "Hybrid"]
    let start = all.find(t.answer)
    for k in 1 .. 4:
      let label = all[(start + k + 3) mod 3]
      let before = t.answer
      check before != label                          # vacuity: it changes
      let r = t.rowOf(") " & label)
      check r >= t.bodyTop
      t.clickText(") " & label, offset = 3)
      check t.answer == label
      check ("(•) " & label) in t.screenText[t.rowOf(") " & label)]

  test "options inside the card, unscrolled and scrolled by wheel and offset":
    let (_, _, t) = setup("ux-mouse", rows = 18)
    check t.scrollTop == 0
    t.wheel(down = true)
    check t.scrollTop == 3
    t.pickEach()
    t.setScrollTop(6)
    t.paint()
    check t.scrollTop == 6
    check not t.anyRow("ReproOS add-on mode: which layout?")
    t.pickEach()

  test "a click on the card's border selects nothing":
    let (_, _, t) = setup("ux-border", rows = 18)
    t.setScrollTop(5)
    t.paint()
    let r = t.rowOf("( ) Nested")
    check r >= 0
    check $t.cell(r, 0).rune == "│"
    t.click(r, 0)
    check t.answer == ""
    t.click(r, 6)
    check t.answer == "Nested"

  test "the Other field takes the caret where it is clicked, scrolled":
    let (_, _, t) = setup("ux-other", rows = 18)
    t.press("tab")                                 # to Other, scrolled into view
    check t.focusedLabel == "Other"
    t.typ("abcdef")
    t.setScrollTop(7)
    t.paint()
    let r = t.rowOf("abcdef")
    check r >= 0
    let c = t.colOf(r, "abcdef")
    t.click(r, c + 2)                              # on the "c"
    check t.caretCol == c + 2
    t.typ("X")
    check t.fieldValue("Other") == "abXcdef"

  test "Send Answer and Send Message act on their faces only, scrolled":
    let (dir, core, t) = setup("ux-buttons", rows = 16)
    t.press("1")
    t.press("tab"); t.press("tab")
    check t.focusedLabel == CommentLabel
    t.typ("note")
    t.setScrollTop(100)
    t.paint()
    check t.scrollTop > 0
    let r = t.rowOf("[ Send Answer (^S) ]")
    check r >= 0
    let c = t.colOf(r, "[ Send Answer (^S) ]")
    t.click(r, c + displayWidth("[ Send Answer (^S) ]") + 3)      # beside the face
    check not core.isHeld("q-001")
    check t.focusedKind == some(fkButton)
    t.click(r, c + 3)
    check core.isHeld("q-001")
    check commentsFile(dir) == ""

suite "FHA-AREQ18: the keyboard":
  test "1-9 pick an option of the focused choice group; M-1..4 set the priority":
    let (_, core, t) = setup("ux-digits")
    check t.focusedKind == some(fkRadios)
    let q = core.currentQuestion
    let p0 = core.priorityOf(q).effective
    t.press("2")
    check t.answer == "Nested"
    t.press("3")
    check t.answer == "Hybrid"
    check t.focusedOption == 2
    t.press("9")
    check t.answer == "Hybrid"
    check "No option 9" in t.screenText[t.h.rows - 2]
    check core.priorityOf(core.currentQuestion).effective == p0     # digits did not touch it
    t.press("1", {modAlt})
    check core.priorityOf(core.currentQuestion).effective == prUrgent
    check t.answer == "Hybrid"

  test "Space and Enter select, ↑↓ move between options":
    let (_, _, t) = setup("ux-space")
    t.press("down")
    t.press("space")
    check t.answer == "Nested"
    t.press("down")
    t.press("enter")
    check t.answer == "Hybrid"
    t.press("up")
    check t.focusedOption == 1
    check t.answer == "Hybrid"

  test "Tab visits Other, Comment, Send Answer, Send Message, Files, the link, and wraps":
    let (_, _, t) = setup("ux-tab")
    var seen: seq[(FieldKind, string)] = @[]
    for _ in 0 ..< 7:
      t.press("tab")
      seen.add (t.focusedKind.get, t.focusedLabel)
    check seen == @[(fkInput, "Other"), (fkTextArea, CommentLabel), (fkButton, "Send Answer"),
                    (fkSendMessage, "Send Message"), (fkFiles, "Files"),
                    (fkLink, "[ReproOS-Add-On-Mode.md]"), (fkRadios, "answer")]
    for k in countdown(5, 0):
      t.press("shift+tab")
      check (t.focusedKind.get, t.focusedLabel) == seen[k]

  test "Enter on the focused link or on Files opens them":
    let (_, _, t) = setup("ux-enter-open")
    for _ in 0 ..< 5: t.press("tab")
    check t.focusedKind == some(fkFiles)
    let hdr = t.colOf(0, "[Files (1)]")
    check t.cell(0, hdr + 1).bg != t.cell(0, 1).bg  # highlighted while focused
    t.press("enter")
    check t.filesOpen
    t.press("escape")
    check not t.filesOpen
    t.press("tab")
    check t.focusedKind == some(fkLink)
    t.press("enter")
    check t.filesOpen
    check t.anyRow("the store moves")

  test "Esc leaves a text field for the choice before it":
    let (_, _, t) = setup("ux-esc")
    t.press("tab")
    check t.focusedLabel == "Other"
    t.typ("abc")
    t.press("escape")
    check t.focusedKind == some(fkRadios)
    t.press("1")
    check t.answer == "Flat"
    check t.fieldValue("Other") == "abc"           # the digit was not typed there
    t.press("tab"); t.press("tab")
    check t.focusedLabel == CommentLabel
    t.press("escape")
    check t.focusedKind == some(fkRadios)

  test "exactly one focus marker, inside the card":
    let (_, _, t) = setup("ux-marker", rows = 50)
    var marks = 0
    for sr in t.screenRows:
      if "▶" in t.screenText[sr.row]: inc marks
    check marks == 1
    check t.screenText[t.rowOf("Flat")].startsWith("│ ▶ ( ) Flat")

suite "FHA-AREQ18: media mode over mosh":
  let fonts = loadDefaultFontPack()
  doAssert fonts.hasTrueType, "no TrueType font found: set FASTHTML_FONT_DIR"
  proc swatchPng(): string =
    var px = newSeq[uint8](40 * 20 * 4)
    for i in 0 ..< 40 * 20:
      px[i * 4] = 255; px[i * 4 + 1] = 0; px[i * 4 + 2] = 255; px[i * 4 + 3] = 255
    encodePng(40, 20, px)
  const MediaPage = """<!doctype html><html><head><title>m</title></head><body>
<h1>Error budget review</h1>
<p>The importer failed more often on Tuesday than any other day this week.</p>
<div class="ah-card"><p>Screenshot of the dashboard:</p><p><img src="shot.png" alt="dashboard"></p></div>
<figure data-ah-chart='{"type":"bar","x":["mon","tue","wed"],"series":[{"name":"errors","values":[3,7,5]}]}'><figcaption>Errors per day</figcaption></figure>
<form><label><input type="radio" name="pick" value="a"> Roll back</label>
<label><input type="radio" name="pick" value="b"> Keep</label>
<div class="ah-actions"><button data-ah-submit>Send</button></div></form></body></html>"""

  proc hasColour(t: AskTui; r, g, b: uint8): bool =
    for row in t.h.screenBuffer.rows:
      for c in row.cells:
        if (c.fg.r == r and c.fg.g == g and c.fg.b == b) or (c.bg.r == r and c.bg.g == g and c.bg.b == b):
          return true
    false

  test "prose stays text; the image and the chart are half-block cells; no picture escape":
    let gfx = GraphicsConfig(tier: gtHalfBlock, textProse: true, cellW: DefaultCellW,
                             cellH: DefaultCellH, theme: rtkDark, fonts: fonts)
    let dir = freshDir("ux-media")
    let qdir = addQuestion(dir, "q-001", "Error budget", html = MediaPage)
    writeFile(qdir / "shot.png", swatchPng())
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 70), core, "http://example.test/t/abc/", dir, gfx)
    t.h.clearBytesEmitted()
    t.paint()
    check not t.rasterFailed
    check t.anyRow("Error budget review")                    # crisp text, not a picture
    check t.anyRow("The importer failed more often on Tuesday")
    check t.anyRow("Errors per day")
    check t.countRows("▀") >= 3                             # the pictures' rows
    check t.hasColour(255, 0, 255)                          # the screenshot's pixels
    check t.hasColour(0x5e, 0xc4, 0xe8)                     # the chart's first series
    check t.pictures.len == 2
    check not hasGraphicsEscape(t.h.bytesEmitted)
    # The image sits inside the card's borders.
    let shot = t.screenRows.filterIt(it.kind == vrGraphic)
    check shot.len > 0
    check $t.cell(shot[0].row, 0).rune == "│"
    # The form still answers.
    t.press("2")
    check t.fieldValue("pick") == "Keep"

  test "negative control: whole-page half blocks draw the heading as a picture":
    let gfx = GraphicsConfig(tier: gtHalfBlock, textProse: false, cellW: DefaultCellW,
                             cellH: DefaultCellH, theme: rtkDark, fonts: fonts)
    let dir = freshDir("ux-media-neg")
    let qdir = addQuestion(dir, "q-001", "Error budget", html = MediaPage)
    writeFile(qdir / "shot.png", swatchPng())
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 70), core, "http://example.test/t/abc/", dir, gfx)
    t.paint()
    check not t.anyRow("Error budget review")
    check t.countRows("▀") > 3
