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
## Every box is drawn whole: an `ah-card` (its `<legend>` in the top
## border) has both side borders on every row, the rows of the controls
## inside it included — a control block carries the `frames` around it,
## innermost first, and the view draws its rows inside them (`frameLine`).
## A file link (`a.ah-file-ref`, or an `href` under `files/`) is a chip,
## `[name]`, whose segment carries the `href`, so a click on those cells
## opens it. Words are wrapped across style runs: `(` + a link + `)` is one
## word, never split at the run boundary. In media mode (`media = true`)
## an `<img>` the resolver finds and a `<figure data-ah-chart>` become
## `bkGraphic` blocks for the view to draw as cell graphics, with their text
## rendering kept in `lines` as the fallback.
##
## This module is the renderer boundary of an app that shows pages: the view
## consumes only `Block`s, so another FastHTML renderer can replace this
## one without touching the app.
##
## Terminal cells are coarse, so the layout keeps only what reads in one:
## structure, emphasis, colour and the kit's layout classes. Author CSS is
## honoured for `display: none`, `color`, `background-color`,
## `font-weight` and `font-style`; box-model properties are ignored.
## Controls are always stacked vertically, even inside side-by-side
## layouts, because a widget owns whole terminal rows.

import std/[json, strutils, tables, sets, math, base64, os]
from std/typetraits import supportsCopyMem
from std/unicode import runes, Rune, `$`
import ./dom, ./css, ./forms, ./capabilities, ./svg
from ./rich_html/png import encodePng
import ../text/width

export capabilities.MediaRef, capabilities.MediaKind

type
  TextStyle* = object
    fg*, bg*: string        ## compositor colour names ("" = inherit)
    bold*, italic*, underline*, dim*: bool
    reverse*: bool          ## swapped fg/bg (the terminal view's caret and focus)

  Seg* = object
    text*: string
    style*: TextStyle
    href*: string           ## a file link's target (`files/…[#Lm-Ln]`): the cells open it

  Line* = seq[Seg]
    # Declared before `Frame`: Nim 2.2.4 at first takes an object for plain
    # memory when its only managed fields have types declared further down. A
    # `shrink` generated then never frees the frames that a shorter
    # `seq[Frame]` drops.

  Frame* = object
    ## What surrounds a control row inside a box: `left` and `right` drawn
    ## around the row cut / padded to `innerW` cells.
    left*, right*: Line
    innerW*: int

  BlockKind* = enum
    bkLines       ## styled text lines
    bkControl     ## one form control (`control` indexes FhForm.controls)
    bkRadioGroup  ## every radio of one name
    bkSubmit      ## a data-ah-submit button
    bkGraphic     ## page content for the graphics renderer (`layoutPageHybrid`)
    bkMedia       ## an `<audio>` or `<video>`: `lines` is its fallback card, `media` what to play

  Block* = object
    kind*: BlockKind
    lines*: seq[Line]
    control*: int
    radios*: seq[int]
    html*: string                   ## bkGraphic: the content as rich-renderer HTML
    refs*: seq[(string, string)]    ## bkGraphic: (element id, href) of its `a.ah-file-ref` links
    frames*: seq[Frame]             ## the boxes around a non-text block, innermost first
    cols*: int                      ## bkGraphic in media mode: the cells it is drawn in (0 = the page width)
    media*: MediaRef                ## bkMedia: the element

  ImageResolver* = proc (src: string): string
    ## A page's image source to a `data:image/png;base64,…` URI ("" = none).

  LayoutCtx = object
    media: bool                       ## `<img>` and charts as bkGraphic blocks
    resolve: ImageResolver
    caps: FastHtmlCapabilities        ## the add-ons (an inline `<svg>` needs `caps.svg`)
    cellW: int                        ## pixels per cell (media charts)
    form: FhForm
    controlOf: Table[int, int]        ## node identity → control index
    labelFor: HashSet[string]         ## ids that a <label for> names
    hidden: HashSet[int]              ## node identities with display: none
    styleOf: Table[int, TextStyle]    ## author CSS per node
    radiosDone: HashSet[string]

static: doAssert not supportsCopyMem(Frame), "declare `Line` before `Frame`"

const
  Muted = "bright_black"
  Accent = "yellow"
  Link = "bright_blue"
  CodeFg = "cyan"
  HeadFg = "bright_white"
  Bullets = ["•", "◦", "▪"]

proc nodeKey(n: FhNode): int = cast[int](n)   # identity of a ref: stable for the doc's lifetime

const MediaTags = ["audio", "video"]

proc posInt(s: string): int =
  try: max(0, parseInt(s.strip.replace("px", ""))) except ValueError: 0

proc mediaRefOf*(n: FhNode): MediaRef =
  ## An `<audio>` / `<video>` element as the surfaces need it.
  result.kind = if n.tag == "video": mkVideo else: mkAudio
  let own = n.attr("src").strip
  if own.len > 0: result.sources.add own
  for c in n.children:
    if c.kind == fhElement and c.tag == "source" and c.attr("src").strip.len > 0:
      result.sources.add c.attr("src").strip
      if result.mime.len == 0 and own.len == 0: result.mime = c.attr("type")
  if result.sources.len > 0: result.src = result.sources[0]
  result.poster = n.attr("poster").strip
  result.controls = n.hasAttr("controls")
  result.autoplay = n.hasAttr("autoplay")
  result.loop = n.hasAttr("loop")
  result.muted = n.hasAttr("muted")
  result.width = posInt(n.attr("width"))
  result.height = posInt(n.attr("height"))
  let title = n.attr("title").strip
  result.label =
    if title.len > 0: title
    elif result.src.len > 0 and not result.src.startsWith("data:"):
      extractFilename(result.src.split('?')[0].split('#')[0])
    else: $result.kind

proc mediaFallback*(m: MediaRef): string =
  ## The card a client without the add-on shows for `m`.
  if m.kind == mkAudio: audioFallbackText(m.label) else: videoFallbackText(m.label)

proc svgDataUri*(caps: FastHtmlCapabilities; markup: string; maxW: int;
                 error: var string): string =
  ## `markup` drawn by the SVG add-on as a PNG data URI ("" with `error`
  ## set when there is no add-on or it refused).
  if caps.svg == nil:
    error = "svg add-on not enabled"
    return ""
  let r = caps.svg(markup, max(16, min(maxW, MaxSvgPixels)), MaxSvgPixels)
  if r.image.isNone:
    error = r.error
    return ""
  let img = r.image.get
  "data:image/png;base64," & base64.encode(encodePng(img.width, img.height, img.pixels))

proc svgCard(label, why: string): Line =
  @[Seg(text: "▣ ", style: TextStyle(fg: "yellow")),
    Seg(text: (if why == "svg add-on not enabled": svgFallbackText(label)
               else: "[SVG: " & label & " — " & why & "]"),
        style: TextStyle(fg: "bright_black", italic: true))]

proc isSvgSrc*(src: string): bool =
  let s = src.split('?')[0].split('#')[0].toLowerAscii
  s.endsWith(".svg") or s.startsWith("data:image/svg+xml")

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

proc fitLine*(l: Line; w: int): Line = padLine(truncateLine(l, w), w)

proc frameLine*(l: Line; frames: seq[Frame]): Line =
  ## `l` drawn inside `frames` (innermost first): cut / padded to each
  ## frame's inner width, then its sides added.
  result = l
  for f in frames:
    var nl = f.left
    for s in fitLine(result, f.innerW): nl.add s
    for s in f.right: nl.add s
    result = nl

proc frameOffset*(frames: seq[Frame]): int =
  ## The cells left of a framed row's content.
  for f in frames: result += lineWidth(f.left)

proc isFileHref*(href: string): bool =
  href.startsWith("files/") or href.startsWith("./files/")

proc fileChip*(label, href: string): string =
  ## `[name]`: a file link's text shortened to its file name.
  var name = label.strip
  if name.len == 0: name = href.split('#')[0]
  let slash = name.rfind('/')
  if slash >= 0 and slash < name.high: name = name[slash + 1 .. ^1]
  "[" & name & "]"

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
  href: string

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
  if n.tag == "a" and ("ah-file-ref" in n.classes or n.attr("href").isFileHref):
    # A file link: one unbreakable chip naming the file, its cells the link.
    let chip = fileChip(n.textContent.replace('\n', ' '), n.attr("href"))
    runs.add Run(text: chip.replace(" ", "\u00a0"),
                 style: TextStyle(fg: "bright_cyan", underline: true, bold: true),
                 href: n.attr("href"))
    return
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

proc put(wr: var Wrapper; s: Seg) =
  if s.text.len == 0: return
  if wr.line.len > 0 and wr.line[^1].style == s.style and wr.line[^1].href == s.href:
    wr.line[^1].text.add s.text
  else:
    wr.line.add s
  wr.used += displayWidth(s.text)

proc addWord(wr: var Wrapper; word: seq[Seg]) =
  ## One word — the pieces between two spaces, across style runs — on the
  ## current line if it fits, else on the next; a word wider than a whole
  ## line is broken at the width.
  var ww = 0
  for s in word: ww += displayWidth(s.text)
  if ww == 0: return
  if wr.used > 0 and wr.used + (if wr.pendingSpace: 1 else: 0) + ww > wr.width:
    wr.emit()
    wr.pendingSpace = false
  if wr.pendingSpace and wr.used > 0:
    wr.put Seg(text: " ", style: wr.spaceStyle)
  wr.pendingSpace = false
  for piece in word:
    var rest = piece.text
    while rest.len > 0:
      let room = wr.width - wr.used
      let w = displayWidth(rest)
      if w <= room:
        wr.put Seg(text: rest, style: piece.style, href: piece.href)
        break
      let part = truncateText(rest, room)
      if part.len == 0:
        if wr.used == 0: return        # a glyph wider than the whole line
        wr.emit()
        continue
      wr.put Seg(text: part, style: piece.style, href: piece.href)
      wr.emit()
      rest = rest[part.len .. ^1]

proc wrapRuns(runs: seq[Run]; width: int): seq[Line] =
  ## Greedy word wrap of styled runs to `width` cells. A word is everything
  ## between two spaces, whatever runs it spans (so `(` and the link after
  ## it stay together). Words longer than a line are broken at the width.
  var wr = Wrapper(width: max(1, width))
  var word: seq[Seg] = @[]
  proc flushWord(wr: var Wrapper; word: var seq[Seg]) =
    if word.len > 0: wr.addWord(word)
    word = @[]
  for r in runs:
    if r.hardBreak:
      wr.flushWord(word)
      wr.emit()
      wr.pendingSpace = false
      continue
    var i = 0
    let t = r.text
    while i < t.len:
      if t[i] == ' ':
        wr.flushWord(word)
        wr.pendingSpace = wr.used > 0
        wr.spaceStyle = r.style
        inc i
        continue
      var j = i
      while j < t.len and t[j] != ' ': inc j
      word.add Seg(text: t[i ..< j], style: r.style, href: r.href)
      i = j
  wr.flushWord(word)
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
proc escapeHtmlText(s: string): string
proc chartSvg*(spec: JsonNode; widthPx = 560): string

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
  ## A frame around `inner` (laid out at `width - 4`), `title` in its top
  ## border. Every row has both side borders: text lines here, the rows of
  ## controls and pictures through the frame each such block carries.
  let st = TextStyle(fg: color)
  let innerW = max(1, width - 4)
  var top: Line = @[Seg(text: "╭─", style: st)]
  var used = 2
  if title.len > 0:
    let t = truncateText(" " & title & " ", max(0, width - 4))
    top.add Seg(text: t, style: TextStyle(fg: HeadFg, bold: true))
    used += displayWidth(t)
  top.add Seg(text: repeat("─", max(0, width - 1 - used)) & "╮", style: st)
  result.add linesBlock(@[top])
  let side = Frame(left: @[Seg(text: "│ ", style: st)], right: @[Seg(text: " │", style: st)],
                   innerW: innerW)
  for b in inner:
    if b.kind == bkLines:
      var nb = Block(kind: bkLines)
      for l in b.lines: nb.lines.add frameLine(l, @[side])
      result.add nb
    else:
      var nb = b
      nb.frames.add side
      result.add nb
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
  # A column is at least four cells wide, so no more than these can be seen.
  ncols = min(ncols, max(1, width))
  var natural = newSeq[int](ncols)
  for (cells, _) in rows:
    for i, runs in cells:
      if i >= ncols: break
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
    for i in 0 ..< min(cells.len, ncols):
      let ls = wrapRuns(cells[i], widths[i])
      wrapped.add ls
      h = max(h, ls.len)
    # The cells a row does not have are one segment, the same in all its lines.
    let have = min(cells.len, ncols)
    var rest = ""
    for i in have ..< ncols:
      rest.add spaces(widths[i])
      rest.add(if i == ncols - 1: " │" else: " │ ")
    for r in 0 ..< h:
      var line: Line = @[Seg(text: "│ ", style: bst)]
      for i in 0 ..< have:
        line.add fitLine(if r < wrapped[i].len: wrapped[i][r] else: @[], widths[i])
        line.add Seg(text: (if i == ncols - 1: " │" else: " │ "), style: bst)
      if rest.len > 0: line.add Seg(text: rest, style: bst)
      lines.add line
    if header and ri < rows.high: lines.add rule("├", "┼", "┤")
  lines.add rule("└", "┴", "┘")
  result.add linesBlock(lines)

func chartValue(v: JsonNode): float =
  ## A chart's number; NaN, which leaves the value out, for anything else and
  ## for a number so large that the distance between two is not one.
  const Largest = 1e300
  let f = case v.kind
          of JInt: float(v.num)
          of JFloat: v.fnum
          else: NaN
  if abs(f) <= Largest: f else: NaN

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
          vals.add chartValue(v)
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
    # The series that still have a value at `i`: a chart takes the time of its
    # values, not of its series times the longest one.
    var active: seq[int] = @[]
    for si, (_, vals) in series:
      if vals.len > 0: active.add si
    var i = -1
    while active.len > 0:
      inc i
      let current = active
      active.setLen(0)
      for si in current:
        if i + 1 < series[si][1].len: active.add si
        let value = series[si][1][i]
        if value != value: continue
        let x = if si == 0: (if i < xs.len: xs[i] else: $(i + 1)) else: ""
        let n = int(round((value - base) / span * float(barW)))
        result.add @[Seg(text: alignLeft(truncateText(x, labelW), labelW) & " │", style: TextStyle(fg: Muted)),
                     Seg(text: repeat("█", max(0, n)), style: TextStyle(fg: palette[si mod palette.len])),
                     Seg(text: " " & fmt(value))]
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
    # The card's legend (or first heading-like child) is its title.
    var title = ""
    var kids: seq[FhNode] = @[]
    for c in n.children:
      if title.len == 0 and c.kind == fhElement and c.tag == "legend":
        title = c.textContent.splitWhitespace.join(" ")
      else:
        kids.add c
    return boxed(normalize(layoutFlow(kids, w - 4, st, ctx, depth + 1)), w, title) & @[blankBlock()]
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
    let text = @[@[Seg(text: "▣ ", style: TextStyle(fg: Accent)),
                   Seg(text: (if alt.len > 0: alt else: "image"), style: TextStyle(italic: true)),
                   Seg(text: "  " & truncateText(shown, max(0, w - displayWidth(alt) - 6)),
                       style: TextStyle(fg: Muted))]]
    let data = if not ctx.media: ""
               elif src.startsWith("data:image/png;base64,"): src
               elif ctx.resolve != nil: ctx.resolve(src)
               else: ""
    if data.len > 0:
      var html = "<img src=\"" & escapeHtmlText(data) & "\" alt=\"" & escapeHtmlText(alt) & "\""
      if n.attr("width").len > 0: html.add " width=\"" & escapeHtmlText(n.attr("width")) & "\""
      result.add Block(kind: bkGraphic, html: html & ">", cols: w, lines: text)
    elif src.isSvgSrc and ctx.caps.svg == nil:
      let label = if alt.len > 0: alt else: extractFilename(src.split('?')[0])
      result.add linesBlock(@[svgCard(label, "svg add-on not enabled")])
    else:
      result.add linesBlock(text)
  of "svg":
    # The safe SVG subset drawn by the SVG add-on; a card without it.
    let label = svgLabel(n)
    var why = if ctx.caps.svg == nil: "svg add-on not enabled" else: "pictures are off here"
    var data = ""
    if ctx.media and ctx.caps.svg != nil:
      let hint = svgWidthHint(n)
      let maxW = w * max(1, ctx.cellW) - 16
      data = svgDataUri(ctx.caps, svgMarkup(n), (if hint > 0: min(hint, maxW) else: maxW), why)
    let card = @[svgCard(label, why)]
    if data.len > 0:
      result.add Block(kind: bkGraphic, html: "<img src=\"" & data & "\" alt=\"" &
                       escapeHtmlText(label) & "\">", cols: w, lines: card)
    else:
      result.add linesBlock(card)
    result.add blankBlock()
  of "audio", "video":
    # The surface draws the add-on's controls in its place; the card is
    # what a client without the add-on shows.
    let m = mediaRefOf(n)
    result.add Block(kind: bkMedia, media: m,
                     lines: @[@[Seg(text: (if m.kind == mkAudio: "♪ " else: "▶ "),
                                    style: TextStyle(fg: Accent)),
                                Seg(text: mediaFallback(m), style: TextStyle(fg: Muted, italic: true))]])
    result.add blankBlock()
  of "figure":
    if n.hasAttr("data-ah-chart"):
      var spec: JsonNode = nil
      try: spec = parseJson(n.attr("data-ah-chart"))
      except CatchableError: spec = nil
      let svg = if ctx.media: chartSvg(spec, max(160, w * max(1, ctx.cellW) - 16)) else: ""
      if svg.len > 0:
        result.add Block(kind: bkGraphic, html: "<div>" & svg & "</div>", cols: w,
                         lines: chartBlock(spec, w))
      else:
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

proc layoutPage*(doc: FhDocument; form: FhForm; width: int; media = false;
                 resolveImage: ImageResolver = nil; cellW = 10;
                 caps = FastHtmlCapabilities()): seq[Block] =
  ## Lay `doc` out at `width` cells. `form` must be `extractForm(doc)`.
  ## `media`: the page's images and charts as `bkGraphic` blocks (§6.3, the
  ## text-with-cell-graphics mode). `caps`: the add-ons; an `<svg>` is a
  ## picture only through `caps.svg`, else a card, and `<audio>` / `<video>`
  ## are `bkMedia` blocks whichever add-ons there are.
  var ctx = LayoutCtx(form: form, media: media, resolve: resolveImage, cellW: cellW, caps: caps)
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
    of bkGraphic:
      result.add "[graphic " & $b.html.len & " bytes]\n"
    of bkMedia:
      for l in b.lines: result.add lineText(l).strip(leading = false) & "\n"

# ----------------------------------------------------------------------------
# The hybrid layout: page content for the graphics renderer, controls as blocks
# ----------------------------------------------------------------------------
#
# `layoutPageHybrid` splits the page in document order into runs of content
# that holds no form control — each serialized as one HTML fragment for the
# rich graphics renderer (`bkGraphic`) — and the controls themselves, exactly
# as `layoutPage` lays them out (`bkControl`, `bkRadioGroup`, `bkSubmit`), so
# the terminal view keeps its native, interactive widgets between the
# pictures. A subtree with a control in it is descended into; one without is
# serialized whole. The kit's layout classes are translated into what the
# rich renderer draws (`ah-card` a card, `ah-callout` a callout, `ah-row` /
# `ah-compare` / `ah-grid` flex rows), `<figure data-ah-chart>` into an
# inline SVG chart, and an `img` of the page into a PNG data URI through
# `resolveImage`.

type
  HybridCtx = object
    html: string
    refs: seq[(string, string)]
    nextRef: int
    resolve: ImageResolver
    caps: FastHtmlCapabilities

proc escapeHtmlText(s: string): string =
  result = ""
  for ch in s:
    case ch
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': result.add "&quot;"
    else: result.add ch

proc containsControl(n: FhNode; ctx: LayoutCtx): bool =
  ## `n` holds a form control or a media element (each a block of its own).
  if n.kind == fhElement and (ctx.controlOf.hasKey(nodeKey(n)) or n.tag in MediaTags): return true
  for d in n.descendants:
    if d.kind == fhElement and (ctx.controlOf.hasKey(nodeKey(d)) or d.tag in MediaTags): return true
  false

proc chartSvg*(spec: JsonNode; widthPx = 560): string =
  ## The kit's declarative chart (`bar`, `line`, `scatter`) as inline SVG for
  ## the rich renderer: axes, bars or polylines per series, the extremes and
  ## the first and last x labels. "" for an invalid spec.
  if spec == nil or spec.kind != JObject: return ""
  let kind = spec.getOrDefault("type").getStr("line")
  var xs: seq[string] = @[]
  if spec.hasKey("x") and spec["x"].kind == JArray:
    for x in spec["x"]: xs.add(if x.kind == JString: x.str else: $x)
  var series: seq[(string, seq[float])] = @[]
  if spec.hasKey("series") and spec["series"].kind == JArray:
    for sr in spec["series"]:
      if sr.kind != JObject: continue
      var vals: seq[float] = @[]
      if sr.hasKey("values") and sr["values"].kind == JArray:
        for v in sr["values"]:
          vals.add chartValue(v)
      series.add (sr.getOrDefault("name").getStr(""), vals)
  var hi = -Inf
  var lo = Inf
  var n = 0
  for (_, vals) in series:
    n = max(n, vals.len)
    for v in vals:
      if v == v: (hi = max(hi, v); lo = min(lo, v))
  if hi == -Inf or n == 0: return ""
  # Bars start at zero, so it is one of the values.
  lo = min(lo, 0.0)
  if kind == "bar": hi = max(hi, 0.0)
  let span = max(1e-9, hi - lo)
  const palette = ["#5ec4e8", "#e8c35e", "#7ed67e", "#d67ed6", "#e86e6e", "#6e8ee8"]
  let w = max(160, widthPx)
  const h = 180
  const left = 44
  const right = 12
  const top = 12
  const bottom = 26
  let pw = float(w - left - right)
  let ph = float(h - top - bottom)
  proc fy(v: float): int = top + int(round(ph - clamp((v - lo) / span, 0.0, 1.0) * ph))
  proc fmt(v: float): string =
    if v == floor(v) and abs(v) < 1e15: $int(v) else: formatFloat(v, ffDecimal, 2)
  var svg = "<svg width=\"" & $w & "\" height=\"" & $h & "\">"
  svg.add "<line x1=\"" & $left & "\" y1=\"" & $top & "\" x2=\"" & $left & "\" y2=\"" & $(h - bottom) &
          "\" stroke=\"#6b7280\" stroke-width=\"1\"/>"
  svg.add "<line x1=\"" & $left & "\" y1=\"" & $(h - bottom) & "\" x2=\"" & $(w - right) & "\" y2=\"" &
          $(h - bottom) & "\" stroke=\"#6b7280\" stroke-width=\"1\"/>"
  svg.add "<text x=\"2\" y=\"" & $(top + 10) & "\" font-size=\"11\" fill=\"#9ca3af\">" & fmt(hi) & "</text>"
  svg.add "<text x=\"2\" y=\"" & $(h - bottom) & "\" font-size=\"11\" fill=\"#9ca3af\">" & fmt(lo) & "</text>"
  if xs.len > 0:
    svg.add "<text x=\"" & $left & "\" y=\"" & $(h - 6) & "\" font-size=\"11\" fill=\"#9ca3af\">" &
            escapeHtmlText(xs[0]) & "</text>"
    if xs.len > 1:
      svg.add "<text x=\"" & $(w - right - 8 * xs[^1].len) & "\" y=\"" & $(h - 6) &
              "\" font-size=\"11\" fill=\"#9ca3af\">" & escapeHtmlText(xs[^1]) & "</text>"
  if kind == "bar":
    let groupW = pw / float(n)
    let barW = max(2.0, groupW * 0.8 / float(max(1, series.len)))
    for si, (_, vals) in series:
      for i, v in vals:
        if v != v: continue
        let x = float(left) + groupW * float(i) + groupW * 0.1 + barW * float(si)
        let y0 = fy(max(v, 0.0))
        let y1 = fy(min(v, 0.0))
        svg.add "<rect x=\"" & $int(x) & "\" y=\"" & $y0 & "\" width=\"" & $int(max(1.0, barW - 1)) &
                "\" height=\"" & $max(1, y1 - y0) & "\" fill=\"" & palette[si mod palette.len] & "\"/>"
  else:
    let stepX = if n > 1: pw / float(n - 1) else: 0.0
    for si, (_, vals) in series:
      var pts = ""
      for i, v in vals:
        if v != v: continue
        let x = int(float(left) + stepX * float(i))
        if kind == "scatter":
          svg.add "<circle cx=\"" & $x & "\" cy=\"" & $fy(v) & "\" r=\"3\" fill=\"" &
                  palette[si mod palette.len] & "\"/>"
        else:
          pts.add $x & "," & $fy(v) & " "
      if pts.len > 0:
        svg.add "<polyline points=\"" & pts.strip & "\" fill=\"none\" stroke=\"" &
                palette[si mod palette.len] & "\" stroke-width=\"2\"/>"
  svg.add "</svg>"
  svg

const
  KeptAttrs = ["id", "href", "src", "alt", "title", "colspan", "rowspan", "align", "width", "height",
               "data-tone", "viewbox", "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry",
               "points", "d", "fill", "fill-opacity", "stroke", "stroke-width", "stroke-opacity",
               "opacity", "font-size", "font-weight", "text-anchor"]
  TagFor = {"figure": "div", "body": "div", "html": "div", "figcaption": "p", "fieldset": "div", "legend": "p", "label": "span",
            "main": "div", "form": "div", "caption": "p", "q": "span", "abbr": "span",
            "time": "span", "cite": "em"}

proc serializeNode(n: FhNode; ctx: LayoutCtx; hx: var HybridCtx; widthPx: int) =
  ## `n` (holding no control) as rich-renderer HTML, appended to `hx.html`.
  case n.kind
  of fhText:
    hx.html.add escapeHtmlText(n.text)
    return
  of fhElement: discard
  else: return
  if nodeKey(n) in ctx.hidden or n.tag in SkipTags: return
  if n.tag == "label" and n.attr("for").len > 0 and n.attr("for") in ctx.labelFor:
    return              # printed with its control
  if n.tag == "figure" and n.hasAttr("data-ah-chart"):
    var spec: JsonNode = nil
    try: spec = parseJson(n.attr("data-ah-chart"))
    except CatchableError: spec = nil
    let svg = chartSvg(spec, max(160, widthPx - 40))
    hx.html.add "<div>" & (if svg.len > 0: svg else: "<p><em>(chart: invalid spec)</em></p>")
    for c in n.children: serializeNode(c, ctx, hx, widthPx)
    hx.html.add "</div>"
    return
  var tag = n.tag
  for (a, b) in TagFor:
    if tag == a: tag = b
  let cls = n.classes
  var classes: seq[string] = @[]
  var style = n.attr("style")
  var extraAttrs = ""
  if "ah-callout" in cls:
    tag = "blockquote"
    classes.add "rh-callout"
  if "ah-card" in cls: classes.add "rh-card"
  if "ah-row" in cls or "ah-compare" in cls or "ah-grid" in cls or "ah-actions" in cls:
    style = "display: flex; gap: 12px; " & style
  if "ah-error" in cls: style = "color: #f87171; font-weight: 600; " & style
  if "ah-hint" in cls: style = "color: #9ca3af; " & style
  if n.tag == "legend": style = "font-weight: 700; " & style
  if n.tag == "figcaption": style = "color: #9ca3af; font-style: italic; " & style
  for c in cls:
    if not c.startsWith("ah-"): classes.add c
  if n.tag == "a" and "ah-file-ref" in cls:
    let id = "ah-ref-" & $hx.nextRef
    inc hx.nextRef
    hx.refs.add (id, n.attr("href"))
    extraAttrs.add " id=\"" & id & "\""
  if n.tag == "svg":
    let label = svgLabel(n)
    var why = ""
    let hint = svgWidthHint(n)
    let maxW = max(16, widthPx - 40)
    let data = svgDataUri(hx.caps, svgMarkup(n), (if hint > 0: min(hint, maxW) else: maxW), why)
    if data.len > 0:
      hx.html.add "<img src=\"" & data & "\" alt=\"" & escapeHtmlText(label) & "\">"
    else:
      hx.html.add "<p style=\"color: #9ca3af; font-style: italic\">" &
        escapeHtmlText(lineText(svgCard(label, why))) & "</p>"
    return
  if n.tag == "img":
    let src = n.attr("src")
    let data = if src.startsWith("data:image/png;base64,"): src
               elif hx.resolve != nil: hx.resolve(src)
               else: ""
    if data.len == 0 and src.isSvgSrc and hx.caps.svg == nil:
      let alt = n.attr("alt")
      hx.html.add "<p style=\"color: #9ca3af; font-style: italic\">" &
        escapeHtmlText(lineText(svgCard((if alt.len > 0: alt else: extractFilename(src.split('?')[0])),
                                        "svg add-on not enabled"))) & "</p>"
      return
    hx.html.add "<img src=\"" & escapeHtmlText(data) & "\" alt=\"" & escapeHtmlText(n.attr("alt", "image")) & "\""
    if n.attr("width").len > 0: hx.html.add " width=\"" & escapeHtmlText(n.attr("width")) & "\""
    hx.html.add ">"
    return
  hx.html.add "<" & tag
  if classes.len > 0: hx.html.add " class=\"" & escapeHtmlText(classes.join(" ")) & "\""
  if style.len > 0: hx.html.add " style=\"" & escapeHtmlText(style) & "\""
  hx.html.add extraAttrs
  for (k, v) in n.attrs:
    let lk = k.toLowerAscii
    if lk in KeptAttrs and not (lk == "id" and extraAttrs.len > 0):
      hx.html.add " " & lk & "=\"" & escapeHtmlText(v) & "\""
  hx.html.add ">"
  if n.tag notin VoidElements:
    for c in n.children: serializeNode(c, ctx, hx, widthPx)
    hx.html.add "</" & tag & ">"

proc flushGraphic(hx: var HybridCtx; result: var seq[Block]) =
  if hx.html.strip.len > 0:
    result.add Block(kind: bkGraphic, html: hx.html, refs: hx.refs)
  hx.html = ""
  hx.refs = @[]

proc hybridNode(n: FhNode; ctx: var LayoutCtx; hx: var HybridCtx; widthPx: int;
                result: var seq[Block]; depth: int) =
  if depth > 64: return
  case n.kind
  of fhText:
    serializeNode(n, ctx, hx, widthPx)
    return
  of fhElement, fhDocument: discard
  else: return
  if n.kind == fhElement and (nodeKey(n) in ctx.hidden or n.tag in SkipTags): return
  if n.kind == fhElement and not containsControl(n, ctx):
    serializeNode(n, ctx, hx, widthPx)
    return
  if n.kind == fhElement and n.tag in ControlTags:
    flushGraphic(hx, result)
    for b in controlBlocks(n, ctx): result.add b
    return
  if n.kind == fhElement and n.tag in MediaTags:
    flushGraphic(hx, result)
    for b in layoutNode(n, 80, TextStyle(), ctx, depth): result.add b
    return
  if n.kind == fhElement and n.tag == "label":
    if n.attr("for").len > 0 and n.attr("for") in ctx.labelFor:
      return            # printed with its control
    flushGraphic(hx, result)
    for d in n.descendants:
      if d.kind == fhElement and d.tag in ControlTags:
        for b in controlBlocks(d, ctx): result.add b
    return
  for c in n.children: hybridNode(c, ctx, hx, widthPx, result, depth + 1)

proc pageCss*(doc: FhDocument): string =
  ## The page's own style sheets, concatenated.
  for n in doc.root.descendants:
    if n.isElement("style"): result.add n.textContent & "\n"

proc layoutPageHybrid*(doc: FhDocument; form: FhForm; widthPx: int;
                       resolveImage: ImageResolver = nil;
                       caps = FastHtmlCapabilities()): seq[Block] =
  ## The page as `bkGraphic` fragments (laid out for `widthPx` pixels) and
  ## control blocks, in document order. `form` must be `extractForm(doc)`.
  var ctx = LayoutCtx(form: form, caps: caps)
  for c in form.controls:
    ctx.controlOf[nodeKey(c.node)] = c.index
    let id = c.node.attr("id")
    if id.len > 0: ctx.labelFor.incl id
  computeAuthorStyles(doc, ctx)
  var hx = HybridCtx(resolve: resolveImage, caps: caps)
  if doc.body != nil:
    hybridNode(doc.body, ctx, hx, widthPx, result, 0)
  flushGraphic(hx, result)
