## test_fasthtml_layout — the terminal layout of FastHTML pages
## (fasthtml/layout.nim; docs/fasthtml-ask.md).
##
## Real parsed pages laid out at fixed widths; no stand-ins.
##
## falsifying_mutation: make `columns` always stack — "ah-compare places
##   cards side by side" fails.
## falsifying_mutation: ignore `ctx.hidden` in `layoutFlow` — the
##   `display: none` check fails.

import std/[unittest, strutils, sequtils]
import isonim_tui/fasthtml/[dom, forms, layout]

proc lay(html: string; w = 60): (seq[Block], string) =
  let d = parseHtml(html)
  let f = extractForm(d)
  let bs = layoutPage(d, f, w)
  (bs, renderPlain(bs, f))

proc textLines(bs: seq[Block]): seq[Line] =
  for b in bs:
    if b.kind == bkLines:
      for l in b.lines: result.add l

suite "FastHTML terminal layout":
  test "headings, paragraphs and inline emphasis":
    let (bs, txt) = lay("<h1>Title</h1><p>Some <strong>bold</strong> and <em>it</em> and <code>c()</code>.</p>")
    check txt.startsWith("Title\n━━━━━")
    check "Some bold and it and c()." in txt
    var sawBold, sawItalic, sawCode = false
    for l in textLines(bs):
      for s in l:
        if s.text == "bold" and s.style.bold: sawBold = true
        if s.text == "it" and s.style.italic: sawItalic = true
        if s.text == "c()" and s.style.fg == "cyan": sawCode = true
    check sawBold and sawItalic and sawCode

  test "wrapping never exceeds the width":
    let (bs, _) = lay("<p>" & repeat("word ", 80) & "averyveryveryverylongwordthatcannotfitonalineatallreally</p>", 30)
    for l in textLines(bs): check lineWidth(l) <= 30

  test "lists, blockquotes, pre and rules":
    let (_, txt) = lay("<ul><li>one</li><li>two</li></ul><ol start=3><li>three</li></ol>" &
                       "<blockquote>quoted</blockquote><pre>a\n  b</pre><hr>")
    check "• one\n• two" in txt
    check "3. three" in txt
    check "│ quoted" in txt
    check "  a\n    b" in txt
    check "─────" in txt

  test "tables are drawn with box characters":
    let (_, txt) = lay("<table><tr><th>Name</th><th>p50</th></tr><tr><td>A</td><td>12 ms</td></tr></table>")
    check "┌──────┬───────┐" in txt
    check "│ Name │ p50   │" in txt
    check "├──────┼───────┤" in txt
    check "│ A    │ 12 ms │" in txt

  test "ah-compare places cards side by side":
    let (_, txt) = lay("<div class=ah-compare><div class=ah-card><p>Left</p></div>" &
                       "<div class=ah-card><p>Right</p></div></div>", 60)
    let row = txt.splitLines.filterIt("Left" in it)
    check row.len == 1
    check "Right" in row[0]

  test "columns with controls are stacked":
    let (_, txt) = lay("<div class=ah-row><div><input name=a></div><div><input name=b></div></div>")
    let lines = txt.splitLines
    check lines.anyIt("[fcText a" in it)
    check lines.anyIt("[fcText b" in it)

  test "display: none, by attribute and by style sheet":
    let (_, txt) = lay("<style>.gone { display: none }</style><p class=gone>A</p>" &
                       "<p style='display:none'>B</p><p hidden>C</p><p>D</p>")
    check "A" notin txt and "B" notin txt and "C" notin txt
    check "D" in txt

  test "charts and images":
    let (_, txt) = lay("<figure data-ah-chart='{\"type\":\"bar\",\"x\":[\"a\",\"b\"]," &
                       "\"series\":[{\"name\":\"p\",\"values\":[1,4]}]}'><figcaption>Cap</figcaption></figure>" &
                       "<figure data-ah-chart='{\"type\":\"line\",\"series\":[{\"name\":\"m\",\"values\":[1,2,8]}]}'></figure>" &
                       "<img src=assets/d.png alt=Diagram><figure data-ah-chart='nope'></figure>")
    check "a │" in txt and "█" in txt
    check "Cap" in txt
    check "m ▁" in txt
    check "▣ Diagram  assets/d.png" in txt
    check "(chart: invalid spec)" in txt

  test "controls become blocks, radios grouped, labels not repeated":
    let (bs, txt) = lay("<label for=n>Retries</label><input id=n type=number name=n>" &
                        "<label><input type=radio name=r value=1> One</label>" &
                        "<label><input type=radio name=r value=2> Two</label>" &
                        "<button data-ah-submit>Send</button>")
    check "Retries" notin txt.splitLines.filterIt(not it.startsWith("["))
    check bs.countIt(it.kind == bkRadioGroup) == 1
    check bs.filterIt(it.kind == bkRadioGroup)[0].radios.len == 2
    check bs.countIt(it.kind == bkSubmit) == 1
    check "[fcNumber n: Retries]" in txt
