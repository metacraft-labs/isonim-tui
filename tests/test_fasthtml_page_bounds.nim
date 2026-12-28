## test_fasthtml_page_bounds — the numbers a page gives the renderers: column
## spans, positions, chart values, and the pictures it embeds.
##
## Every page goes through the public layout and drawing calls `fasthtml-ask`
## uses; nothing is stood in for.
##
## falsifying_mutation: drop the clamp in `cellColspan` — "a column span" fails.
## falsifying_mutation: let the first row of a file link be negative in
##   `rasterizeFragment` — "a file link" fails.
## negative_control: the first test of each suite, an ordinary page.

import std/[base64, json, strutils, unittest]
import isonim_tui/fasthtml/[dom, forms, graphics, layout]
import isonim_tui/fasthtml/rich_html/[layout_engine, png, rgba_raster]

let fonts = loadDefaultFontPack()
doAssert fonts.hasTrueType, "no TrueType font found: set FASTHTML_FONT_DIR"

proc config(): GraphicsConfig =
  GraphicsConfig(tier: gtKittyPlaceholder, cellW: DefaultCellW, cellH: DefaultCellH,
                 theme: rtkDark, fonts: fonts)

proc draw(page: string; cols = 60): seq[PageGraphic] =
  ## The pictures of `page`, as the terminal draws them.
  let doc = parseHtml(page)
  for b in layoutPageHybrid(doc, extractForm(doc), config().pixelWidth(cols)):
    if b.kind == bkGraphic:
      let g = rasterizeFragment(config(), b.html, "", cols, b.refs)
      if g != nil: result.add g

proc table(cells: string): RichDisplayList =
  layoutRichHtml("<table><tr>" & cells & "</tr><tr><td>a</td><td>b</td></tr></table>",
                 defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(nil))

suite "a column span":
  test "spans its columns":
    check table("<td colspan=\"2\">wide</td>").ops.len > 4
    check draw("<table><tr><td colspan=\"2\">wide</td></tr></table>").len == 1

  test "over a thousand counts as a thousand":
    # HTML's own limit, so the table looks the same.
    let most = table("<td colspan=\"1000\">wide</td><td>x</td>")
    for span in ["1001", "20000", "300000"]:
      checkpoint span
      let dl = table("<td colspan=\"" & span & "\">wide</td><td>x</td>")
      check dl.ops.len == most.ops.len
      for i in 0 ..< min(dl.ops.len, most.ops.len):
        check dl.ops[i].x == most.ops[i].x and dl.ops[i].w == most.ops[i].w

  test "leaves the cells after it a column of their own":
    for cells in ["<td colspan=\"1000\">first</td><td>second</td>",
                  "<td colspan=\"1000\">first</td><td colspan=\"1000\">middle</td><td>second</td>"]:
      var second = 0
      for op in table(cells).ops:
        if op.kind == ropText and "second" in op.text: inc second
      check second == 1

  test "past the range of an integer is a column span too":
    for span in ["9223372036854775807", "99999999999999999999", "-5", "0", "x"]:
      checkpoint span
      check table("<td colspan=\"" & span & "\">wide</td><td>x</td>").ops.len > 4

  test "a row of more cells than that keeps its cells":
    var texts = 0
    for op in table(repeat("<td>c</td>", 1200)).ops:
      if op.kind == ropText: inc texts
    check texts == 1202

suite "a file link":
  proc page(style: string): string =
    "<div style=\"" & style & "\"><a class=\"ah-file-ref\" href=\"files/a.txt\">a.txt</a></div><p>after</p>"

  test "is located in the rows it is drawn in":
    let g = draw(page(""))
    check g.len == 1
    check g[0].refs.len in 1 .. 3
    check g[0].refs[0].href == "files/a.txt"

  test "in a box past the picture has the picture's rows only":
    for px in ["2000", "1000000", "30000000"]:
      checkpoint px
      let drawn = draw(page("margin-top:-" & px & "px;line-height:" & px & "px"))
      check drawn.len == 1
      for g in drawn:
        check g.refs.len <= g.rows
        for r in g.refs:
          check r.row in 0 ..< g.rows
          check r.col0 in 0 .. g.cols and r.col1 in 0 .. g.cols
