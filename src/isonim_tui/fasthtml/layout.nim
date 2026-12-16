## fasthtml/layout.nim — lays a FastHTML page out for a terminal.
##
## The output is a list of blocks for a given width in cells: runs of
## styled text lines (headings, paragraphs with inline bold / italic /
## code / links, lists, preformatted text, quotations, definition lists,
## tables drawn with box-drawing characters, `ah-card` and `ah-callout`
## frames, `ah-row` / `ah-compare` / `ah-grid` as side-by-side columns,
## `<figure data-ah-chart>` as a text chart, `<img>` as a captioned
## placeholder) and references to the page's form controls, which the
## terminal view turns into isonim-tui widgets.
##
## This module is the renderer boundary of the FastHTML Ask app: the view
## consumes only `Block`s, so another FastHTML renderer can replace this
## one without touching the app.
##
## Terminal cells are coarse, so the layout keeps only what reads in one:
## structure, emphasis, colour and the kit's layout classes. Author CSS is
## honoured for `display: none`, `color`, `background-color`,
## `font-weight` and `font-style`; box-model properties are ignored.
## Controls are always stacked vertically, even inside side-by-side
## layouts, because a widget owns whole terminal rows.

import std/[json, strutils, tables, sets, math]
from std/unicode import runes, Rune, `$`
import ./dom, ./css, ./forms
import ../text/width

type
  TextStyle* = object
    fg*, bg*: string        ## compositor colour names ("" = inherit)
    bold*, italic*, underline*, dim*: bool
    reverse*: bool          ## swapped fg/bg (the terminal view's caret and focus)

  Seg* = object
    text*: string
    style*: TextStyle

  Line* = seq[Seg]

  BlockKind* = enum
    bkLines       ## styled text lines
    bkControl     ## one form control (`control` indexes FhForm.controls)
    bkRadioGroup  ## every radio of one name
    bkSubmit      ## a data-ah-submit button

  Block* = object
    kind*: BlockKind
    lines*: seq[Line]
    control*: int
    radios*: seq[int]

  LayoutCtx = object
    form: FhForm
    controlOf: Table[int, int]        ## node identity → control index
    labelFor: HashSet[string]         ## ids that a <label for> names
    hidden: HashSet[int]              ## node identities with display: none
    styleOf: Table[int, TextStyle]    ## author CSS per node
    radiosDone: HashSet[string]

const
  Muted = "bright_black"
  Accent = "yellow"
  Link = "bright_blue"
  CodeFg = "cyan"
  HeadFg = "bright_white"
  Bullets = ["•", "◦", "▪"]

proc nodeKey(n: FhNode): int = cast[int](n)   # identity of a ref: stable for the doc's lifetime

proc plainLine*(text: string; style = TextStyle()): Line = @[Seg(text: text, style: style)]

proc lineText*(l: Line): string =
  for s in l: result.add s.text

proc lineWidth*(l: Line): int =
  for s in l: result += displayWidth(s.text)

proc padLine(l: Line; w: int): Line =
  result = l
  let have = lineWidth(l)
  if have < w: result.add Seg(text: spaces(w - have))

proc truncateText(s: string; w: int): string =
  ## The longest prefix of `s` at most `w` cells wide.
  var used = 0
  for r in runes(s):
    let cw = displayWidth($r)
    if used + cw > w: break
    result.add $r
    used += cw

proc truncateLine(l: Line; w: int): Line =
  var used = 0
  for s in l:
    let sw = displayWidth(s.text)
    if used + sw <= w:
      result.add s
      used += sw
    else:
      let part = truncateText(s.text, w - used)
      if part.len > 0: result.add Seg(text: part, style: s.style)
      break

proc fitLine(l: Line; w: int): Line = padLine(truncateLine(l, w), w)

# ----------------------------------------------------------------------------
# Author CSS
# ----------------------------------------------------------------------------

proc cssColor(v: string): string =
  ## A CSS colour as the compositor spells it, for the forms a terminal
  ## can show: `#rgb`, `#rrggbb` and the basic named colours.
  let s = v.strip.toLowerAscii
  if s.startsWith("#"):
    if s.len == 7: return s
    if s.len == 4: return "#" & s[1] & s[1] & s[2] & s[2] & s[3] & s[3]
    return ""
  case s
  of "red", "green", "yellow", "blue", "magenta", "cyan", "white", "black": s
  of "gray", "grey": Muted
  of "orange": "#d08770"
  of "purple": "magenta"
  else: ""

proc applyDecls(st: var TextStyle; decls: seq[CssDecl]): bool =
  ## Fold declarations into `st`; true when one says `display: none`.
  for d in decls:
    let v = d.value.toLowerAscii
    case d.name
    of "display":
      if v == "none": result = true
    of "color":
      let c = cssColor(v)
      if c.len > 0: st.fg = c
    of "background-color":
      let c = cssColor(v)
      if c.len > 0: st.bg = c
    of "font-weight":
      st.bold = v in ["bold", "bolder", "600", "700", "800", "900"]
    of "font-style":
      st.italic = v in ["italic", "oblique"]
    else: discard

proc computeAuthorStyles(doc: FhDocument; ctx: var LayoutCtx) =
  var rules: seq[CssRule] = @[]
  for n in doc.root.descendants:
    if n.isElement("style"):
      for r in parseStylesheet(n.textContent, n.line).rules: rules.add r
  var ancestors: seq[FhNode] = @[]
  proc walk(n: FhNode; ctx: var LayoutCtx) =
    if n.kind == fhElement:
      var st = TextStyle()
      var hide = n.hasAttr("hidden")
      for r in rules:
        if matches(r.selector, n, ancestors):
          if applyDecls(st, r.decls): hide = true
      if n.hasAttr("style"):
        if applyDecls(st, parseDecls(n.attr("style"), n.line)): hide = true
      if hide: ctx.hidden.incl nodeKey(n)
      if st != TextStyle(): ctx.styleOf[nodeKey(n)] = st
      ancestors.add n
      for c in n.children: walk(c, ctx)
      discard ancestors.pop()
    else:
      for c in n.children: walk(c, ctx)
  walk(doc.root, ctx)

proc merged(base, over: TextStyle): TextStyle =
  result = base
  if over.fg.len > 0: result.fg = over.fg
  if over.bg.len > 0: result.bg = over.bg
  if over.bold: result.bold = true
  if over.italic: result.italic = true
  if over.underline: result.underline = true
  if over.dim: result.dim = true

# ----------------------------------------------------------------------------
# Inline content
# ----------------------------------------------------------------------------

const
  InlineTags = ["span", "strong", "b", "em", "i", "code", "a", "small", "mark",
                "u", "s", "del", "kbd", "sub", "sup", "abbr", "q", "time"]
  ControlTags = ["input", "select", "textarea", "button"]
  SkipTags = ["head", "script", "style", "title", "meta", "link", "template",
              "noscript", "option"]

type Run = object
  text: string
  style: TextStyle
  hardBreak: bool

proc isInline(n: FhNode; ctx: LayoutCtx): bool =
  n.kind == fhText or (n.kind == fhElement and n.tag in InlineTags)

proc collectInline(n: FhNode; style: TextStyle; ctx: LayoutCtx; runs: var seq[Run];
                   pre: bool) =
  if n.kind == fhText:
    var t = n.text
    if not pre:
      t = t.replace('\n', ' ').replace('\t', ' ').replace('\r', ' ')
      while "  " in t: t = t.replace("  ", " ")
      t = t.replace(" ", " ")
    runs.add Run(text: t, style: style)
    return
  if n.kind != fhElement: return
  if nodeKey(n) in ctx.hidden: return
  var st = style
  case n.tag
  of "strong", "b": st.bold = true
  of "em", "i": st.italic = true
  of "u": st.underline = true
  of "code", "kbd": st.fg = CodeFg
  of "a": (st.fg = Link; st.underline = true)
  of "small", "sub", "sup": st.dim = true
  of "mark": st.bg = "#5c5228"
  of "s", "del": st.dim = true
  of "br":
    runs.add Run(hardBreak: true)
    return
  else: discard
  st = merged(st, ctx.styleOf.getOrDefault(nodeKey(n)))
  for c in n.children: collectInline(c, st, ctx, runs, pre)
  if n.tag == "a":
    let href = n.attr("href")
    if href.len > 0 and href != n.textContent.strip and not href.startsWith("#"):
      runs.add Run(text: " ⟨" & href & "⟩", style: TextStyle(fg: Muted))

type Wrapper = object
  width: int
  lines: seq[Line]
  line: Line
  used: int
  pendingSpace: bool
  spaceStyle: TextStyle

proc emit(wr: var Wrapper) =
  wr.lines.add wr.line
  wr.line = @[]
  wr.used = 0

proc addWord(wr: var Wrapper; word: string; st: TextStyle) =
  var wword = word
  var ww = displayWidth(wword)
  if wr.used > 0 and wr.used + (if wr.pendingSpace: 1 else: 0) + ww > wr.width:
    wr.emit()
    wr.pendingSpace = false
  if wr.pendingSpace and wr.used > 0:
    wr.line.add Seg(text: " ", style: wr.spaceStyle)
    inc wr.used
  wr.pendingSpace = false
  while ww > wr.width - wr.used:
    let part = truncateText(wword, wr.width - wr.used)
    if part.len == 0:
      if wr.used == 0: return        # a glyph wider than the whole line
      wr.emit()
      continue
    wr.line.add Seg(text: part, style: st)
    wr.emit()
    wword = wword[part.len .. ^1]
    ww = displayWidth(wword)
  if wword.len > 0:
    if wr.line.len > 0 and wr.line[^1].style == st:
      wr.line[^1].text.add wword
    else:
      wr.line.add Seg(text: wword, style: st)
    wr.used += ww

proc wrapRuns(runs: seq[Run]; width: int): seq[Line] =
  ## Greedy word wrap of styled runs to `width` cells. Words longer than a
  ## line are broken at the width.
  var wr = Wrapper(width: max(1, width))
  for r in runs:
    if r.hardBreak:
      wr.emit()
      wr.pendingSpace = false
      continue
    var i = 0
    let t = r.text
    while i < t.len:
      if t[i] == ' ':
        wr.pendingSpace = wr.used > 0
        wr.spaceStyle = r.style
        inc i
        continue
      var j = i
      while j < t.len and t[j] != ' ': inc j
      wr.addWord(t[i ..< j], r.style)
      i = j
  if wr.line.len > 0: wr.lines.add wr.line
  wr.lines

# ----------------------------------------------------------------------------
# Block layout
# ----------------------------------------------------------------------------

proc linesBlock(lines: seq[Line]): Block = Block(kind: bkLines, lines: lines)
proc blankBlock(): Block = linesBlock(@[newSeq[Seg]()])

proc isBlank(b: Block): bool =
  b.kind == bkLines and b.lines.len == 1 and b.lines[0].lineWidth == 0

proc hasControls(bs: seq[Block]): bool =
  for b in bs:
    if b.kind != bkLines: return true
  false

proc allLines(bs: seq[Block]): seq[Line] =
  for b in bs:
    if b.kind == bkLines:
      for l in b.lines: result.add l

proc normalize(bs: seq[Block]): seq[Block] =
  ## Merge adjacent text blocks, collapse runs of blank lines, trim blank
  ## lines at both ends.
  for b in bs:
    if b.kind == bkLines:
      if b.lines.len == 0: continue
      if result.len > 0 and result[^1].kind == bkLines:
        for l in b.lines:
          let blank = l.lineWidth == 0
          if blank and result[^1].lines.len > 0 and result[^1].lines[^1].lineWidth == 0:
            continue
          result[^1].lines.add l
      else:
        result.add b
    else:
      result.add b
  # Trim.
  while result.len > 0 and result[0].kind == bkLines and result[0].lines.len > 0 and
        result[0].lines[0].lineWidth == 0:
    result[0].lines.delete(0)
    if result[0].lines.len == 0: result.delete(0)
  while result.len > 0 and result[^1].kind == bkLines and result[^1].lines.len > 0 and
        result[^1].lines[^1].lineWidth == 0:
    discard result[^1].lines.pop()
    if result[^1].lines.len == 0: discard result.pop()

proc prefixLines(bs: seq[Block]; first, rest: Line; width: int): seq[Block] =
  ## Prefix every text line (the very first with `first`, others with
  ## `rest`); controls are left as they are.
  var isFirst = true
  for b in bs:
    if b.kind == bkLines:
      var nb = Block(kind: bkLines)
      for l in b.lines:
        var nl = (if isFirst: first else: rest)
        isFirst = false
        for s in l: nl.add s
        nb.lines.add nl
      result.add nb
    else:
      isFirst = false
      result.add b

proc layoutNode(n: FhNode; width: int; style: TextStyle; ctx: var LayoutCtx;
                depth: int): seq[Block]

proc layoutFlow(nodes: seq[FhNode]; width: int; style: TextStyle;
                ctx: var LayoutCtx; depth: int; pre = false): seq[Block] =
  ## Lay out a sequence of sibling nodes: inline runs become wrapped
  ## paragraphs, block-level nodes are laid out in turn.
  var runs: seq[Run] = @[]
  proc flush(result: var seq[Block]) =
    var nonEmpty = false
    for r in runs:
      if r.hardBreak or r.text.strip.len > 0: nonEmpty = true
    if nonEmpty:
      if pre:
        var lines: seq[Line] = @[]
        var cur: Line = @[]
        for r in runs:
          let parts = r.text.split('\n')
          for k, p in parts:
            if k > 0:
              lines.add cur
              cur = @[]
            if p.len > 0: cur.add Seg(text: p.replace("\t", "    "), style: r.style)
        lines.add cur
        for l in lines.mitems: l = truncateLine(l, width)
        result.add linesBlock(lines)
      else:
        result.add linesBlock(wrapRuns(runs, width))
    runs = @[]
  for n in nodes:
    if n.kind == fhComment: continue
    if n.kind == fhElement and nodeKey(n) in ctx.hidden: continue
    if n.isInline(ctx) and not (n.kind == fhElement and n.tag in ControlTags):
      collectInline(n, style, ctx, runs, pre)
    elif n.kind == fhElement and n.tag == "br":
      runs.add Run(hardBreak: true)
    else:
      flush(result)
      for b in layoutNode(n, width, style, ctx, depth): result.add b
  flush(result)

proc headingLines(n: FhNode; width: int; style: TextStyle; ctx: LayoutCtx): seq[Line] =
  let level = parseInt($n.tag[1])
  var st = style
  st.bold = true
  if level <= 2: st.fg = HeadFg
  var runs: seq[Run] = @[]
  for c in n.children: collectInline(c, merged(st, ctx.styleOf.getOrDefault(nodeKey(n))), ctx, runs, false)
  result = wrapRuns(runs, width)
  if level == 1:
    var w = 0
    for l in result: w = max(w, lineWidth(l))
    result.add plainLine(repeat("━", max(3, w)), TextStyle(fg: Accent))
  elif level == 2:
    var w = 0
    for l in result: w = max(w, lineWidth(l))
    result.add plainLine(repeat("─", max(3, w)), TextStyle(fg: Muted))

proc boxed(inner: seq[Block]; width: int; title = ""; color = Muted): seq[Block] =
  ## A frame around `inner` (laid out at `width - 4`). Text lines get both
  ## side borders; when the content has controls, which own whole rows,
  ## the frame is drawn as a top and a bottom rule only.
  let st = TextStyle(fg: color)
  let innerW = max(1, width - 4)
  var top = "╭"
  if title.len > 0:
    let t = truncateText(" " & title & " ", max(0, width - 4))
    top.add "─" & t & repeat("─", max(0, width - 3 - displayWidth(t)))
  else:
    top.add repeat("─", max(0, width - 2))
  top.add "╮"
  result.add linesBlock(@[plainLine(top, st)])
  let framed = not hasControls(inner)
  for b in inner:
    if b.kind == bkLines:
      var nb = Block(kind: bkLines)
      for l in b.lines:
        var nl: Line = @[Seg(text: (if framed: "│ " else: "  "), style: st)]
        for s in fitLine(l, innerW): nl.add s
        if framed: nl.add Seg(text: " │", style: st)
        nb.lines.add nl
      result.add nb
    else:
      result.add b
  result.add linesBlock(@[plainLine("╰" & repeat("─", max(0, width - 2)) & "╯", st)])

proc columns(children: seq[FhNode]; width: int; style: TextStyle; ctx: var LayoutCtx;
             depth: int; perRow: int): seq[Block] =
  ## Side-by-side columns (`ah-row`, `ah-compare`, `ah-grid`). Falls back
  ## to stacking when a column holds a control or the width is too small.
  let gap = 2
  let n = children.len
  if n == 0: return
  let cols = max(1, min(perRow, n))
  let colW = (width - gap * (cols - 1)) div cols
  if cols == 1 or colW < 14:
    for c in children:
      for b in layoutNode(c, width, style, ctx, depth + 1): result.add b
      result.add blankBlock()
    return
  var laid: seq[seq[Block]] = @[]
  for c in children: laid.add normalize(layoutNode(c, colW, style, ctx, depth + 1))
  for l in laid:
    if hasControls(l):
      for bs in laid:
        for b in bs: result.add b
        result.add blankBlock()
      return
  var start = 0
  while start < n:
    let stop = min(n, start + cols)
    var colLines: seq[seq[Line]] = @[]
    var h = 0
    for k in start ..< stop:
      colLines.add allLines(laid[k])
      h = max(h, colLines[^1].len)
    var rows: seq[Line] = @[]
    for r in 0 ..< h:
      var line: Line = @[]
      for k, cl in colLines:
        if k > 0: line.add Seg(text: spaces(gap))
        line.add fitLine(if r < cl.len: cl[r] else: @[], colW)
      rows.add line
    result.add linesBlock(rows)
    result.add blankBlock()
    start = stop

proc tableBlock(t: FhNode; width: int; style: TextStyle; ctx: LayoutCtx): seq[Block] =
  ## A table drawn with box-drawing characters. Column widths start from
  ## the cells' natural widths and shrink proportionally to fit.
  var rows: seq[(seq[seq[Run]], bool)] = @[]    # cells' runs, header row?
  for tr in t.descendants:
    if not tr.isElement("tr"): continue
    var cells: seq[seq[Run]] = @[]
    var header = true
    for c in tr.children:
      if c.kind != fhElement or c.tag notin ["td", "th"]: continue
      if c.tag == "td": header = false
      var runs: seq[Run] = @[]
      var st = style
      if c.tag == "th": st.bold = true
      for ch in c.children: collectInline(ch, st, ctx, runs, false)
      cells.add runs
    if cells.len > 0: rows.add (cells, header)
  if rows.len == 0: return
  var ncols = 0
  for (cells, _) in rows: ncols = max(ncols, cells.len)
  var natural = newSeq[int](ncols)
  for (cells, _) in rows:
    for i, runs in cells:
      var w = 0
      for r in runs: w += displayWidth(r.text)
      natural[i] = max(natural[i], min(w, 60))
  for i in 0 ..< ncols: natural[i] = max(1, natural[i])
  let avail = max(ncols * 3, width - (3 * ncols + 1))
  var widths = natural
  var total = 0
  for w in widths: total += w
  if total > avail:
    for i in 0 ..< ncols:
      widths[i] = max(3, int(floor(float(natural[i]) * float(avail) / float(total))))
  let bst = TextStyle(fg: Muted)
  proc rule(l, m, r: string): Line =
    var s = l
    for i, w in widths:
      s.add repeat("─", w + 2)
      s.add(if i == widths.high: r else: m)
    plainLine(s, bst)
  var lines: seq[Line] = @[rule("┌", "┬", "┐")]
  for ri, (cells, header) in rows:
    var wrapped: seq[seq[Line]] = @[]
    var h = 1
    for i in 0 ..< ncols:
      let ls = if i < cells.len: wrapRuns(cells[i], widths[i]) else: @[]
      wrapped.add ls
      h = max(h, ls.len)
    for r in 0 ..< h:
      var line: Line = @[Seg(text: "│ ", style: bst)]
      for i in 0 ..< ncols:
        line.add fitLine(if r < wrapped[i].len: wrapped[i][r] else: @[], widths[i])
        line.add Seg(text: (if i == ncols - 1: " │" else: " │ "), style: bst)
      lines.add line
    if header and ri < rows.high: lines.add rule("├", "┼", "┤")
  lines.add rule("└", "┴", "┘")
  result.add linesBlock(lines)

proc chartBlock(spec: JsonNode; width: int): seq[Line] =
  ## A text rendering of the kit's declarative chart: horizontal bars for
  ## `bar`, a sparkline per series for `line` and `scatter`.
  if spec == nil or spec.kind != JObject: return @[plainLine("(chart: invalid spec)", TextStyle(fg: Muted))]
  let kind = spec.getOrDefault("type").getStr("line")
  var xs: seq[string] = @[]
  if spec.hasKey("x") and spec["x"].kind == JArray:
    for x in spec["x"]:
      xs.add(if x.kind == JString: x.str else: $x)
  var series: seq[(string, seq[float])] = @[]
  if spec.hasKey("series") and spec["series"].kind == JArray:
    for s in spec["series"]:
      if s.kind != JObject: continue
      var vals: seq[float] = @[]
      if s.hasKey("values") and s["values"].kind == JArray:
        for v in s["values"]:
          vals.add(case v.kind
                   of JInt: float(v.num)
                   of JFloat: v.fnum
                   else: NaN)
      series.add (s.getOrDefault("name").getStr(""), vals)
  if series.len == 0: return @[plainLine("(chart: no series)", TextStyle(fg: Muted))]
  var hi = -Inf
  var lo = Inf
  for (_, vals) in series:
    for v in vals:
      if v == v:
        hi = max(hi, v)
        lo = min(lo, v)
  if hi == -Inf: return @[plainLine("(chart: no values)", TextStyle(fg: Muted))]
  let palette = ["cyan", "yellow", "green", "magenta", "red", "blue"]
  proc fmt(v: float): string =
    if v == floor(v) and abs(v) < 1e15: $int(v) else: formatFloat(v, ffDecimal, 2)
  if kind == "bar":
    var labelW = 0
    for i in 0 ..< (if series.len > 0: series[0][1].len else: 0):
      let x = if i < xs.len: xs[i] else: $(i + 1)
      labelW = max(labelW, displayWidth(x))
    labelW = min(labelW, width div 3)
    let base = min(0.0, lo)
    let span = max(1e-9, hi - base)
    let barW = max(4, width - labelW - 12)
    var maxLen = 0
    for (_, vals) in series: maxLen = max(maxLen, vals.len)
    for i in 0 ..< maxLen:
      for si, (name, vals) in series:
        if i >= vals.len or vals[i] != vals[i]: continue
        let x = if si == 0: (if i < xs.len: xs[i] else: $(i + 1)) else: ""
        let n = int(round((vals[i] - base) / span * float(barW)))
        result.add @[Seg(text: alignLeft(truncateText(x, labelW), labelW) & " │", style: TextStyle(fg: Muted)),
                     Seg(text: repeat("█", max(0, n)), style: TextStyle(fg: palette[si mod palette.len])),
                     Seg(text: " " & fmt(vals[i]))]
  else:
    const ticks = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    let span = max(1e-9, hi - lo)
    var nameW = 0
    for (name, _) in series: nameW = max(nameW, displayWidth(name))
    nameW = min(nameW, width div 4)
    for si, (name, vals) in series:
      var spark = ""
      for v in vals:
        if v != v: spark.add " "
        else: spark.add ticks[min(7, int((v - lo) / span * 7.999))]
      result.add @[Seg(text: alignLeft(truncateText(name, nameW), nameW) & " ", style: TextStyle(fg: Muted)),
                   Seg(text: truncateText(spark, max(1, width - nameW - 20)),
                       style: TextStyle(fg: palette[si mod palette.len])),
                   Seg(text: "  " & fmt(lo) & " – " & fmt(hi), style: TextStyle(fg: Muted))]
    if xs.len > 0:
      result.add plainLine(spaces(nameW + 1) & truncateText(xs[0] & " … " & xs[^1], width - nameW - 1),
                           TextStyle(fg: Muted))
  let xl = spec.getOrDefault("xLabel").getStr("")
  let yl = spec.getOrDefault("yLabel").getStr("")
  if xl.len > 0 or yl.len > 0:
    result.add plainLine((if yl.len > 0: "y: " & yl & "  " else: "") & (if xl.len > 0: "x: " & xl else: ""),
                         TextStyle(fg: Muted, italic: true))

proc controlBlocks(n: FhNode; ctx: var LayoutCtx): seq[Block] =
  let key = nodeKey(n)
  if not ctx.controlOf.hasKey(key): return
  let idx = ctx.controlOf[key]
  let c = ctx.form.controls[idx]
  case c.kind
  of fcSubmit: result.add Block(kind: bkSubmit, control: idx)
  of fcRadio:
    if c.name.len == 0:
      result.add Block(kind: bkRadioGroup, radios: @[idx])
    elif c.name notin ctx.radiosDone:
      ctx.radiosDone.incl c.name
      var group: seq[int] = @[]
      for o in ctx.form.controls:
        if o.kind == fcRadio and o.name == c.name: group.add o.index
      result.add Block(kind: bkRadioGroup, radios: group)
  else: result.add Block(kind: bkControl, control: idx)

proc labelWrapsControl(n: FhNode; ctx: LayoutCtx): bool =
  for d in n.descendants:
    if d.kind == fhElement and ctx.controlOf.hasKey(nodeKey(d)): return true
  false

proc layoutNode(n: FhNode; width: int; style: TextStyle; ctx: var LayoutCtx;
                depth: int): seq[Block] =
  if n.kind == fhText:
    return layoutFlow(@[n], width, style, ctx, depth)
  if n.kind != fhElement and n.kind != fhDocument:
    return
  if n.kind == fhElement:
    if nodeKey(n) in ctx.hidden or n.tag in SkipTags: return
  if depth > 64: return
  let st = merged(style, ctx.styleOf.getOrDefault(nodeKey(n)))
  let w = max(8, width)
  if n.kind == fhDocument:
    return layoutFlow(n.children, w, st, ctx, depth + 1)
  if n.tag in ControlTags:
    return controlBlocks(n, ctx)
  # Layout classes first: they may sit on any element.
  let cls = n.classes
  if "ah-card" in cls:
    var title = ""
    return boxed(normalize(layoutFlow(n.children, w - 4, st, ctx, depth + 1)), w, title) & @[blankBlock()]
  if "ah-callout" in cls:
    let inner = normalize(layoutFlow(n.children, w - 2, st, ctx, depth + 1))
    let bar = @[Seg(text: "▌ ", style: TextStyle(fg: Accent))]
    return prefixLines(inner, bar, bar, w) & @[blankBlock()]
  if "ah-compare" in cls or "ah-row" in cls or "ah-grid" in cls:
    var kids: seq[FhNode] = @[]
    for c in n.children:
      if c.kind == fhElement and nodeKey(c) notin ctx.hidden: kids.add c
    let perRow = if "ah-grid" in cls: max(1, w div 34) else: kids.len
    # A row of submit buttons (ah-actions inside a row) stays a stack.
    return columns(kids, w, st, ctx, depth, perRow)
  case n.tag
  of "h1", "h2", "h3", "h4", "h5", "h6":
    result.add blankBlock()
    result.add linesBlock(headingLines(n, w, st, ctx))
    result.add blankBlock()
  of "p", "figcaption", "summary", "legend", "dt":
    var s2 = st
    if n.tag == "figcaption": (s2.dim = true; s2.italic = true)
    if n.tag in ["summary", "legend", "dt"]: s2.bold = true
    for b in layoutFlow(n.children, w, s2, ctx, depth + 1): result.add b
    if n.tag in ["p", "figcaption"]: result.add blankBlock()
  of "hr":
    result.add linesBlock(@[plainLine(repeat("─", w), TextStyle(fg: Muted))])
  of "pre":
    var s2 = st
    s2.fg = if s2.fg.len > 0: s2.fg else: CodeFg
    let inner = layoutFlow(n.children, w - 2, s2, ctx, depth + 1, pre = true)
    let bar = @[Seg(text: "  ")]
    for b in prefixLines(inner, bar, bar, w): result.add b
    result.add blankBlock()
  of "blockquote":
    let inner = normalize(layoutFlow(n.children, w - 2, merged(st, TextStyle(fg: Muted)), ctx, depth + 1))
    let bar = @[Seg(text: "│ ", style: TextStyle(fg: Muted))]
    for b in prefixLines(inner, bar, bar, w): result.add b
    result.add blankBlock()
  of "ul", "ol":
    var k = 0
    let start = try: parseInt(n.attr("start", "1")) except ValueError: 1
    for li in n.children:
      if not li.isElement("li") or nodeKey(li) in ctx.hidden: continue
      let marker =
        if n.tag == "ol": $(start + k) & ". "
        else: Bullets[min(Bullets.high, depth div 3 mod Bullets.len)] & " "
      inc k
      let mw = displayWidth(marker)
      let inner = normalize(layoutFlow(li.children, w - mw, st, ctx, depth + 1))
      for b in prefixLines(inner, @[Seg(text: marker, style: TextStyle(fg: Accent))],
                           @[Seg(text: spaces(mw))], w):
        result.add b
    result.add blankBlock()
  of "dd":
    let inner = normalize(layoutFlow(n.children, w - 4, st, ctx, depth + 1))
    for b in prefixLines(inner, @[Seg(text: "    ")], @[Seg(text: "    ")], w): result.add b
  of "table":
    for b in tableBlock(n, w, st, ctx): result.add b
    result.add blankBlock()
  of "img":
    let alt = n.attr("alt")
    let src = n.attr("src")
    let shown = if src.startsWith("data:"): "embedded image" else: src
    result.add linesBlock(@[@[Seg(text: "▣ ", style: TextStyle(fg: Accent)),
                              Seg(text: (if alt.len > 0: alt else: "image"), style: TextStyle(italic: true)),
                              Seg(text: "  " & truncateText(shown, max(0, w - displayWidth(alt) - 6)),
                                  style: TextStyle(fg: Muted))]])
  of "figure":
    if n.hasAttr("data-ah-chart"):
      var spec: JsonNode = nil
      try: spec = parseJson(n.attr("data-ah-chart"))
      except CatchableError: spec = nil
      result.add linesBlock(chartBlock(spec, w))
    for b in layoutFlow(n.children, w, st, ctx, depth + 1): result.add b
    result.add blankBlock()
  of "label":
    if n.attr("for").len > 0 and n.attr("for") in ctx.labelFor:
      return            # printed with its control
    if labelWrapsControl(n, ctx):
      # The control carries the label's text; lay out only the controls.
      for d in n.descendants:
        if d.kind == fhElement and d.tag in ControlTags:
          for b in controlBlocks(d, ctx): result.add b
      return
    for b in layoutFlow(n.children, w, st, ctx, depth + 1): result.add b
  of "fieldset":
    let inner = normalize(layoutFlow(n.children, w - 2, st, ctx, depth + 1))
    for b in prefixLines(inner, @[Seg(text: "  ")], @[Seg(text: "  ")], w): result.add b
    result.add blankBlock()
  of "details":
    for b in layoutFlow(n.children, w, st, ctx, depth + 1): result.add b
    result.add blankBlock()
  else:
    # div, section, header, footer, form, body, html, li, …
    for b in layoutFlow(n.children, w, st, ctx, depth + 1): result.add b
    if n.tag in ["section", "header", "footer", "form", "div"] and "ah-actions" notin cls:
      result.add blankBlock()

proc layoutPage*(doc: FhDocument; form: FhForm; width: int): seq[Block] =
  ## Lay `doc` out at `width` cells. `form` must be `extractForm(doc)`.
  var ctx = LayoutCtx(form: form)
  for c in form.controls:
    ctx.controlOf[nodeKey(c.node)] = c.index
    let id = c.node.attr("id")
    if id.len > 0: ctx.labelFor.incl id
  computeAuthorStyles(doc, ctx)
  normalize(layoutNode(doc.body, max(20, width), TextStyle(), ctx, 0))

proc renderPlain*(blocks: seq[Block]; form: FhForm): string =
  ## A plain-text rendering (controls as one-line placeholders), for
  ## diagnostics and tests.
  for b in blocks:
    case b.kind
    of bkLines:
      for l in b.lines: result.add lineText(l).strip(leading = false) & "\n"
    of bkControl:
      let c = form.controls[b.control]
      result.add "[" & $c.kind & " " & c.name & ": " & c.label & "]\n"
    of bkRadioGroup:
      result.add "[radios " & form.controls[b.radios[0]].name & ": " & $b.radios.len & "]\n"
    of bkSubmit:
      result.add "[submit " & form.controls[b.control].label & "]\n"
