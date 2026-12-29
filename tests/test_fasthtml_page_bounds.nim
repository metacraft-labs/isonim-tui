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
## falsifying_mutation: take the `budget.draw` out of any one loop of
##   `rgba_raster` — "counts what each shape is drawn on" fails.
## falsifying_mutation: never empty the glyph cache in `getGlyph` — "keeps a
##   bounded number of drawn glyphs" fails.
## negative_control: the first test of each suite, an ordinary page.

import std/[base64, json, sequtils, strutils, tables, times, unittest]
import isonim_tui/fasthtml/[capabilities, dom, forms, graphics, layout, svg]
import isonim_tui/fasthtml/rich_html/[blessed_dom, layout_engine, png, rgba_raster, truetype_raster]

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

suite "a style sheet":
  proc sheet(selectors, declarations: int): string =
    repeat("a,", selectors - 1) & "a{" & repeat("color:#112233;", declarations) & "}"
  proc colourOf(css, body: string): RgbaColor =
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.cssRules = parseLightweightCss(css)
    for op in layoutRichHtml(body, opts, makeTtfMeasurer(nil)).ops:
      if op.kind == ropText: return op.color

  test "keeps the declarations of a list of selectors once":
    let before = getTotalMem()
    let rules = parseLightweightCss(sheet(3000, 1000))
    check rules.len >= 1
    check getTotalMem() - before < 64 * 1024 * 1024
    # And an element that all of them match has them once.
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.cssRules = rules
    let dl = layoutRichHtml("<a href=\"#\">x</a>", opts, makeTtfMeasurer(nil))
    check dl.ops.anyIt(it.kind == ropText and it.color == rgba(0x11, 0x22, 0x33))
    check getTotalMem() - before < 64 * 1024 * 1024

  test "gives them the weight of the strongest selector that matches":
    const body = "<p id=\"x\" class=\"c\">text</p>"
    let (red, blue) = (rgba(255, 0, 0), rgba(0, 0, 255))
    for list in ["p, #x", "#x, p", "p, .none, #x, .c"]:
      checkpoint list
      check colourOf(list & " {color: #ff0000} .c {color: #0000ff}", body) == red
    # A stronger one that does not match counts for nothing.
    for list in ["p, #other", "#other, p"]:
      checkpoint list
      check colourOf(list & " {color: #ff0000} .c {color: #0000ff}", body) == blue
    # Of equals the later one counts, and one that matches nothing changes nothing.
    check colourOf("p, .c {color: #ff0000} div, .c {color: #0000ff}", body) == blue
    check colourOf("p {color: #0000ff} div, #other {color: #ff0000}", body) == blue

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
          check r.rows in 1 .. g.rows - r.row
          check r.col0 in 0 .. g.cols and r.col1 in 0 .. g.cols

  test "takes one entry, however many rows it covers":
    const links = 50
    let link = "<a class=\"ah-file-ref\" href=\"files/a.txt\">a</a>"
    let g = draw("<p style=\"line-height:20000px\">" & repeat(link, links) & "</p>")
    check g.len == 1
    check g[0].rows > 900
    check g[0].refs.len == links
    check g[0].refs[0].rows > 900

suite "a font size":
  const inside = ["<ol><li>x</li></ol>", "<ul><li>x</li></ul>", "<p>x <b>b</b> <code>c</code></p>", "<table><tr><td>x</td></tr></table>",
                  "<div style=\"display:flex\"><p>x</p></div>", "<pre>x</pre>", "<h1>x</h1>", "<blockquote>x</blockquote>", "<p><small>x</small></p>"]
  proc size(html: string): int =
    for op in layoutRichHtml(html, defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(fonts)).ops:
      if op.kind == ropText and op.text.strip == "x": return op.fontSize

  test "of a page is the one it names":
    check size("<p style=\"font-size:40px\">x</p>") == 40
    check size("<p style=\"font-size:400px\">x</p>") == 400

  test "is at most ten thousand pixels, wherever it is":
    for value in ["10001px", "1e10px", "1e30px", "1e38em", "9e99px", "99999999999999999999%"]:
      check size("<p style=\"font-size:" & value & "\">x</p>") <= 10_000
      for html in inside:
        checkpoint value & " " & html
        for page in ["<div style=\"font-size:" & value & "\">" & html & "</div>", html[0 ..< html.find({'>', ' '})] & " style=\"font-size:" & value & "\"" & html[html.find({'>', ' '}) .. ^1]]:
          for op in layoutRichHtml(page, defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(fonts)).ops:
            check op.fontSize in 0 .. 10_000
          try: discard draw(page)
          except PageLimitError: discard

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
  proc budgetOf(pictures: int): PageBudget =
    result = newPageBudget()
    result.pictures = pictures
  proc pictures(html: string; budget: PageBudget): int =
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.budget = budget
    for op in layoutRichHtml(html, opts, makeTtfMeasurer(nil)).ops:
      if op.kind == ropImage: inc result

  test "leaves the ones after it their place while there is room":
    check pictures(img(bad) & img(good), budgetOf(2 * 1024)) == 1

  test "counts by the size its header asks for":
    let budget = budgetOf(2 * 1024)
    check pictures(img(bad) & img(bad) & img(good), budget) == 0
    check budget.pictures == 0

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
      let budget = budgetOf(1 shl 20)
      check pictures(img(file), budget) == 0

  test "and so do all pictures of a page, in every part of it":
    let budget = budgetOf(3 * 1024)
    let g1 = rasterizeFragment(config(), img(good) & img(good), "", 60, budget = budget)
    check g1.imageBytes == 2 * 1024
    check budget.pictures == 1024
    let g2 = rasterizeFragment(config(), img(good) & img(good), "", 60, budget = budget)
    check g2.imageBytes == 1024
    check budget.pictures == 0
    # What did not fit is known, so that the part is drawn again with room.
    check g1.leftOut == 0
    check g2.leftOut == 1024

  test "says so in its place when it is left out":
    proc texts(html: string; budget: PageBudget): string =
      var opts = defaultLayoutOptions(760, rtkDark)
      opts.budget = budget
      for op in layoutRichHtml(html, opts, makeTtfMeasurer(nil)).ops:
        if op.kind == ropText: result.add op.text & " "
    let noAlt = img(good).replace("alt=\"none\" ", "")
    check "left out" in texts(noAlt, budgetOf(10))
    check "left out" in texts(img(good), budgetOf(10))
    check "none" in texts(img(good), budgetOf(10))
    check "left out" in texts("<img src=\"" & LeftOutSrc & "\">", newPageBudget())
    # One that fits, or is no picture, is not left out.
    check "left out" notin texts(noAlt, budgetOf(1024))
    check "left out" notin texts(img(bad), budgetOf(1024))

  test "and so is one too large for any page, which takes nothing from it":
    # A header of 6000 x 6000 pixels; the size is judged before the rest.
    var file = good
    for i in [16, 20]: (file[i + 2] = '\x17'; file[i + 3] = '\x70')
    var c = 0xFFFFFFFF'u32
    for i in 12 ..< 29:
      c = c xor uint32(ord(file[i]))
      for _ in 0 ..< 8: c = if (c and 1) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
    c = c xor 0xFFFFFFFF'u32
    for i in 0 .. 3: file[29 + i] = char((c shr (24 - 8 * i)) and 255)
    check pngPixelBytes(file) == 6000 * 6000 * 4
    let budget = newPageBudget()
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.budget = budget
    var said = ""
    for op in layoutRichHtml(img(file), opts, makeTtfMeasurer(nil)).ops:
      if op.kind == ropText: said.add op.text & " "
    check "left out" in said
    check budget.pictures == MaxPageImageBytes
    check budget.leftOut == 0            # it is not drawn again for more room

  test "a layout without a budget has one of its own":
    let opts = LayoutOptions(widthPx: 760, baseFontSize: 15, theme: themeFor(rtkDark))
    check layoutRichHtml(img(good), opts, makeTtfMeasurer(nil)).ops.anyIt(it.kind == ropImage)

suite "a page longer than the renderer takes":
  test "is refused, not cut":
    check rasterizeFragment(config(), repeat("<b>x</b>", MaxRichNodes div 2), "", 60) != nil
    var why = ""
    try: discard rasterizeFragment(config(), repeat("<b>x</b>", MaxRichNodes div 2) & "y", "", 60)
    except PageLimitError as e: why = e.msg
    check "longer" in why
    # Also when nothing before the cut is drawn: what comes after it is missing.
    let blank = repeat("<div></div>", MaxRichNodes div 2)
    check rasterizeFragment(config(), blank, "", 60) == nil
    expect PageLimitError:
      discard rasterizeFragment(config(), blank & blank & "<h1>last</h1>", "", 60)
    var cut = false
    discard parseRichHtml(repeat("<b>", 10) & repeat("x", MaxRichTextBytes), cut)
    check not cut
    discard parseRichHtml(repeat("<b>", 10) & repeat("x", MaxRichTextBytes + 1), cut)
    check cut
    discard parseRichHtml("<p>x</p><!--" & newString(MaxRichInputBytes) & "-->", cut)
    check cut
    # Only closing tags after the last node: nothing is missing.
    discard parseRichHtml("<div><p>x</p></div>", cut, maxNodes = 3)
    check not cut
    discard parseRichHtml("<div><p>x</p></div>y", cut, maxNodes = 3)
    check cut

  test "but large pictures do not make it long":
    var px = newSeq[uint8](1000 * 700 * 4)
    var seed = 1'u32
    for b in px.mitems:
      seed = seed * 1664525 + 1013904223
      b = uint8(seed shr 24)
    let uri = "<img src=\"data:image/png;base64," & base64.encode(encodePng(1000, 700, px)) & "\">"
    let page = uri & "<p>between</p>" & uri & uri & uri & "<p>last</p>"
    check page.len > 12_000_000
    let ops = layoutHtmlWithBoxes(page, defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(nil))
    check not ops.cut
    check ops.displayList.ops.countIt(it.kind == ropImage) == 4
    check ops.displayList.ops.anyIt(it.kind == ropText and "last" in it.text)

suite "what the add-ons draw for a page":
  var drawn = 0
  proc caps(side: int; ok = true): FastHtmlCapabilities =
    drawn = 0
    let draw = proc (): SvgRaster =
      inc drawn
      if ok: SvgRaster(image: some(initRgbaImage(side, side, newSeq[byte](side * side * 4))))
      else: svgError("refused")
    result.svg = proc (svg: string; maxW, maxH: int): SvgRaster = draw()
    result.video = VideoAddon(name: "video",
      poster: proc (path: string; maxW, maxH: int): SvgRaster = draw())

  test "shares one limit, posters included":
    let c = caps(1024).forOnePage(3 * 1024 * 1024 * 4)
    check c.svg("", 9, 9).image.isSome
    check c.video.poster("", 9, 9).image.isSome
    check c.svg("", 9, 9).image.isSome
    # One more is drawn, which tells; then none.
    check c.svg("", 9, 9).error == OverPageLimit
    check c.video.poster("", 9, 9).error == OverPageLimit
    check c.svg("", 9, 9).error == OverPageLimit
    check drawn == 4
    check c.video.name == "video"

  test "counts a small one, and one that is refused, for something":
    for ok in [true, false]:
      let c = caps(1, ok).forOnePage(10 * MinDrawnBytes)
      for i in 1 .. 100: discard c.svg("", 9, 9)
      check drawn == 11

  test "says so in the place of an inline SVG that is left out":
    let doc = parseHtml(repeat("<svg width=\"2000\" height=\"2000\"><title>map</title></svg>", 40))
    proc page(c: FastHtmlCapabilities; media: bool): string =
      let form = extractForm(doc)
      let blocks = if media: layoutPage(doc, form, 80, media = true, caps = c)
                   else: layoutPageHybrid(doc, form, 800, caps = c)
      for b in blocks:
        result.add b.html & "\n"
        if b.kind == bkLines: result.add b.lines.mapIt(it.mapIt(it.text).join("")).join("\n")
    for media in [false, true]:
      let fit = MaxPageDrawnBytes div (2048 * 2048 * 4)
      let got = page(caps(2048).forOnePage, media)
      check drawn == fit + 1
      check got.count("data:image/png") == fit
      check got.count("left out") == 40 - fit
      # Control: small ones all fit.
      check "left out" notin page(caps(16).forOnePage, media)
      check drawn == 40

suite "the work of drawing a page":
  proc workOf(html: string): int =
    let budget = newPageBudget()
    var opts = defaultLayoutOptions(760, rtkDark)
    opts.budget = budget
    let dl = layoutRichHtml(html, opts, makeTtfMeasurer(fonts))
    discard rasterizeDisplayList(dl, fonts, budget = budget)
    MaxPageWork - budget.work

  proc stacked(n: int): string =
    "<svg width=\"700\" height=\"4000\" viewBox=\"0 0 700 4000\">" &
      repeat("<rect x=\"0\" y=\"0\" width=\"700\" height=\"4000\" fill=\"#123456\" fill-opacity=\"0.5\"/>", n) & "</svg>"

  test "of an ordinary long page is a small part of the budget":
    var page = ""
    for i in 1 .. 100:
      page.add "<div style=\"border-radius:8px;border:1px solid #444;padding:12px\"><h2>Head " & $i &
        "</h2><p>Ordinary text of a page, with <b>bold</b> and <i>slanted</i> words.</p></div>"
    check workOf(page) in 1_000_000 .. MaxPageWork div 8

  test "grows with every box drawn over the same place":
    let (one, ten) = (workOf(stacked(1)), workOf(stacked(10)))
    check ten - one > 8 * 600 * 3000

  proc workOf(op: RichDrawOp; pack = fonts): int =
    ## What one operation adds to a canvas of 400 x 400 pixels.
    let budget = newPageBudget()
    let dl = RichDisplayList(width: 400, height: 400, bgColor: rgba(0, 0, 0), ops: @[op])
    discard rasterizeDisplayList(dl, pack, budget = budget)
    MaxPageWork - budget.work - 400 * 400

  test "counts what each shape is drawn on":
    let (ink, line) = (rgba(200, 0, 0), rgba(0, 200, 0))
    let all = 400 * 400
    let rect = RichDrawOp(kind: ropRect, x: 10, y: 10, w: 200, h: 100, color: ink, hasFill: true)
    check workOf(rect) in 20_000 .. 20_100
    # One that is not filled is not drawn, so it counts for next to nothing.
    var empty = rect
    empty.hasFill = false
    check workOf(empty) in 1 .. 100
    # A border counts where it reaches, however small its box.
    var round = RichDrawOp(kind: ropRoundedRect, x: 200, y: 200, w: 1, h: 1, radius: 1,
                           strokeColor: line, hasStroke: true, strokeWidth: 1)
    check workOf(round) in 9 .. 200
    round.strokeWidth = 5000
    check workOf(round) in all .. all + 100
    var circle = RichDrawOp(kind: ropCircle, x: 200, y: 200, radius: 50, color: ink, hasFill: true,
                            strokeColor: line)
    check workOf(circle) in 100 * 100 .. 110 * 110
    circle.hasStroke = true
    circle.strokeWidth = 5000
    check workOf(circle) in all .. all + 100
    check workOf(RichDrawOp(kind: ropLine, x: 0, y: 0, x2: 400, y2: 400, strokeWidth: 1,
                            strokeColor: line)) in all .. all + 100
    check workOf(RichDrawOp(kind: ropRule, x: 0, y: 50, x2: 400, y2: 50, strokeWidth: 10,
                            strokeColor: line)) in 4000 .. 4900
    let corners = @[RichPoint(x: 0, y: 0), RichPoint(x: 400, y: 0), RichPoint(x: 400, y: 400),
                    RichPoint(x: 0, y: 400)]
    check workOf(RichDrawOp(kind: ropPolyline, points: corners, closed: true, hasFill: true,
                            color: ink)) in all .. all + 3000
    # Every row looks at every corner.
    var many: seq[RichPoint]
    for i in 0 ..< 1000: many.add RichPoint(x: 0, y: float32(i mod 2) * 400)
    check workOf(RichDrawOp(kind: ropPolyline, points: many, closed: true, hasFill: true,
                            color: ink)) >= 400 * 1000
    check workOf(RichDrawOp(kind: ropPolyline, points: @[corners[0], corners[2], corners[0]],
                            hasStroke: true, strokeWidth: 1, strokeColor: line)) in 2 * all .. 2 * all + 100
    # A picture counts by its own pixels when it is made smaller.
    let picture = RichDrawOp(kind: ropImage, x: 0, y: 0, w: 50, h: 50, imgW: 500, imgH: 500,
                             imgPixels: newSeq[uint8](500 * 500 * 4))
    check workOf(picture) in 500 * 500 .. 500 * 500 + 100
    var grown = picture
    (grown.w, grown.h) = (4000'f32, 4000'f32)
    check workOf(grown) in all .. all + 100

  test "counts the glyphs of a canvas, the same each time":
    proc text(s: string; size = 20): RichDrawOp =
      RichDrawOp(kind: ropText, x: 10, y: 100, text: s, fontSize: size, color: rgba(255, 255, 255))
    let pack = loadDefaultFontPack()
    let first = workOf(text("abcdefghij"), pack)
    check first in 10 * GlyphWork .. 10 * GlyphWork + 10 * 1000
    check workOf(text("abcdefghij"), pack) == first
    check workOf(text("aaaaaaaaaa"), pack) in GlyphWork .. 2 * GlyphWork + 10 * 1000
    # And the pixels of each letter.
    let g = pack.getGlyph(frSansRegular, uint32(ord('a')), 100)
    check g.width * g.height > 2000
    check workOf(text("aaaa", 100), pack) >= GlyphWork + 4 * g.width * g.height

  test "counts a glyph again that had to be drawn again":
    # More glyphs than the cache holds, and then the first of them.
    proc total(last: string): int =
      let budget = newPageBudget()
      var ops = @[RichDrawOp(kind: ropText, y: 100, text: "A", fontSize: 150)]
      for size in 151 .. 249:
        ops.add RichDrawOp(kind: ropText, y: 100, fontSize: size,
                           text: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
      ops.add RichDrawOp(kind: ropText, y: 100, text: last, fontSize: 150)
      let dl = RichDisplayList(width: 400, height: 400, bgColor: rgba(0, 0, 0), ops: ops)
      discard rasterizeDisplayList(dl, loadDefaultFontPack(), budget = budget)
      MaxPageWork - budget.work
    let a = fonts.getGlyph(frSansRegular, uint32(ord('A')), 150)
    check total("A") - total("") == GlyphWork + 16 + a.width * a.height

  test "counts turning it into characters, on the tiers that do":
    var cfg = config()
    proc workOn(tier: GraphicsTier): int =
      cfg.tier = tier
      rasterizeFragment(cfg, "<p>text</p>", "", 60).work
    # It takes the time of its cells, however large they are.
    for (w, h) in [(6, 12), (10, 20), (20, 40)]:
      (cfg.cellW, cfg.cellH, cfg.tier) = (w, h, gtKittyPlaceholder)
      let g = rasterizeFragment(cfg, "<p>text</p>", "", 60)
      let cells = g.cols * g.rows
      check g.work >= g.img.width * g.img.height
      check workOn(gtUnicodeOctant) - g.work == 5200 * cells
      check workOn(gtUnicodeSextant) - g.work == 1600 * cells

  test "keeps a bounded number of drawn glyphs, and draws one again":
    const limit = 64 * 1024 * 1024
    let pack = loadDefaultFontPack()
    proc held(): int =
      for g in pack.cache.values: result += g.alpha.len
    discard pack.getGlyph(frSansRegular, uint32(ord('A')), 150)
    var most = 0
    for size in 150 .. 249:
      for cp in 0x41'u32 .. 0x7A'u32: discard pack.getGlyph(frSansRegular, cp, size)
      most = max(most, held())
    check most > limit div 2              # the cache does keep them
    check most <= limit + 256 * 256
    check pack.glyphsDrawn == 100 * 58    # 'A' at 150 was there
    # With the cache emptied since, the first is drawn again, and is the same.
    let again = pack.getGlyph(frSansRegular, uint32(ord('A')), 150)
    check pack.glyphsDrawn == 100 * 58 + 1
    check again.width > 50

  test "a large text has the size it is measured at":
    let pack = loadDefaultFontPack()
    let (small, large) = (pack.getGlyph(frSansRegular, uint32(ord('n')), 130),
                          pack.getGlyph(frSansRegular, uint32(ord('n')), 200))
    check large.width > small.width + 20
    let measure = makeTtfMeasurer(pack)
    check abs(measure("n", rffSans, 200, false, false) - large.advance) < 0.01
    check abs(measure("n", rffSans, 130, false, false) - small.advance) < 0.01

  test "is refused before it is done":
    let start = cpuTime()
    expect PageLimitError: discard workOf(stacked(400))
    check cpuTime() - start < 30.0
    let budget = newPageBudget()
    budget.work = 1000
    expect PageLimitError:
      discard rasterizeFragment(config(), "<p>x</p>", "", 60, budget = budget)

  test "counts a glyph once, and measuring draws none":
    let pack = loadDefaultFontPack()
    let measure = makeTtfMeasurer(pack)
    let wide = measure("Hello, wide world", rffSans, 17, false, false)
    check wide > 50
    check pack.glyphsDrawn == 0
    let dl = layoutRichHtml("<p>aaaa bbbb</p>", defaultLayoutOptions(760, rtkDark), measure)
    discard rasterizeDisplayList(dl, pack)
    check pack.glyphsDrawn in 2 .. 3
    let drawn = pack.glyphsDrawn
    discard rasterizeDisplayList(dl, pack)
    check pack.glyphsDrawn == drawn
    # The width is that of the drawn glyphs.
    var sum = 0'f32
    for ch in "Hello, wide world": sum += pack.getGlyph(frSansRegular, uint32(ord(ch)), 17).advance
    check abs(sum - wide) < 0.01
