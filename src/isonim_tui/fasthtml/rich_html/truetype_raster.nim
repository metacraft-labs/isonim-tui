## rich_html/truetype_raster.nim — a pure-Nim TrueType rasterizer.
##
## SFNT table lookup (`head`, `hhea`, `maxp`, `hmtx`, `cmap` formats 4 and 12,
## `loca` 16/32-bit, `glyf` simple and compound glyphs), TrueType collections
## (`.ttc`, the first face), quadratic Bézier contours with adaptive flattening,
## the non-zero winding rule with 4 vertical sub-scanlines and exact analytic
## horizontal coverage, and a glyph cache. No C library.
##
## Fonts are found on disk (`loadDefaultFontPack`): `$FASTHTML_FONT_DIR`, then
## the usual Linux, Nix and macOS font directories (DejaVu, Liberation, Noto,
## Arial / Courier New / Menlo on macOS), then fontconfig's `fc-match`.
## When none is found the pack has no
## faces and `hasTrueType` is false: callers fall back to text, nothing raises.
##
## Provenance: ported from Metacraft Labs' CodeTracer rich HTML renderer and
## terminal graphics modules, relicensed by Metacraft Labs under this
## repository's MIT license (2026-12-17).

import std/[algorithm, math, os, osproc, strutils, tables]

type
  TtfFont* = ref object
    data*: seq[byte]
    valid*: bool
    unitsPerEm*: int
    ascent*: int
    descent*: int
    lineGap*: int
    indexToLocFormat*: int
    numGlyphs*: int
    numberOfHMetrics*: int
    locaOffset*: int
    glyfOffset*: int
    hmtxOffset*: int
    cmapOffset*: int
    cmapSubOffset*: int
    cmapFormat*: int
    path*: string       ## the file it was read from

  CachedGlyph* = object
    width*: int
    height*: int
    bearingX*: int    ## Offset from pen X to bitmap left
    bearingY*: int    ## Offset from baseline UP to bitmap top (positive = above baseline)
    advance*: float32 ## Horizontal advance in pixels
    alpha*: seq[uint8]

  GlyphCacheKey = object
    faceIdx: int8
    pxSize: int16
    italic: bool
    codepoint: uint32

  FontRole* = enum
    frSansRegular
    frSansBold
    frMonoRegular
    frMonoBold
    frMonoItalic

  FontPack* = ref object
    faces*: array[FontRole, TtfFont]
    cache*: Table[GlyphCacheKey, CachedGlyph]
    loadedNames*: array[FontRole, string]
    cacheBytes: int      ## what the glyphs in `cache` take
    glyphsDrawn*: int    ## glyphs drawn from their outlines so far
    advances: Table[GlyphCacheKey, float32]

# ---------------------------------------------------------------------------
# Big-endian helpers
# ---------------------------------------------------------------------------

func readU16(d: openArray[byte]; off: int): uint16 {.inline.} =
  if off < 0 or off + 1 >= d.len: return 0
  (uint16(d[off]) shl 8) or uint16(d[off + 1])

func readI16(d: openArray[byte]; off: int): int16 {.inline.} =
  cast[int16](readU16(d, off))

func readU32(d: openArray[byte]; off: int): uint32 {.inline.} =
  if off < 0 or off + 3 >= d.len: return 0
  (uint32(d[off]) shl 24) or (uint32(d[off + 1]) shl 16) or
  (uint32(d[off + 2]) shl 8) or uint32(d[off + 3])

func tagEquals(d: openArray[byte]; off: int; tag: string): bool {.inline.} =
  off + 3 < d.len and
  char(d[off]) == tag[0] and char(d[off + 1]) == tag[1] and
  char(d[off + 2]) == tag[2] and char(d[off + 3]) == tag[3]

proc findTable(d: openArray[byte]; tag: string; dirOff = 0): int =
  ## The offset of table `tag` in the font whose table directory starts at
  ## `dirOff` (0 for a `.ttf`; the face's offset in a `.ttc`).
  if dirOff < 0 or dirOff + 12 > d.len: return -1
  let numTables = int(readU16(d, dirOff + 4))
  for i in 0 ..< numTables:
    let rec = dirOff + 12 + i * 16
    if rec + 16 > d.len: break
    if tagEquals(d, rec, tag):
      return int(readU32(d, rec + 8))
  -1

proc parseTtfBytes*(data: seq[byte]): TtfFont =
  result = TtfFont(data: data, valid: false)
  if data.len < 64: return
  # A TrueType collection (`.ttc`, e.g. macOS's Helvetica / Menlo): its first
  # face. Table offsets in a collection are from the start of the file.
  var dirOff = 0
  if readU32(data, 0) == 0x74746366'u32: # 'ttcf'
    if int(readU32(data, 8)) < 1: return
    dirOff = int(readU32(data, 12))
    if dirOff < 0 or dirOff + 12 > data.len: return
  let sfnt = readU32(data, dirOff)
  if sfnt != 0x00010000'u32 and sfnt != 0x74727565'u32: # TrueType outlines only
    return

  let headOff = findTable(data, "head", dirOff)
  let hheaOff = findTable(data, "hhea", dirOff)
  let maxpOff = findTable(data, "maxp", dirOff)
  let hmtxOff = findTable(data, "hmtx", dirOff)
  let cmapOff = findTable(data, "cmap", dirOff)
  let locaOff = findTable(data, "loca", dirOff)
  let glyfOff = findTable(data, "glyf", dirOff)
  for off in [headOff, hheaOff, maxpOff, hmtxOff, cmapOff, locaOff, glyfOff]:
    if off < 0 or off + 54 > data.len: return
  if headOff < 0 or hheaOff < 0 or maxpOff < 0 or hmtxOff < 0 or
     cmapOff < 0 or locaOff < 0 or glyfOff < 0:
    return

  result.unitsPerEm = int(readU16(data, headOff + 18))
  if result.unitsPerEm <= 0: return
  result.indexToLocFormat = int(readI16(data, headOff + 50))
  result.ascent = int(readI16(data, hheaOff + 4))
  result.descent = int(readI16(data, hheaOff + 6))
  result.lineGap = int(readI16(data, hheaOff + 8))
  result.numberOfHMetrics = int(readU16(data, hheaOff + 34))
  result.numGlyphs = int(readU16(data, maxpOff + 4))
  result.hmtxOffset = hmtxOff
  result.cmapOffset = cmapOff
  result.locaOffset = locaOff
  result.glyfOffset = glyfOff

  # Locate best Unicode cmap subtable (prefer format 12, then format 4)
  let numSub = int(readU16(data, cmapOff + 2))
  var bestOff = -1
  var bestFmt = 0
  for i in 0 ..< numSub:
    let rec = cmapOff + 4 + i * 8
    let platformId = int(readU16(data, rec))
    let encodingId = int(readU16(data, rec + 2))
    let subOff = cmapOff + int(readU32(data, rec + 4))
    if subOff + 2 >= data.len: continue
    let fmt = int(readU16(data, subOff))
    let isUnicode = (platformId == 0) or (platformId == 3 and encodingId in [1, 10])
    if isUnicode and fmt == 12:
      bestOff = subOff
      bestFmt = 12
      break
    elif isUnicode and fmt == 4 and bestFmt != 12:
      bestOff = subOff
      bestFmt = 4
  if bestOff < 0: return
  result.cmapSubOffset = bestOff
  result.cmapFormat = bestFmt
  result.valid = true

proc loadTtfFile*(path: string): TtfFont =
  if not fileExists(path):
    return TtfFont(valid: false)
  try:
    let raw = readFile(path)
    var bytes = newSeq[byte](raw.len)
    if raw.len > 0:
      copyMem(addr bytes[0], unsafeAddr raw[0], raw.len)
    parseTtfBytes(bytes)
  except CatchableError:
    TtfFont(valid: false)

# ---------------------------------------------------------------------------
# Glyph lookup & metrics
# ---------------------------------------------------------------------------

proc glyphIndex*(font: TtfFont; cp: uint32): int =
  if font.isNil or not font.valid: return 0
  let d {.cursor.} = font.data    # a plain `let` copies the file
  let sub = font.cmapSubOffset
  if font.cmapFormat == 12:
    let numGroups = int(readU32(d, sub + 12))
    var lo = 0
    var hi = numGroups - 1
    while lo <= hi:
      let mid = (lo + hi) shr 1
      let g = sub + 16 + mid * 12
      let startC = readU32(d, g)
      let endC = readU32(d, g + 4)
      if cp < startC: hi = mid - 1
      elif cp > endC: lo = mid + 1
      else:
        let startG = readU32(d, g + 8)
        return int(startG + (cp - startC))
    return 0
  elif font.cmapFormat == 4:
    if cp > 0xFFFF'u32: return 0
    let segCountX2 = int(readU16(d, sub + 6))
    let segCount = segCountX2 div 2
    let endCodes = sub + 14
    let startCodes = endCodes + segCountX2 + 2
    let idDeltas = startCodes + segCountX2
    let idRangeOffsets = idDeltas + segCountX2
    let c = uint16(cp)
    for i in 0 ..< segCount:
      let endC = readU16(d, endCodes + i * 2)
      if c <= endC:
        let startC = readU16(d, startCodes + i * 2)
        if c < startC: return 0
        let rangeOff = int(readU16(d, idRangeOffsets + i * 2))
        let delta = int(readI16(d, idDeltas + i * 2))
        if rangeOff == 0:
          return int((int(c) + delta) and 0xFFFF)
        let glyphAddr = idRangeOffsets + i * 2 + rangeOff + int(c - startC) * 2
        let gid = int(readU16(d, glyphAddr))
        if gid == 0: return 0
        return (gid + delta) and 0xFFFF
    return 0
  0

proc glyphHMetrics(font: TtfFont; gid: int): tuple[advance, lsb: int] =
  let d {.cursor.} = font.data    # a plain `let` copies the file
  if gid < font.numberOfHMetrics:
    let off = font.hmtxOffset + gid * 4
    (int(readU16(d, off)), int(readI16(d, off + 2)))
  else:
    let lastOff = font.hmtxOffset + (font.numberOfHMetrics - 1) * 4
    let adv = int(readU16(d, lastOff))
    let lsbOff = font.hmtxOffset + font.numberOfHMetrics * 4 + (gid - font.numberOfHMetrics) * 2
    (adv, int(readI16(d, lsbOff)))

proc glyphByteRange(font: TtfFont; gid: int): tuple[startOff, endOff: int] =
  if gid < 0 or gid >= font.numGlyphs: return (-1, -1)
  let d {.cursor.} = font.data    # a plain `let` copies the file
  if font.indexToLocFormat == 0:
    let s = int(readU16(d, font.locaOffset + gid * 2)) * 2
    let e = int(readU16(d, font.locaOffset + (gid + 1) * 2)) * 2
    (font.glyfOffset + s, font.glyfOffset + e)
  else:
    let s = int(readU32(d, font.locaOffset + gid * 4))
    let e = int(readU32(d, font.locaOffset + (gid + 1) * 4))
    (font.glyfOffset + s, font.glyfOffset + e)

# ---------------------------------------------------------------------------
# Outline extraction (simple + compound glyphs -> line segments)
# ---------------------------------------------------------------------------

type
  Pt = object
    x, y: float32
    onCurve: bool

  Edge = object
    x0, y0, x1, y1: float32
    dir: int8  # +1 downward, -1 upward

proc addQuadBezier(edges: var seq[Edge]; x0, y0, cx, cy, x1, y1: float32; depth = 0) =
  # Flatness check: distance of control point from midpoint of chord
  let mx = (x0 + x1) * 0.5'f32
  let my = (y0 + y1) * 0.5'f32
  let dx = cx - mx
  let dy = cy - my
  if depth >= 5 or (dx * dx + dy * dy) <= 0.04'f32:
    if abs(y1 - y0) > 1e-4'f32:
      if y1 > y0:
        edges.add Edge(x0: x0, y0: y0, x1: x1, y1: y1, dir: 1)
      else:
        edges.add Edge(x0: x1, y0: y1, x1: x0, y1: y0, dir: -1)
  else:
    let x01 = (x0 + cx) * 0.5'f32
    let y01 = (y0 + cy) * 0.5'f32
    let x12 = (cx + x1) * 0.5'f32
    let y12 = (cy + y1) * 0.5'f32
    let xm = (x01 + x12) * 0.5'f32
    let ym = (y01 + y12) * 0.5'f32
    addQuadBezier(edges, x0, y0, x01, y01, xm, ym, depth + 1)
    addQuadBezier(edges, xm, ym, x12, y12, x1, y1, depth + 1)

proc addLineEdge(edges: var seq[Edge]; x0, y0, x1, y1: float32) {.inline.} =
  if abs(y1 - y0) > 1e-4'f32:
    if y1 > y0:
      edges.add Edge(x0: x0, y0: y0, x1: x1, y1: y1, dir: 1)
    else:
      edges.add Edge(x0: x1, y0: y1, x1: x0, y1: y0, dir: -1)

proc decodeGlyphContours(font: TtfFont; gid: int; depth = 0): seq[seq[Pt]] =
  if depth > 6: return @[]
  let (sOff, eOff) = glyphByteRange(font, gid)
  if sOff < 0 or eOff <= sOff or eOff > font.data.len:
    return @[]
  let d {.cursor.} = font.data    # a plain `let` copies the file
  let numContours = int(readI16(d, sOff))

  if numContours > 0:
    var endPts = newSeq[int](numContours)
    var p = sOff + 10
    for i in 0 ..< numContours:
      endPts[i] = int(readU16(d, p))
      p += 2
    let totalPts = endPts[^1] + 1
    let instrLen = int(readU16(d, p))
    p += 2 + instrLen

    var flags = newSeq[uint8](totalPts)
    var fi = 0
    while fi < totalPts and p < eOff:
      let f = d[p]; inc p
      flags[fi] = f; inc fi
      if (f and 0x08'u8) != 0 and p < eOff:
        let rep = int(d[p]); inc p
        for _ in 0 ..< rep:
          if fi < totalPts:
            flags[fi] = f; inc fi

    var xs = newSeq[int](totalPts)
    var curX = 0
    for i in 0 ..< totalPts:
      let f = flags[i]
      if (f and 0x02'u8) != 0:
        let dx = if p < eOff: int(d[p]) else: 0
        inc p
        if (f and 0x10'u8) != 0: curX += dx else: curX -= dx
      elif (f and 0x10'u8) == 0:
        curX += int(readI16(d, p))
        p += 2
      xs[i] = curX

    var ys = newSeq[int](totalPts)
    var curY = 0
    for i in 0 ..< totalPts:
      let f = flags[i]
      if (f and 0x04'u8) != 0:
        let dy = if p < eOff: int(d[p]) else: 0
        inc p
        if (f and 0x20'u8) != 0: curY += dy else: curY -= dy
      elif (f and 0x20'u8) == 0:
        curY += int(readI16(d, p))
        p += 2
      ys[i] = curY

    var startIdx = 0
    for c in 0 ..< numContours:
      let endIdx = endPts[c]
      var contour: seq[Pt] = @[]
      for i in startIdx .. endIdx:
        contour.add Pt(x: float32(xs[i]), y: float32(ys[i]),
                       onCurve: (flags[i] and 0x01'u8) != 0)
      if contour.len >= 2:
        result.add contour
      startIdx = endIdx + 1

  elif numContours < 0:
    # Compound glyph
    var p = sOff + 10
    while p + 4 <= eOff:
      let flags = readU16(d, p); p += 2
      let compGid = int(readU16(d, p)); p += 2
      var dx = 0.0'f32
      var dy = 0.0'f32
      let argsWords = (flags and 0x0001'u16) != 0
      let argsXY = (flags and 0x0002'u16) != 0
      if argsWords:
        let a1 = int(readI16(d, p)); let a2 = int(readI16(d, p + 2)); p += 4
        if argsXY: dx = float32(a1); dy = float32(a2)
      else:
        let a1 = int(cast[int8](d[p])); let a2 = int(cast[int8](d[p + 1])); p += 2
        if argsXY: dx = float32(a1); dy = float32(a2)
      var m00 = 1.0'f32; var m01 = 0.0'f32
      var m10 = 0.0'f32; var m11 = 1.0'f32
      if (flags and 0x0008'u16) != 0:
        let s = float32(readI16(d, p)) / 16384.0'f32; p += 2
        m00 = s; m11 = s
      elif (flags and 0x0040'u16) != 0:
        m00 = float32(readI16(d, p)) / 16384.0'f32; p += 2
        m11 = float32(readI16(d, p)) / 16384.0'f32; p += 2
      elif (flags and 0x0080'u16) != 0:
        m00 = float32(readI16(d, p)) / 16384.0'f32; p += 2
        m01 = float32(readI16(d, p)) / 16384.0'f32; p += 2
        m10 = float32(readI16(d, p)) / 16384.0'f32; p += 2
        m11 = float32(readI16(d, p)) / 16384.0'f32; p += 2
      let subContours = decodeGlyphContours(font, compGid, depth + 1)
      for sc in subContours:
        var transformed: seq[Pt] = @[]
        for pt in sc:
          transformed.add Pt(
            x: pt.x * m00 + pt.y * m10 + dx,
            y: pt.x * m01 + pt.y * m11 + dy,
            onCurve: pt.onCurve,
          )
        result.add transformed
      if (flags and 0x0020'u16) == 0: # MORE_COMPONENTS
        break

# ---------------------------------------------------------------------------
# Analytic 4x-oversampled scanline rasterizer
# ---------------------------------------------------------------------------

proc rasterizeGlyph*(font: TtfFont; cp: uint32; pxSize: int;
                     italicShear = false): CachedGlyph =
  let scale = float32(pxSize) / float32(font.unitsPerEm)
  let gid = font.glyphIndex(cp)
  let hm = font.glyphHMetrics(gid)
  result.advance = float32(hm.advance) * scale

  let contours = decodeGlyphContours(font, gid)
  if contours.len == 0:
    return

  # Transform font-unit contours into screen-space (Y down, baseline = 0)
  let shear = if italicShear: 0.21'f32 else: 0.0'f32
  var minX = 1e9'f32
  var maxX = -1e9'f32
  var minY = 1e9'f32
  var maxY = -1e9'f32
  var screenContours: seq[seq[Pt]] = @[]
  for c in contours:
    var sc = newSeq[Pt](c.len)
    for i, pt in c:
      let sx = (pt.x + pt.y * shear) * scale
      let sy = -pt.y * scale
      sc[i] = Pt(x: sx, y: sy, onCurve: pt.onCurve)
      if sx < minX: minX = sx
      if sx > maxX: maxX = sx
      if sy < minY: minY = sy
      if sy > maxY: maxY = sy
    screenContours.add sc

  let ix0 = int(floor(minX)) - 1
  let iy0 = int(floor(minY)) - 1
  let ix1 = int(ceil(maxX)) + 1
  let iy1 = int(ceil(maxY)) + 1
  let w = ix1 - ix0
  let h = iy1 - iy0
  if w <= 0 or h <= 0 or w > 256 or h > 256:
    return

  # Build flattened edges shifted into bitmap-local [0..w, 0..h]
  var edges: seq[Edge] = @[]
  for sc in screenContours:
    let m = sc.len
    if m < 2: continue
    # Find starting on-curve point (or synthesize midpoint)
    var startPt: Pt
    var firstIdx = 0
    if sc[0].onCurve:
      startPt = sc[0]
      firstIdx = 1
    elif sc[^1].onCurve:
      startPt = sc[^1]
      firstIdx = 0
    else:
      startPt = Pt(x: (sc[0].x + sc[^1].x) * 0.5'f32,
                   y: (sc[0].y + sc[^1].y) * 0.5'f32, onCurve: true)
      firstIdx = 0

    var curX = startPt.x - float32(ix0)
    var curY = startPt.y - float32(iy0)
    var hasOff = false
    var offX = 0.0'f32
    var offY = 0.0'f32

    for step in 0 ..< m:
      let idx = (firstIdx + step) mod m
      let px = sc[idx].x - float32(ix0)
      let py = sc[idx].y - float32(iy0)
      if sc[idx].onCurve:
        if hasOff:
          addQuadBezier(edges, curX, curY, offX, offY, px, py)
          hasOff = false
        else:
          addLineEdge(edges, curX, curY, px, py)
        curX = px; curY = py
      else:
        if hasOff:
          let midX = (offX + px) * 0.5'f32
          let midY = (offY + py) * 0.5'f32
          addQuadBezier(edges, curX, curY, offX, offY, midX, midY)
          curX = midX; curY = midY
        offX = px; offY = py
        hasOff = true

    let endX = startPt.x - float32(ix0)
    let endY = startPt.y - float32(iy0)
    if hasOff:
      addQuadBezier(edges, curX, curY, offX, offY, endX, endY)
    elif abs(curX - endX) > 1e-4'f32 or abs(curY - endY) > 1e-4'f32:
      addLineEdge(edges, curX, curY, endX, endY)

  # Analytic horizontal coverage across 4 vertical sub-rows per pixel row
  const SubRows = 4
  const SubWeight = 1.0'f32 / float32(SubRows)
  var alpha = newSeq[uint8](w * h)
  var rowCov = newSeq[float32](w)
  var crossings: seq[tuple[x: float32; dir: int8]] = @[]

  for py in 0 ..< h:
    for x in 0 ..< w: rowCov[x] = 0.0'f32
    for s in 0 ..< SubRows:
      let sy = float32(py) + (float32(s) + 0.5'f32) * SubWeight
      crossings.setLen(0)
      for e in edges:
        if sy >= e.y0 and sy < e.y1:
          let t = (sy - e.y0) / (e.y1 - e.y0)
          let cx = e.x0 + t * (e.x1 - e.x0)
          crossings.add (cx, e.dir)
      if crossings.len < 2: continue
      crossings.sort(proc(a, b: tuple[x: float32; dir: int8]): int = cmp(a.x, b.x))
      var winding = 0
      var fillStart = 0.0'f32
      for cr in crossings:
        let prevW = winding
        winding += int(cr.dir)
        if prevW == 0 and winding != 0:
          fillStart = cr.x
        elif prevW != 0 and winding == 0:
          let xL = max(0.0'f32, fillStart)
          let xR = min(float32(w), cr.x)
          if xR > xL:
            let pStart = int(floor(xL))
            let pEnd = min(w - 1, int(floor(xR)))
            for px in pStart .. pEnd:
              let cov = min(float32(px + 1), xR) - max(float32(px), xL)
              if cov > 0.0'f32:
                rowCov[px] += cov * SubWeight
    for px in 0 ..< w:
      let c = rowCov[px]
      if c > 0.0'f32:
        # Subtle gamma lift (0.9) keeps dark-mode light text crisp & readable
        let v = int(round(clamp(c, 0.0'f32, 1.0'f32) * 255.0'f32))
        alpha[py * w + px] = uint8(clamp(v, 0, 255))

  result.width = w
  result.height = h
  result.bearingX = ix0
  result.bearingY = -iy0
  result.alpha = alpha

# ---------------------------------------------------------------------------
# FontPack discovery & glyph caching
# ---------------------------------------------------------------------------

proc fontDirs*(): seq[string] =
  ## The directories searched for fonts, in order: `$FASTHTML_FONT_DIR`
  ## (colon-separated), the user's, then the system's on Linux, NixOS / Nix
  ## and macOS.
  for d in getEnv("FASTHTML_FONT_DIR").split(PathSep):
    if d.len > 0: result.add d
  let home = getHomeDir()
  for d in [
    home / ".local/share/fonts", home / ".fonts",
    home / ".nix-profile/share/fonts/truetype", home / ".nix-profile/share/fonts",
    "/etc/profiles/per-user" / getEnv("USER") / "share/fonts/truetype",
    "/run/current-system/sw/share/X11/fonts",
    "/run/current-system/sw/share/fonts/truetype",
    "/usr/share/fonts/truetype/dejavu", "/usr/share/fonts/dejavu",
    "/usr/share/fonts/dejavu-sans-fonts", "/usr/share/fonts/dejavu-sans-mono-fonts",
    "/usr/share/fonts/TTF", "/usr/share/fonts/truetype/liberation",
    "/usr/share/fonts/liberation", "/usr/share/fonts/liberation-sans",
    "/usr/share/fonts/liberation-mono", "/usr/share/fonts/truetype/noto",
    "/usr/share/fonts/noto", "/usr/share/fonts/truetype/freefont",
    "/usr/local/share/fonts",
    home / "Library/Fonts", "/Library/Fonts",
    "/System/Library/Fonts/Supplemental", "/System/Library/Fonts",
  ]:
    result.add d

const
  FontCandidates: array[FontRole, seq[string]] = [
    frSansRegular: @["DejaVuSans.ttf", "LiberationSans-Regular.ttf", "NotoSans-Regular.ttf",
                     "FreeSans.ttf", "Arial.ttf", "Verdana.ttf", "Helvetica.ttc"],
    frSansBold: @["DejaVuSans-Bold.ttf", "LiberationSans-Bold.ttf", "NotoSans-Bold.ttf",
                  "FreeSansBold.ttf", "Arial Bold.ttf", "Verdana Bold.ttf"],
    frMonoRegular: @["DejaVuSansMono.ttf", "LiberationMono-Regular.ttf", "NotoSansMono-Regular.ttf",
                     "FreeMono.ttf", "Courier New.ttf", "Menlo.ttc", "Andale Mono.ttf"],
    frMonoBold: @["DejaVuSansMono-Bold.ttf", "LiberationMono-Bold.ttf", "NotoSansMono-Bold.ttf",
                  "FreeMonoBold.ttf", "Courier New Bold.ttf"],
    frMonoItalic: @["DejaVuSansMono-Oblique.ttf", "LiberationMono-Italic.ttf",
                    "FreeMonoOblique.ttf", "Courier New Italic.ttf"],
  ]

proc findFont(dirs: openArray[string]; names: openArray[string]): TtfFont =
  ## The first of `names` (in order of preference) found in `dirs` (in
  ## order) that parses as a TrueType font; nil when none does.
  for name in names:
    for d in dirs:
      let p = d / name
      if fileExists(p):
        let f = loadTtfFile(p)
        if f.valid:
          f.path = p
          return f
  nil

proc fontconfigFile(pattern: string): string =
  ## The file `fc-match` picks for `pattern` ("" without fontconfig).
  let exe = findExe("fc-match")
  if exe.len == 0: return ""
  try:
    let (output, code) = execCmdEx(quoteShell(exe) & " -f '%{file}' " & quoteShell(pattern),
                                   options = {poUsePath})
    if code == 0: output.strip else: ""
  except CatchableError, OSError:
    ""

const FontconfigPatterns: array[FontRole, string] = [
  frSansRegular: "sans", frSansBold: "sans:bold", frMonoRegular: "monospace",
  frMonoBold: "monospace:bold", frMonoItalic: "monospace:italic"]

proc loadFontPack*(dirs: openArray[string]; useFontconfig = false): FontPack =
  ## A pack from the fonts found in `dirs` and, for the roles still missing
  ## and with `useFontconfig`, the file `fc-match` names (NixOS keeps fonts
  ## in the store, where only fontconfig knows them). Roles without their
  ## own face borrow one (bold from regular, mono from sans); with no face
  ## at all the pack is empty and `hasTrueType` is false. Never raises.
  let pack = FontPack(cache: initTable[GlyphCacheKey, CachedGlyph]())
  proc ok(f: TtfFont): bool = not f.isNil and f.valid
  for role in FontRole:
    var f = findFont(dirs, FontCandidates[role])
    if f == nil and useFontconfig:
      let p = fontconfigFile(FontconfigPatterns[role])
      if p.len > 0:
        let g = loadTtfFile(p)
        if g.valid:
          g.path = p
          f = g
    if f != nil:
      pack.faces[role] = f
      pack.loadedNames[role] = f.path
  if not ok(pack.faces[frSansRegular]) and ok(pack.faces[frMonoRegular]):
    pack.faces[frSansRegular] = pack.faces[frMonoRegular]
  if not ok(pack.faces[frSansBold]): pack.faces[frSansBold] = pack.faces[frSansRegular]
  if not ok(pack.faces[frMonoRegular]): pack.faces[frMonoRegular] = pack.faces[frSansRegular]
  if not ok(pack.faces[frMonoBold]): pack.faces[frMonoBold] = pack.faces[frMonoRegular]
  if not ok(pack.faces[frMonoItalic]): pack.faces[frMonoItalic] = pack.faces[frMonoRegular]
  pack

proc loadDefaultFontPack*(): FontPack =
  ## `loadFontPack(fontDirs(), useFontconfig = true)`.
  loadFontPack(fontDirs(), useFontconfig = true)

proc hasTrueType*(pack: FontPack): bool =
  not pack.isNil and not pack.faces[frSansRegular].isNil and pack.faces[frSansRegular].valid

const MaxGlyphCacheBytes = 64 * 1024 * 1024
  ## Over it the drawn glyphs are let go of, and drawn again when they are used.

func glyphSize*(px: int): int {.inline.} = clamp(px, 1, 32767)
  ## The size a glyph is drawn and kept at.

proc getGlyph*(pack: FontPack; role: FontRole; cp: uint32; pxSize: int;
               italic = false): CachedGlyph =
  let useShear = italic and role in {frSansRegular, frSansBold}
  let effRole =
    if italic and role == frMonoRegular and not pack.faces[frMonoItalic].isNil and
       pack.faces[frMonoItalic].valid:
      frMonoItalic
    else:
      role
  let pxSize = glyphSize(pxSize)
  let key = GlyphCacheKey(
    faceIdx: int8(ord(effRole)),
    pxSize: int16(pxSize),
    italic: useShear,
    codepoint: cp,
  )
  if key in pack.cache:
    return pack.cache[key]
  let face = pack.faces[effRole]
  if face.isNil or not face.valid:
    return CachedGlyph(advance: float32(pxSize) * 0.56'f32)
  let g = rasterizeGlyph(face, cp, pxSize, italicShear = useShear)
  inc pack.glyphsDrawn
  if pack.cacheBytes > MaxGlyphCacheBytes:
    pack.cache.clear()
    pack.cacheBytes = 0
  pack.cache[key] = g
  pack.cacheBytes += g.alpha.len + sizeof(CachedGlyph)
  g

proc glyphAdvance(pack: FontPack; role: FontRole; cp: uint32; pxSize: int;
                  italic: bool): float32 =
  ## The advance `getGlyph` gives, without drawing the glyph.
  let effRole = if italic and role == frMonoRegular and not pack.faces[frMonoItalic].isNil and
                   pack.faces[frMonoItalic].valid: frMonoItalic
                else: role
  let pxSize = glyphSize(pxSize)
  let key = GlyphCacheKey(faceIdx: int8(ord(effRole)), pxSize: int16(pxSize), codepoint: cp)
  pack.cache.withValue(key, g): return g.advance
  pack.advances.withValue(key, a): return a[]
  let face = pack.faces[effRole]
  if face.isNil or not face.valid: return float32(pxSize) * 0.56'f32
  result = float32(face.glyphHMetrics(face.glyphIndex(cp)).advance) *
           (float32(pxSize) / float32(face.unitsPerEm))
  if pack.advances.len > 65536: pack.advances.clear()
  pack.advances[key] = result

proc measureTextWidth*(pack: FontPack; text: string; role: FontRole;
                       pxSize: int; italic = false): float32 =
  if not pack.hasTrueType():
    let factor = if role in {frMonoRegular, frMonoBold, frMonoItalic}: 0.60'f32 else: 0.54'f32
    return float32(text.len) * float32(pxSize) * factor
  var w = 0.0'f32
  var i = 0
  while i < text.len:
    # Minimal UTF-8 decode
    let b0 = uint32(uint8(text[i]))
    var cp: uint32
    if b0 < 0x80'u32:
      cp = b0; inc i
    elif (b0 and 0xE0'u32) == 0xC0'u32 and i + 1 < text.len:
      cp = ((b0 and 0x1F'u32) shl 6) or (uint32(uint8(text[i + 1])) and 0x3F'u32)
      i += 2
    elif (b0 and 0xF0'u32) == 0xE0'u32 and i + 2 < text.len:
      cp = ((b0 and 0x0F'u32) shl 12) or
           ((uint32(uint8(text[i + 1])) and 0x3F'u32) shl 6) or
           (uint32(uint8(text[i + 2])) and 0x3F'u32)
      i += 3
    elif (b0 and 0xF8'u32) == 0xF0'u32 and i + 3 < text.len:
      cp = ((b0 and 0x07'u32) shl 18) or
           ((uint32(uint8(text[i + 1])) and 0x3F'u32) shl 12) or
           ((uint32(uint8(text[i + 2])) and 0x3F'u32) shl 6) or
           (uint32(uint8(text[i + 3])) and 0x3F'u32)
      i += 4
    else:
      cp = ord('?').uint32; inc i
    w += pack.glyphAdvance(role, cp, pxSize, italic)
  w
