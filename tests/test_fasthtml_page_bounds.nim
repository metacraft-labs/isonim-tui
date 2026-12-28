## test_fasthtml_page_bounds — the numbers a page gives the renderers: column
## spans, positions, chart values, and the pictures it embeds.
##
## Every page goes through the public layout and drawing calls `fasthtml-ask`
## uses; nothing is stood in for.
##
## falsifying_mutation: drop the clamp in `cellColspan` — "a column span" fails.
## falsifying_mutation: let the first row of a file link be negative in
##   `rasterizeFragment` — "a file link" fails.
## falsifying_mutation: keep every number in `chartValue` — "a chart" fails.
## falsifying_mutation: charge a picture only when it decodes — "a picture that
##   does not decode" fails.
## negative_control: the first test of each suite, an ordinary page.

import std/[base64, json, sequtils, strutils, times, unittest]
import isonim_tui/fasthtml/[dom, forms, graphics, layout, svg]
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

suite "a table as text":
  proc lines(page: string; width = 80): seq[string] =
    let doc = parseHtml(page)
    for b in layoutPage(doc, extractForm(doc), width):
      for l in b.lines:
        var s = ""
        for seg in l: s.add seg.text
        result.add s

  test "has its rows, and room for the cells a row does not have":
    check lines("<table><tr><th>a</th><th>b</th></tr><tr><td>one</td></tr><tr><td>x</td><td>y</td></tr></table>")
      .filterIt(it.len > 0) == @[
        "┌─────┬───┐", "│ a   │ b │", "├─────┼───┤", "│ one │   │", "│ x   │ y │", "└─────┴───┘"]

  test "takes the memory of what can be seen of it":
    let page = "<table><tr>" & repeat("<td>c</td>", 2000) & "</tr>" &
      repeat("<tr><td>c</td></tr>", 2000) & "</table>"
    var bytes = 0
    var segments = 0
    let doc = parseHtml(page)
    for b in layoutPage(doc, extractForm(doc), 80):
      for l in b.lines:
        segments += l.len
        for s in l: bytes += s.text.len
    check segments in 2000 .. 50_000
    check bytes < 4_000_000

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

suite "an SVG's width":
  proc hint(width: string): int =
    svgWidthHint(parseHtml("<svg width=\"" & width & "\"></svg>").root.children[0])

  test "is its attribute in pixels":
    check hint("120") == 120
    check hint("12.7px") == 12
    check hint("wide") == 0

  test "is bounded":
    for (width, want) in [("1e30", 1_000_000), ("inf", 1_000_000), ("nan", 0), ("-1e30", 0), ("-3", 0)]:
      checkpoint width
      check hint(width) == want

suite "a chart":
  proc chart(kind, values: string): string =
    "<figure data-ah-chart='{\"type\":\"" & kind & "\",\"x\":[\"a\",\"b\",\"c\"],\"series\":[{\"name\":\"s\",\"values\":[" &
      values & "]}]}'></figure>"

  proc text(page: string): string =
    let doc = parseHtml(page)
    for b in layoutPage(doc, extractForm(doc), 80):
      for l in b.lines:
        for s in l: result.add s.text
        result.add "\n"

  test "of ordinary values is drawn, as a picture and as text":
    for kind in ["bar", "line", "scatter"]:
      checkpoint kind
      check draw(chart(kind, "1, -2, 3.5")).len == 1
      check "3.5" in text(chart(kind, "1, -2, 3.5"))
      check "invalid" notin chartSvg(parseJson("{\"type\":\"" & kind & "\",\"series\":[{\"values\":[1e200,-1e200]}]}"))

  test "with many series takes the time of its values":
    var spec = "{\"type\":\"bar\",\"series\":[{\"values\":[" & repeat("1,", 59_999) & "1]}"
    for _ in 1 .. 60_000: spec.add ",{}"
    let page = "<figure data-ah-chart='" & spec & "]}'></figure>"
    let start = cpuTime()
    check text(page).count("█") > 59_999
    check cpuTime() - start < 5.0
    # One long series, too.
    let long = "<figure data-ah-chart='{\"type\":\"bar\",\"series\":[{\"values\":[" & repeat("1,", 199_999) & "1]}]}'></figure>"
    let again = cpuTime()
    check text(long).count("█") > 199_999
    check cpuTime() - again < 10.0

  test "of equal values, however small or large, stays inside its picture":
    for kind in ["bar", "line", "scatter"]:
      for values in ["-70000000", "-5, -3", "-1e10, -1e10", "-1e300", "1e300", "0", "7, 7"]:
        checkpoint kind & " " & values
        let page = chart(kind, values)
        check draw(page).len == 1
        discard text(page)
        let svg = parseHtml(chartSvg(parseJson("{\"type\":\"" & kind & "\",\"series\":[{\"values\":[" & values & "]}]}")))
        for n in svg.root.children[0].children:
          for name in ["y", "cy"]:
            if n.tag in ["rect", "circle"] and n.attr(name).len > 0:
              check parseInt(n.attr(name)) in 0 .. 180

  test "leaves out a value no chart can place":
    for kind in ["bar", "line", "scatter"]:
      for values in ["1e308, -1e308, 2", "1e999, 1, 2", "-1e999, 1, 2", "1e308, -1e308", "1e999"]:
        checkpoint kind & " " & values
        discard draw(chart(kind, values))
        discard text(chart(kind, values))
        let svg = chartSvg(parseJson("{\"type\":\"" & kind & "\",\"series\":[{\"values\":[" & values & "]}]}"))
        check "nan" notin svg.toLowerAscii and "inf" notin svg.toLowerAscii
        check $low(int) notin svg

suite "a picture that does not decode":
  # Sixteen rows of a one-bit picture; the last row names no PNG filter.
  let good = encodePng(16, 16, newSeq[uint8](16 * 16 * 4))
  let bad = good[0 ..< good.len - 20] & "x" & good[good.len - 19 .. ^1]
  proc img(file: string): string =
    "<img alt=\"none\" src=\"data:image/png;base64," & base64.encode(file) & "\">"
  proc pictures(html: string; budget: ImageBudget): int =
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.images = budget
    for op in layoutRichHtml(html, opts, makeTtfMeasurer(nil)).ops:
      if op.kind == ropImage: inc result

  test "leaves the ones after it their place while there is room":
    check pictures(img(bad) & img(good), ImageBudget(left: 2 * 1024)) == 1

  test "counts by the size its header asks for":
    let budget = ImageBudget(left: 2 * 1024)
    check pictures(img(bad) & img(bad) & img(good), budget) == 0
    check budget.left == 0

  test "and a file whose header is not first, or not alone, is no picture":
    proc chunk(kind, data: string): string =
      var c = 0xFFFFFFFF'u32
      for ch in kind & data:
        c = c xor uint32(ord(ch))
        for _ in 0 ..< 8: c = if (c and 1) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
      c = c xor 0xFFFFFFFF'u32
      for v in [uint32(data.len)]:
        for s in [24, 16, 8, 0]: result.add char((v shr s) and 255)
      result.add kind & data
      for s in [24, 16, 8, 0]: result.add char((c shr s) and 255)
    let small = encodePng(1, 1, newSeq[uint8](4))
    let header = small[8 ..< 33]
    check decodePng(good).width == 16
    for (name, file) in {"text first": good[0 ..< 8] & chunk("tEXt", "a\0b") & good[8 .. ^1],
                         "two headers": good[0 ..< 8] & header & good[8 .. ^1],
                         "a second one later": good[0 ..< 33] & header & good[33 .. ^1]}:
      checkpoint name
      expect PngDecodeError: discard decodePng(file)
      let budget = ImageBudget(left: 1 shl 20)
      check pictures(img(file), budget) == 0

  test "and so do all pictures of a page, in every part of it":
    let budget = ImageBudget(left: 3 * 1024)
    let g1 = rasterizeFragment(config(), img(good) & img(good), "", 60, images = budget)
    check g1.imageBytes == 2 * 1024
    check budget.left == 1024
    let g2 = rasterizeFragment(config(), img(good) & img(good), "", 60, images = budget)
    check g2.imageBytes == 1024
    check budget.left == 0
    # What did not fit is known, so that the part is drawn again with room.
    check g1.leftOut == 0
    check g2.leftOut == 1024
