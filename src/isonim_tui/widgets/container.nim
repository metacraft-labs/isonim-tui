## widgets/container.nim — Tier-1a `Container` widget.
##
## Port of the `Container` behaviour from `textual/widget.py`. A
## `Container` is the parent of arbitrary child widgets. It supports
## an optional border, an optional viewport-bounded scroll region, and
## (later, in M14) layout-mode switching between vertical / horizontal
## / grid.
##
## *Border + scrolling*: same machinery as `Static`, factored through
## the `borders` module. The container's children are arbitrary
## widget nodes (or raw `TerminalNode`s); the widget builds a
## bordered "frame" around the user content by inserting top / bottom
## border rows and prefix-/suffix-stamping the per-child rows with the
## vertical-edge glyph.
##
## Charter §1: value types in the public API (the children list is
## `seq[TerminalNode]` so adding/removing is a value-copy update); the
## widget itself is a `ref` so callers can mutate its state.

import std/[strutils, tables]
import ../renderer
import ../events
import ../css/properties
import ../layout/grid
import ../layout/terminal_layout
import ./borders

type
  ContainerLayout* = enum
    clVertical
    clHorizontal
    clGrid

  ContainerWidget* = ref object
    renderer*: TerminalRenderer
    node*: TerminalNode
    childWidgets*: seq[TerminalNode]   ## User content rows.
    childSpans*: seq[GridChildProps]   ## Per-child grid spans (parallel
                                       ## to `childWidgets`). Each entry
                                       ## defaults to (1, 1).
    border*: BorderStyle
    borderColor*: string
    layout*: ContainerLayout
    width*: int                        ## Inner width in cells.
    viewportHeight*: int               ## How many rows the viewport
                                       ## shows. Total content can
                                       ## exceed this; the rest is
                                       ## reachable by scrolling.
    scrollY*: int
    scrollable*: bool
    gridProps*: GridProps              ## Grid configuration, valid when
                                       ## `layout == clGrid`. Default
                                       ## `(cols=1, rows=0)` with a
                                       ## single 1fr column.
    gridPlacements*: seq[GridPlacement]  ## Last-computed placement.
    gridRects*: seq[CellRect]            ## Last-computed cell rects.

# Forward declarations so the keydown closure installed in
# `newContainer` can reference `pageDown` / `pageUp` ahead of their
# definitions further down. Closures resolve identifiers lazily so
# only the type needs to be in scope at the closure-construction
# call-site.
proc pageDown*(c: ContainerWidget)
proc pageUp*(c: ContainerWidget)
proc renderTree*(c: ContainerWidget)

# ----------------------------------------------------------------------------
# Tree builder
# ----------------------------------------------------------------------------

proc clearTreeChildren(r: TerminalRenderer; node: TerminalNode) =
  while node.children.len > 0:
    let c = node.children[0]
    r.removeChild(node, c)

proc emitTextRow(r: TerminalRenderer; parent: TerminalNode;
                 text: string; color: string) =
  let box = r.createElement("div")
  if color.len > 0:
    r.setStyle(box, "color", color)
  r.appendChild(box, r.createTextNode(text))
  r.appendChild(parent, box)

proc childText(child: TerminalNode): string =
  ## Extract the visible text of `child`. Falls back to `textContent`
  ## (concatenation across sub-text nodes) so any widget that emits
  ## one text payload per child contributes its content. This keeps
  ## the M11 viewport renderer simple — every Tier-1a child whose own
  ## tree boils down to one logical row works without further
  ## annotation.
  textContent(child)

proc childRows(child: TerminalNode): seq[string] =
  ## Extract the per-row text of `child`. Tier-1 widgets in this repo
  ## emit one row of cells per direct child (a wrapper `<div>` whose
  ## subtree contains a single text node). When that's the case we
  ## return one entry per row, preserving the visual stack. Otherwise
  ## we fall back to a single-row payload via `textContent`.
  result = @[]
  if child == nil: return
  if child.children.len > 0:
    var rows: seq[string] = @[]
    for sub in child.children:
      if sub.kind == tnkText:
        # A leaf text node directly under the widget root — one row.
        rows.add sub.text
      else:
        # A wrapper box / button — its subtree concatenates to one row.
        rows.add textContent(sub)
    if rows.len > 0:
      return rows
  # Fall back: single row from the concatenated content.
  return @[textContent(child)]

proc childRowStyles(child: TerminalNode): seq[Table[string, string]] =
  ## The style each row of `child` sets on itself, parallel to
  ## `childRows(child)`: a row wrapper's own inline styles (a widget's
  ## cursor row in reverse video, say), or an empty table for a row that
  ## sets none. Styles on nodes nested inside a row are not carried.
  result = @[]
  if child == nil: return
  if child.children.len > 0:
    for sub in child.children:
      if sub.kind == tnkText:
        result.add initTable[string, string]()
      else:
        result.add sub.styles
    return
  result.add initTable[string, string]()

proc emitSlotRow(r: TerminalRenderer; parent: TerminalNode;
                 slots: openArray[(string, Table[string, string])];
                 color: string) =
  ## Emit one row built from `slots`, each a text segment and the style
  ## it is painted in. The row wrapper carries `color` (the border colour)
  ## as `emitTextRow` does; each segment's own style overrides it, so the
  ## compositor paints every segment at adjacent columns of the one row.
  let box = r.createElement("div")
  if color.len > 0:
    r.setStyle(box, "color", color)
  for (text, styles) in slots:
    let seg = r.createTextNode(text)
    for prop, value in styles:
      r.setStyle(seg, prop, value)
    r.appendChild(box, seg)
  r.appendChild(parent, box)

proc renderVertical(c: ContainerWidget) =
  ## Real vertical stack — children are stacked top-to-bottom within
  ## the inner viewport height. Each child contributes its full row
  ## sequence (top border + body + bottom border for a bordered
  ## Static, multi-row Buttons, Tabs + body, etc.) rather than only
  ## row 0. Mirrors the renderHorizontal fix that landed in the M23
  ## Batch-3 commit: `childRows()` (not concatenated `childText`) is
  ## the source of per-row content; we walk each child's row sequence
  ## and project row N of child i into the (cumulative-offset + N)th
  ## viewport row.
  ##
  ## Heights: a child that carries a `data-cell-height` attribute is
  ## honoured at exactly that many rows; otherwise the child's
  ## intrinsic `childRows().len` determines the slot height. If the
  ## sum of slot heights exceeds `viewportHeight`, we clip from the
  ## bottom (Textual's behaviour for an overflowing vertical layout
  ## is clip + scrollbar; the scrollbar lands in M14, this fix lays
  ## the clip half).
  ##
  ## Scrolling: `scrollY` is the index of the *first visible child*
  ## (the established M11 contract — see `test_container_scroll_keyboard`).
  ## Children before `scrollY` are skipped entirely; remaining
  ## children stack until the inner viewport fills.
  let r = c.renderer
  let glyphs = bordersGlyphs(c.border)
  let useBorder = c.border != bsNone
  let n = c.childWidgets.len

  # Pre-extract each child's per-row text and per-child slot height.
  var rowsOf = newSeq[seq[string]](n)
  var heightOf = newSeq[int](n)
  for i, child in c.childWidgets:
    rowsOf[i] = childRows(child)
    var declared = 0
    if child != nil and child.attributes.hasKey("data-cell-height"):
      try:
        declared = parseInt(child.attributes["data-cell-height"])
      except ValueError:
        declared = 0
    if declared > 0:
      heightOf[i] = declared
    else:
      heightOf[i] = max(1, rowsOf[i].len)

  if useBorder:
    emitTextRow(r, c.node, topBorderRow(glyphs, c.width), c.borderColor)

  # Walk children from `scrollY` and stack their rows into the
  # viewport. We materialise the visible body into a flat seq[string]
  # of length `viewportHeight`; this keeps the border-stamping path
  # uniform with the no-border case.
  var body = newSeq[string](c.viewportHeight)
  for i in 0 ..< c.viewportHeight:
    body[i] = spaces(c.width)
  var cursor = 0
  var i = c.scrollY
  while i < n and cursor < c.viewportHeight:
    let h = heightOf[i]
    for r2 in 0 ..< h:
      if cursor >= c.viewportHeight: break
      let raw =
        if r2 < rowsOf[i].len: rowsOf[i][r2]
        else: ""
      body[cursor] = padOrTruncate(raw, c.width)
      inc cursor
    inc i

  for r2 in 0 ..< c.viewportHeight:
    if useBorder:
      emitTextRow(r, c.node,
                  glyphs.left & body[r2] & glyphs.right, c.borderColor)
    else:
      emitTextRow(r, c.node, body[r2], "")

  if useBorder:
    emitTextRow(r, c.node, bottomBorderRow(glyphs, c.width), c.borderColor)

proc renderHorizontal(c: ContainerWidget) =
  ## Real horizontal stack — children are placed left-to-right within
  ## the inner width. Each child gets its own segment, sized either to
  ## its declared cell-width (via `data-cell-width` attribute) or, if
  ## absent, the natural display width of the *first* row of its text
  ## payload (so multi-row widgets like `Button` and `Static` with a
  ## border don't bleed past their own slot). Any remaining cells go
  ## to children that didn't declare a width.
  ##
  ## Per-viewport-row painting walks each child's row sequence (one
  ## entry per direct sub-node, mirroring how widgets emit one
  ## wrapper per visual row) and projects row N of each child into
  ## row N of the container — padded with spaces past the child's
  ## intrinsic height. This fixes the long-standing M11/M23 gap where
  ## `clHorizontal` silently fell through to the vertical render path.
  let r = c.renderer
  let glyphs = bordersGlyphs(c.border)
  let useBorder = c.border != bsNone
  let n = c.childWidgets.len

  # Pre-extract each child's per-row text. We use the row count to
  # paint, and the maximum row 0 / row N width as the natural width.
  var rowsOf = newSeq[seq[string]](n)
  var stylesOf = newSeq[seq[Table[string, string]]](n)
  for i, child in c.childWidgets:
    rowsOf[i] = childRows(child)
    stylesOf[i] = childRowStyles(child)

  # Distribute width across children. If a child carries a
  # `data-cell-width` attribute (set by widgets like Static / Label),
  # honour it; otherwise pick the maximum cell-width across the
  # child's rows. That keeps multi-row widgets (e.g. bordered
  # buttons) from over-committing the slot width to a tall stack.
  var widths = newSeq[int](n)
  if n > 0:
    var declared = newSeq[int](n)
    var declaredTotal = 0
    var elastic = 0
    for i, child in c.childWidgets:
      let attr =
        if child != nil and child.attributes.hasKey("data-cell-width"):
          child.attributes["data-cell-width"]
        else: ""
      if attr.len > 0:
        try:
          let w = parseInt(attr)
          if w > 0:
            declared[i] = w
            declaredTotal += w
            continue
        except ValueError:
          discard
      # Fall back: max cell-width across rows.
      var nat = 0
      for r2 in rowsOf[i]:
        let cw = cellWidth(r2)
        if cw > nat: nat = cw
      if nat > 0:
        declared[i] = nat
        declaredTotal += nat
      else:
        declared[i] = 0
        inc elastic
    let slack = max(0, c.width - declaredTotal)
    if elastic > 0:
      let share = max(1, slack div elastic)
      for i in 0 ..< n:
        if declared[i] == 0:
          widths[i] = share
        else:
          widths[i] = declared[i]
    else:
      for i in 0 ..< n:
        widths[i] = declared[i]
    # If the per-child sum exceeds the inner width, scale each slot
    # down proportionally (preserving order) so the row never spills
    # past the container border. Otherwise hand any leftover slack to
    # the last child so the row sums exactly.
    var used = 0
    for w in widths: used += w
    if used > c.width and used > 0:
      var scaled = newSeq[int](n)
      var sum2 = 0
      for i in 0 ..< n:
        scaled[i] = (widths[i] * c.width) div used
        sum2 += scaled[i]
      if n > 0 and sum2 < c.width:
        scaled[^1] += (c.width - sum2)
      widths = scaled
    elif used < c.width and n > 0 and elastic == 0:
      widths[^1] += (c.width - used)

  if useBorder:
    emitTextRow(r, c.node, topBorderRow(glyphs, c.width), c.borderColor)
  for row in 0 ..< c.viewportHeight:
    var body = ""
    var slots: seq[(string, Table[string, string])] = @[]
    var anyStyled = false
    for i in 0 ..< n:
      let raw =
        if row < rowsOf[i].len: rowsOf[i][row]
        else: ""
      let slot = padOrTruncate(raw, widths[i])
      body.add(slot)
      let styles =
        if row < stylesOf[i].len: stylesOf[i][row]
        else: initTable[string, string]()
      if styles.len > 0: anyStyled = true
      slots.add (slot, styles)
    # Final safety pad / truncate to the inner width.
    let bodyWidth = cellWidth(body)
    if bodyWidth < c.width:
      let pad = spaces(c.width - bodyWidth)
      body.add(pad)
      slots.add (pad, initTable[string, string]())
    elif bodyWidth > c.width:
      body = padOrTruncate(body, c.width)
      # The slots no longer line up with the truncated row: paint it in
      # one style rather than misplace a slot's.
      anyStyled = false
    if anyStyled:
      # A child styled this row: keep each slot's style on its own
      # columns. Rows no child styles take the single-text path below,
      # so their tree is the same as before styles were carried.
      if useBorder:
        slots.insert((glyphs.left, initTable[string, string]()), 0)
        slots.add (glyphs.right, initTable[string, string]())
      emitSlotRow(r, c.node, slots, c.borderColor)
    elif useBorder:
      emitTextRow(r, c.node,
                  glyphs.left & body & glyphs.right, c.borderColor)
    else:
      emitTextRow(r, c.node, body, "")
  if useBorder:
    emitTextRow(r, c.node, bottomBorderRow(glyphs, c.width), c.borderColor)

proc naturalSizeOfChild(child: TerminalNode): NaturalSize =
  ## Measure a grid child's intrinsic content size. The width is the
  ## widest row of its content (mirroring the natural-width rule the
  ## horizontal layout already uses) and the height is the row count.
  ## Honours an explicit `data-cell-width` / `data-cell-height`
  ## annotation when present — widgets like `Static` and `Label` set
  ## those to expose their declared metrics, so the grid sizer respects
  ## a child's authored width even when its rendered text is shorter.
  if child == nil: return NaturalSize(width: 0, height: 0)
  var w = 0
  var h = 0
  if child.attributes.hasKey("data-cell-width"):
    try: w = max(0, parseInt(child.attributes["data-cell-width"]))
    except ValueError: w = 0
  if child.attributes.hasKey("data-cell-height"):
    try: h = max(0, parseInt(child.attributes["data-cell-height"]))
    except ValueError: h = 0
  if w > 0 and h > 0:
    return NaturalSize(width: w, height: h)
  let rows = childRows(child)
  if h <= 0:
    h = max(1, rows.len)
  if w <= 0:
    var widest = 0
    for r in rows:
      let cw = cellWidth(r)
      if cw > widest: widest = cw
    w = widest
  NaturalSize(width: w, height: h)

proc computeGridLayout*(c: ContainerWidget) =
  ## Re-run the grid resolver for the current children + grid props.
  ## Stores the placement and resolved cell rects on the widget so
  ## downstream consumers (renderer, layout queries) see consistent
  ## metrics. Auto tracks size to the natural extent of their children
  ## (the M5 closure of the grid `auto`-track intrinsic-measurement
  ## deferral).
  c.childSpans.setLen(c.childWidgets.len)
  for i in 0 ..< c.childWidgets.len:
    if c.childSpans[i].colSpan == 0: c.childSpans[i].colSpan = 1
    if c.childSpans[i].rowSpan == 0: c.childSpans[i].rowSpan = 1
  c.gridPlacements = placeChildren(c.gridProps, c.childSpans)
  var naturals = newSeq[NaturalSize](c.childWidgets.len)
  for i, child in c.childWidgets:
    naturals[i] = naturalSizeOfChild(child)
  c.gridRects = resolveCssGrid(c.gridProps, c.gridPlacements,
                               c.width, c.viewportHeight, naturals)

proc renderGrid(c: ContainerWidget) =
  ## Render a `clGrid` container. Uses `computeGridLayout` to position
  ## each child in cell coordinates, then paints each row by walking
  ## the placements and emitting the text payload of any child that
  ## contains the current row.
  let r = c.renderer
  let glyphs = bordersGlyphs(c.border)
  let useBorder = c.border != bsNone
  computeGridLayout(c)

  if useBorder:
    emitTextRow(r, c.node, topBorderRow(glyphs, c.width), c.borderColor)

  # Build a 2D buffer of spaces, then stamp each child's text into it
  # at its placed column. We render only viewportHeight rows; if grid
  # output exceeds it, the rest is clipped (matches Textual's clip
  # rule for a grid in a fixed-height container).
  var rowsBuf = newSeq[string](c.viewportHeight)
  for r2 in 0 ..< c.viewportHeight:
    rowsBuf[r2] = spaces(c.width)

  for i, rect in c.gridRects:
    if i >= c.childWidgets.len: continue
    let child = c.childWidgets[i]
    if rect.row < 0 or rect.row >= c.viewportHeight: continue
    let raw = childText(child)
    let payload = padOrTruncate(raw, max(0, rect.width))
    # Splice payload into rowsBuf[rect.row] starting at column rect.col.
    let line = rowsBuf[rect.row]
    let startCol = max(0, rect.col)
    let endCol = min(c.width, startCol + cellWidth(payload))
    if endCol <= startCol:
      continue
    var newLine = line[0 ..< startCol]
    newLine.add(payload)
    if endCol < c.width:
      newLine.add(line[endCol ..< line.len])
    # Truncate if we accidentally over-ran.
    if cellWidth(newLine) > c.width:
      newLine = padOrTruncate(newLine, c.width)
    rowsBuf[rect.row] = newLine

  for r2 in 0 ..< c.viewportHeight:
    let body =
      if cellWidth(rowsBuf[r2]) < c.width:
        rowsBuf[r2] & spaces(c.width - cellWidth(rowsBuf[r2]))
      else:
        rowsBuf[r2]
    if useBorder:
      emitTextRow(r, c.node,
                  glyphs.left & body & glyphs.right, c.borderColor)
    else:
      emitTextRow(r, c.node, body, "")

  if useBorder:
    emitTextRow(r, c.node, bottomBorderRow(glyphs, c.width), c.borderColor)

proc renderTree*(c: ContainerWidget) =
  clearTreeChildren(c.renderer, c.node)
  case c.layout
  of clVertical:
    renderVertical(c)
  of clHorizontal:
    # M23 Batch-3: `clHorizontal` now dispatches to the real
    # left-to-right stacking path landed by the M5-grid pass. The
    # earlier vertical fall-through has been retired; the M23 batch-1
    # / batch-2 goldens that exercised horizontal containers were
    # re-recorded against the new layout in the same change-set.
    renderHorizontal(c)
  of clGrid:
    renderGrid(c)

# ----------------------------------------------------------------------------
# Construction
# ----------------------------------------------------------------------------

proc newContainer*(renderer: TerminalRenderer;
                   width, viewportHeight: int;
                   border: BorderStyle = bsNone;
                   borderColor: string = "";
                   layout: ContainerLayout = clVertical;
                   scrollable: bool = false): ContainerWidget =
  let node = renderer.createElement("div")
  renderer.setAttribute(node, "data-widget", "container")
  if scrollable:
    renderer.setAttribute(node, "data-scrollable", "true")
  let c = ContainerWidget(
    renderer: renderer, node: node,
    childWidgets: @[],
    childSpans: @[],
    border: border, borderColor: borderColor,
    layout: layout, width: width,
    viewportHeight: viewportHeight,
    scrollY: 0, scrollable: scrollable,
    gridProps: GridProps(
      size: GridSize(cols: 1, rows: 0),
      columns: @[], rows: @[],
      gutter: GridGutter(horizontal: 0, vertical: 0)),
    gridPlacements: @[],
    gridRects: @[])
  c.renderTree()
  if scrollable:
    renderer.addEventListener(node, "keydown", proc(ev: TerminalEvent) =
      if ev.kind != ekKey: return
      case ev.key.key
      of "pagedown", "pageDown", "PageDown": c.pageDown()
      of "pageup", "pageUp", "PageUp": c.pageUp()
      else: discard)
  c

proc append*(c: ContainerWidget; child: TerminalNode) =
  ## Add a child widget node. Triggers a re-render.
  c.childWidgets.add child
  c.childSpans.add GridChildProps(colSpan: 1, rowSpan: 1)
  c.renderTree()

proc appendAll*(c: ContainerWidget; children: openArray[TerminalNode]) =
  ## Bulk add — only one re-render at the end.
  for child in children:
    c.childWidgets.add child
    c.childSpans.add GridChildProps(colSpan: 1, rowSpan: 1)
  c.renderTree()

# ----------------------------------------------------------------------------
# Scrolling
# ----------------------------------------------------------------------------

proc pageDown*(c: ContainerWidget) =
  if not c.scrollable: return
  let step = max(1, c.viewportHeight - 1)
  let maxOffset = max(0, c.childWidgets.len - c.viewportHeight)
  c.scrollY = min(c.scrollY + step, maxOffset)
  c.renderTree()

proc pageUp*(c: ContainerWidget) =
  if not c.scrollable: return
  let step = max(1, c.viewportHeight - 1)
  c.scrollY = max(0, c.scrollY - step)
  c.renderTree()

proc scrollTo*(c: ContainerWidget; line: int) =
  let maxOffset = max(0, c.childWidgets.len - c.viewportHeight)
  c.scrollY = max(0, min(line, maxOffset))
  c.renderTree()

proc id*(c: ContainerWidget): int {.inline.} = c.node.id

proc setLayout*(c: ContainerWidget; layout: ContainerLayout) =
  ## Switch the container's layout mode. After the M5-grid pass landed,
  ## both horizontal and grid actually render — `clHorizontal` lays
  ## children left-to-right and `clGrid` runs the CSS-driven grid
  ## resolver. The render path picks the right one in `renderTree`.
  c.layout = layout
  case layout
  of clVertical: c.renderer.setStyle(c.node, "layout", "vertical")
  of clHorizontal: c.renderer.setStyle(c.node, "layout", "horizontal")
  of clGrid: c.renderer.setStyle(c.node, "layout", "grid")
  c.renderTree()

proc setGridProps*(c: ContainerWidget; props: GridProps) =
  ## Update the container's grid configuration. Call this after
  ## switching to `clGrid` and providing the cascade-resolved
  ## `grid-size` / `grid-rows` / `grid-columns` / `grid-gutter`. The
  ## widget re-renders.
  c.gridProps = props
  c.renderTree()

proc setChildSpan*(c: ContainerWidget; index: int;
                   colSpan: int = 1; rowSpan: int = 1) =
  ## Set the per-child grid spans (used by `clGrid`). Index is the
  ## position in `childWidgets`; defaults are 1x1.
  c.childSpans.setLen(c.childWidgets.len)
  if index < 0 or index >= c.childSpans.len: return
  c.childSpans[index] = GridChildProps(
    colSpan: max(1, colSpan), rowSpan: max(1, rowSpan))
  if c.layout == clGrid:
    c.renderTree()
