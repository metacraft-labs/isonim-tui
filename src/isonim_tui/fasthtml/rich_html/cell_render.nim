## rich_html/cell_render.nim — a raster drawn with Unicode block glyphs.
##
## `renderCells` turns an `RgbaImage` into a grid of cells at one of the cell
## tiers (half blocks, quadrants, sextants, octants, braille, ASCII): for each
## cell it samples the sub-cells, picks the glyph mask and the two colours
## (foreground, background) that minimise the error in Oklab, optionally with
## error diffusion. `emit.emitCellGrid` turns the grid into bytes.
##
## Provenance: ported from Metacraft Labs' CodeTracer rich HTML renderer and
## terminal graphics modules, relicensed by Metacraft Labs under this
## repository's MIT license (2026-12-17).

import std/[math, unicode]

import ./tiers
import ./raster
import ./oklab
import ./aspect

type
  RenderedCell* = object
    ## One terminal cell of a rendered image.
    glyph*: string   ## exactly one grapheme, UTF-8
    fg*: Rgb
    bg*: Rgb
    errorSq*: float

  DitherMode* = enum
    ## Whether a cell rendering diffuses its quantisation error. See the
    ## module header.
    dmNone = "none"
    dmDiffusion = "diffusion"

  CellGrid* = object
    cols*: int
    rows*: int
    cells*: seq[RenderedCell]    ## row-major, `cols * rows` long
    tier*: ImageTier
    fit*: CellFit
    candidatesEvaluated*: int
    dither*: DitherMode
      ## The dithering this grid was rendered with, so a test reads it off the
      ## model rather than inferring it from the glyphs.

  CellRenderError* = object of CatchableError

const
  DefaultAsciiRamp* = " .:-=+*#%@"

  QuadrantGlyphs: array[16, string] = [
    " ",        # 0b0000
    "▘",   # 0b0001 TL          ▘
    "▝",   # 0b0010 TR          ▝
    "▀",   # 0b0011 TL+TR       ▀
    "▖",   # 0b0100 BL          ▖
    "▌",   # 0b0101 TL+BL       ▌
    "▞",   # 0b0110 TR+BL       ▞
    "▛",   # 0b0111 TL+TR+BL    ▛
    "▗",   # 0b1000 BR          ▗
    "▚",   # 0b1001 TL+BR       ▚
    "▐",   # 0b1010 TR+BR       ▐
    "▜",   # 0b1011 TL+TR+BR    ▜
    "▄",   # 0b1100 BL+BR       ▄
    "▙",   # 0b1101 TL+BL+BR    ▙
    "▟",   # 0b1110 TR+BL+BR    ▟
    "█"]   # 0b1111 all         █
    ## Bit `i` is sub-cell `(row i div 2, col i mod 2)` — the same row-major
    ## order `renderCells` samples in, so the table and the sampler cannot
    ## disagree about which corner bit 1 means.

  HalfBlockGlyphs: array[4, string] = [" ", "▀", "▄", "█"]
    ## Bit 0 is the top sample, bit 1 the bottom.

  BrailleDotBits: array[8, int] = [0x01, 0x08, 0x02, 0x10,
                                   0x04, 0x20, 0x40, 0x80]
    ## Index `i` is sub-cell `(row i div 2, col i mod 2)`; the value is the bit
    ## U+2800's encoding gives that dot. Braille numbers its dots 1-3 down the
    ## left column, 4-6 down the right, then 7 and 8 as the bottom row, which is
    ## NOT row-major — this array is the whole of that permutation and it is a
    ## table rather than arithmetic so it can be read against the standard.

func sextantGlyph(mask: int): string =
  ## U+1FB00-U+1FB3B, the Unicode 13 "BLOCK SEXTANT" run.
  ##
  ## The run covers the 60 masks that do NOT already have a legacy spelling:
  ## the empty cell (0), the two full columns (`0b010101` left, `0b101010`
  ## right) and the full cell (63) are U+0020, U+258C, U+2590 and U+2588. Every
  ## other mask is U+1FB00 plus its index with those four removed — which is
  ## the mapping the block's own chart states, and the arithmetic below is that
  ## sentence.
  if mask == 0: return " "
  if mask == 0b010101: return "▌"
  if mask == 0b101010: return "▐"
  if mask == 0b111111: return "█"
  var index = mask
  if mask > 0b101010: dec index
  if mask > 0b010101: dec index
  $Rune(0x1FB00 + index - 1)

func brailleGlyph(mask: int): string =
  var bits = 0
  for i in 0 ..< 8:
    if (mask and (1 shl i)) != 0:
      bits = bits or BrailleDotBits[i]
  $Rune(0x2800 + bits)

const
  OctantLegacyGlyphs: array[26, (int, string)] = [
    (0b00000000, " "),          # U+0020 SPACE
    (0b00000001, "\u{1CEA8}"),  # LEFT HALF UPPER ONE QUARTER BLOCK
    (0b00000010, "\u{1CEAB}"),  # RIGHT HALF UPPER ONE QUARTER BLOCK
    (0b00000011, "\u{1FB82}"),  # UPPER ONE QUARTER BLOCK
    (0b00000101, "▘"),     # U+2598 QUADRANT UPPER LEFT
    (0b00001010, "▝"),     # U+259D QUADRANT UPPER RIGHT
    (0b00001111, "▀"),     # U+2580 UPPER HALF BLOCK
    (0b00010100, "\u{1FBE6}"),  # MIDDLE LEFT ONE QUARTER BLOCK
    (0b00101000, "\u{1FBE7}"),  # MIDDLE RIGHT ONE QUARTER BLOCK
    (0b00111111, "\u{1FB85}"),  # UPPER THREE QUARTERS BLOCK
    (0b01000000, "\u{1CEA3}"),  # LEFT HALF LOWER ONE QUARTER BLOCK
    (0b01010000, "▖"),     # U+2596 QUADRANT LOWER LEFT
    (0b01010101, "▌"),     # U+258C LEFT HALF BLOCK
    (0b01011010, "▞"),     # U+259E QUADRANT UPPER RIGHT AND LOWER LEFT
    (0b01011111, "▛"),     # U+259B QUADRANT UPPER LEFT, UPPER RIGHT, LOWER LEFT
    (0b10000000, "\u{1CEA0}"),  # RIGHT HALF LOWER ONE QUARTER BLOCK
    (0b10100000, "▗"),     # U+2597 QUADRANT LOWER RIGHT
    (0b10100101, "▚"),     # U+259A QUADRANT UPPER LEFT AND LOWER RIGHT
    (0b10101010, "▐"),     # U+2590 RIGHT HALF BLOCK
    (0b10101111, "▜"),     # U+259C QUADRANT UPPER LEFT, UPPER RIGHT, LOWER RIGHT
    (0b11000000, "▂"),     # U+2582 LOWER ONE QUARTER BLOCK
    (0b11110000, "▄"),     # U+2584 LOWER HALF BLOCK
    (0b11110101, "▙"),     # U+2599 QUADRANT UPPER LEFT, LOWER LEFT, LOWER RIGHT
    (0b11111010, "▟"),     # U+259F QUADRANT UPPER RIGHT, LOWER LEFT, LOWER RIGHT
    (0b11111100, "▆"),     # U+2586 LOWER THREE QUARTERS BLOCK
    (0b11111111, "█")]     # U+2588 FULL BLOCK
    ## The 26 masks U+1CD00's run SKIPS, with the character Unicode 16 gives
    ## each instead. Bit `i` is octant `i + 1` in Unicode's numbering — 1 2 /
    ## 3 4 / 5 6 / 7 8, row-major — which is also `renderCells`' sampling order
    ## (`(row i div 2, col i mod 2)`), so no permutation sits between them.

func octantGlyph(mask: int): string =
  ## U+1CD00-U+1CDE5, the Unicode 16 `BLOCK OCTANT` run, or the legacy
  ## spelling of one of the 26 masks the run skips.
  ##
  ## The run is in increasing mask order, so a mask that is not legacy is
  ## U+1CD00 plus the number of non-legacy masks below it — the sextant run's
  ## arithmetic with a table of 26 skips instead of four.
  var skipped = 0
  for (legacyMask, glyph) in OctantLegacyGlyphs:
    if legacyMask == mask:
      return glyph
    if legacyMask < mask:
      inc skipped
  $Rune(0x1CD00 + mask - skipped)

func glyphFor*(tier: ImageTier; mask: int): string =
  ## The glyph a sub-cell mask draws at a tier.
  ##
  ## RAISES for the two tiers that have no mask table: tier 0 and ASCII.
  case tier
  of itHalfBlock: HalfBlockGlyphs[mask]
  of itQuadrant: QuadrantGlyphs[mask]
  of itSextant: sextantGlyph(mask)
  of itBraille: brailleGlyph(mask)
  of itOctant: octantGlyph(mask)
  of itProtocol:
    raise newException(CellRenderError,
      "image tier 'protocol' is a graphics-protocol emission, not a cell " &
      "rendering; call terminal_graphics/emit.emitProtocolImage instead")
  of itAscii:
    raise newException(CellRenderError,
      "image tier 'ascii' selects its glyph from a luminance ramp, not from " &
      "a sub-cell mask")

func asciiGlyph*(ramp: string; lum: float): string =
  if ramp.len == 0:
    return " "
  let index = clamp(int(floor(lum * float(ramp.len))), 0, ramp.len - 1)
  $ramp[index]

type
  CellSamples = object
    rgbs: seq[Rgb]
    labs: seq[Oklab]

func sourceRectOfSubCell*(sourceWidth, sourceHeight: int; fit: CellFit;
                          tier: ImageTier; gx, gy: int): PixelRect =
  ## The SOURCE-PIXEL rectangle one SUB-CELL covers, where `(gx, gy)` indexes
  ## the SUB-CELL grid — `fit.cols * subCell(tier).cols` wide by
  ## `fit.rows * subCell(tier).rows` tall.
  ##
  ## Computed from the SUB-CELL grid rather than from the cell grid, so the
  ## division happens once and the last cell's overhang is the clamp in
  ## `raster.pixelAt` rather than a rounding that would drop a column of
  ## pixels.
  let geom = subCell(tier)
  let subCols = max(1, fit.cols * geom.cols)
  let subRows = max(1, fit.rows * geom.rows)
  let x0 = gx * sourceWidth div subCols
  let x1 = max(x0 + 1, (gx + 1) * sourceWidth div subCols)
  let y0 = gy * sourceHeight div subRows
  let y1 = max(y0 + 1, (gy + 1) * sourceHeight div subRows)
  PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)

type
  DiffusionField = object
    ## The error pushed onto each SUB-CELL sample by its decided neighbours,
    ## in sRGB units per channel (luminance in `r` at the ASCII tier). Empty
    ## when the rendering does not dither.
    subCols, subRows: int
    err: seq[array[3, float]]

func initDiffusion(fit: CellFit; tier: ImageTier;
                   dither: DitherMode): DiffusionField =
  if dither == dmNone:
    return DiffusionField()
  let geom = subCell(tier)
  result.subCols = fit.cols * geom.cols
  result.subRows = fit.rows * geom.rows
  result.err = newSeq[array[3, float]](result.subCols * result.subRows)

func active(d: DiffusionField): bool = d.err.len > 0

func push(d: var DiffusionField; tier: ImageTier; gx, gy, col, row: int;
          residual: array[3, float]) =
  ## Floyd–Steinberg's four shares of one sample's residual, onto the samples
  ## that belong to cells not decided yet.
  let geom = subCell(tier)
  const shares = [(1, 0, 7.0 / 16.0), (-1, 1, 3.0 / 16.0),
                  (0, 1, 5.0 / 16.0), (1, 1, 1.0 / 16.0)]
  for (dx, dy, w) in shares:
    let tx = gx + dx
    let ty = gy + dy
    if tx < 0 or ty < 0 or tx >= d.subCols or ty >= d.subRows:
      continue
    let tc = tx div geom.cols
    let tr = ty div geom.rows
    if tr < row or (tr == row and tc <= col):
      continue   # a decided cell: its triple is chosen and stays chosen
    let i = ty * d.subCols + tx
    for k in 0 .. 2:
      d.err[i][k] += residual[k] * w

func sampleCell(img: RgbaImage; fit: CellFit; tier: ImageTier;
                col, row: int; diffusion: DiffusionField): CellSamples =
  let geom = subCell(tier)
  result.rgbs = newSeq[Rgb](geom.cols * geom.rows)
  result.labs = newSeq[Oklab](geom.cols * geom.rows)
  for sy in 0 ..< geom.rows:
    for sx in 0 ..< geom.cols:
      let gx = col * geom.cols + sx
      let gy = row * geom.rows + sy
      let r = sourceRectOfSubCell(img.width, img.height, fit, tier, gx, gy)
      var c = img.boxSample(r.x, r.y, r.x + r.width, r.y + r.height)
      if diffusion.active and tier != itAscii:
        # The error the decided neighbours pushed here, added before the
        # argmin sees the sample. (At the ASCII tier the error is luminance
        # and is added to the ramp lookup instead.)
        let e = diffusion.err[gy * diffusion.subCols + gx]
        c = rgb(int(round(float(c.r) + e[0])), int(round(float(c.g) + e[1])),
                int(round(float(c.b) + e[2])))
      let index = sy * geom.cols + sx
      result.rgbs[index] = c
      result.labs[index] = toOklab(c)

func meanOf(samples: seq[Rgb]; mask: int; want: bool): Rgb =
  var sr, sg, sb, n = 0
  for i in 0 ..< samples.len:
    let on = (mask and (1 shl i)) != 0
    if on == want:
      sr += int(samples[i].r)
      sg += int(samples[i].g)
      sb += int(samples[i].b)
      inc n
  if n == 0:
    return Rgb()
  rgb(int(round(sr / n)), int(round(sg / n)), int(round(sb / n)))

func bestTripleFor(tier: ImageTier; s: CellSamples;
                   evaluated: var int; chosenMask: var int): RenderedCell =
  let n = s.rgbs.len
  let candidates = 1 shl n
  var bestMask = 0
  var bestFg = Rgb()
  var bestBg = Rgb()
  var bestErr = Inf
  for mask in 0 ..< candidates:
    inc evaluated
    var fg = meanOf(s.rgbs, mask, true)
    var bg = meanOf(s.rgbs, mask, false)
    # A mask with no "on" sub-pixels has no foreground and a mask with no "off"
    # sub-pixels has no background. Both are legitimate candidates (the empty
    # and the full glyph), and giving the absent half the OTHER half's colour
    # is what makes their error comparable with every other candidate's
    # instead of being decided by an arbitrary black.
    if mask == 0: fg = bg
    if mask == candidates - 1: bg = fg
    let fgLab = toOklab(fg)
    let bgLab = toOklab(bg)
    var err = 0.0
    for i in 0 ..< n:
      let on = (mask and (1 shl i)) != 0
      err += oklabDistanceSq(s.labs[i], if on: fgLab else: bgLab)
    if err < bestErr:
      bestErr = err
      bestMask = mask
      bestFg = fg
      bestBg = bg
  chosenMask = bestMask
  RenderedCell(glyph: glyphFor(tier, bestMask), fg: bestFg, bg: bestBg,
               errorSq: bestErr)

func renderCells*(img: RgbaImage; tier: ImageTier; fit: CellFit;
                  ramp = DefaultAsciiRamp; dither = dmNone): CellGrid =
  ## One raster into one grid of cells, at `tier`.
  ##
  ## `fit` carries the aspect correction (`aspect.fitToCells`) and this
  ## function never recomputes it: the correction is a property of the
  ## RENDERING and is on the model so a test can assert it, and a second
  ## derivation here would be a second answer to the same question.
  if tier notin CellRenderableTiers:
    discard glyphFor(tier, 0)
  if fit.cols <= 0 or fit.rows <= 0:
    raise newException(CellRenderError,
      "cell fit is empty (" & $fit.cols & "x" & $fit.rows & "); " &
      describeAspect(fit))
  result = CellGrid(cols: fit.cols, rows: fit.rows, tier: tier, fit: fit,
                    cells: newSeq[RenderedCell](fit.cols * fit.rows),
                    candidatesEvaluated: 0, dither: dither)
  var diffusion = initDiffusion(fit, tier, dither)
  let geom = subCell(tier)
  for row in 0 ..< fit.rows:
    for col in 0 ..< fit.cols:
      let s = sampleCell(img, fit, tier, col, row, diffusion)
      if tier == itAscii:
        let c = s.rgbs[0]
        var lum = luminance(c)
        if diffusion.active:
          lum += diffusion.err[row * diffusion.subCols + col][0]
        result.cells[row * fit.cols + col] =
          RenderedCell(glyph: asciiGlyph(ramp, lum), fg: c, bg: Rgb(),
                       errorSq: 0.0)
        if diffusion.active and ramp.len > 0:
          # The glyph stands for the middle of its ramp bin.
          let bin = clamp(int(floor(lum * float(ramp.len))), 0, ramp.len - 1)
          let level = (float(bin) + 0.5) / float(ramp.len)
          diffusion.push(tier, col, row, col, row, [lum - level, 0.0, 0.0])
      else:
        var mask = 0
        let cell = bestTripleFor(tier, s, result.candidatesEvaluated, mask)
        result.cells[row * fit.cols + col] = cell
        if diffusion.active:
          for sy in 0 ..< geom.rows:
            for sx in 0 ..< geom.cols:
              let i = sy * geom.cols + sx
              let given = if (mask and (1 shl i)) != 0: cell.fg else: cell.bg
              let asked = s.rgbs[i]
              diffusion.push(tier, col * geom.cols + sx, row * geom.rows + sy,
                             col, row,
                             [float(asked.r) - float(given.r),
                              float(asked.g) - float(given.g),
                              float(asked.b) - float(given.b)])

func cellAt*(grid: CellGrid; col, row: int): RenderedCell =
  if col < 0 or row < 0 or col >= grid.cols or row >= grid.rows:
    raise newException(CellRenderError,
      "cell (" & $col & "," & $row & ") is outside a " & $grid.cols & "x" &
      $grid.rows & " grid")
  grid.cells[row * grid.cols + col]

func meanErrorSq*(grid: CellGrid): float =
  if grid.cells.len == 0: return 0.0
  var total = 0.0
  for c in grid.cells:
    total += c.errorSq
  total / float(grid.cells.len)

func maxErrorSq*(grid: CellGrid): float =
  for c in grid.cells:
    result = max(result, c.errorSq)
