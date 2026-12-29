## fasthtml/addons/svg_resvg.nim — the SVG add-on: FastHTML's safe SVG
## subset rasterized by resvg (https://github.com/linebender/resvg, MPL-2.0
## / Apache-2.0 / MIT; Rust, memory-safe).
##
## Opt in with `registerSvgResvgAddon(caps)`. The library is loaded with
## `dlopen` on the first picture, never linked: a binary that imports this
## module still starts where resvg is missing, and its SVG cards then say
## why. Where it looks: `$RESVG_LIB_PATH` alone when it is set (the
## flake's dev shell sets it); otherwise the path baked in with
## `-d:resvgLibPath=…`, then `libresvg.so` / `libresvg.dylib` on the
## loader's own search path.
##
## Before resvg sees a byte, the source is held to FastHTML Standard §5
## (`fasthtml/svg.nim`): at most 1 MiB, no `<script>`, `<foreignObject>`,
## `<animate*>` / `<set>`, `<filter>`, `on*` or reference out of the
## document. The picture keeps the SVG's aspect ratio, is never larger
## than its own size, the caller's bounds or 2048 × 2048, and comes back
## as straight-alpha RGBA (resvg draws premultiplied). Fonts: the system
## font database, loaded once per process, plus every `.ttf` / `.otf` in
## `$FASTHTML_FONT_DIR`. Pictures are cached by
## (SHA-256 of the source, bounds).

import std/[dynlib, os, strutils, tables, math]
import ../capabilities, ../sha256, ../svg

export sha256Hex

const resvgLibPath* {.strdefine.} = ""

type
  ResvgTransform {.bycopy.} = object
    a, b, c, d, e, f: cfloat
  ResvgSize {.bycopy.} = object
    width, height: cfloat

  # The C entry points (resvg.h, 0.4x). Opaque handles are `pointer`.
  FnOptionsCreate = proc (): pointer {.cdecl, gcsafe.}
  FnOptionsLoadSystemFonts = proc (opt: pointer) {.cdecl, gcsafe.}
  FnOptionsLoadFontFile = proc (opt: pointer; path: cstring): int32 {.cdecl, gcsafe.}
  FnOptionsSetFontFamily = proc (opt: pointer; family: cstring) {.cdecl, gcsafe.}
  FnParseFromData = proc (data: cstring; len: uint; opt: pointer; tree: ptr pointer): int32 {.cdecl, gcsafe.}
  FnGetImageSize = proc (tree: pointer): ResvgSize {.cdecl, gcsafe.}
  FnRender = proc (tree: pointer; t: ResvgTransform; w, h: uint32; pixmap: cstring) {.cdecl, gcsafe.}
  FnTreeDestroy = proc (tree: pointer) {.cdecl, gcsafe.}
  FnOptionsDestroy = proc (opt: pointer) {.cdecl, gcsafe.}

  Resvg = object
    lib: LibHandle
    path: string
    opt: pointer
    parse: FnParseFromData
    size: FnGetImageSize
    render: FnRender
    destroy: FnTreeDestroy
    optDestroy: FnOptionsDestroy

var
  gResvg: Resvg
  gTried = false
  gLoadError = ""
  gCache = initTable[string, RgbaImage]()

const MaxCached = 64

# ---------------------------------------------------------------------------
# Loading the library
# ---------------------------------------------------------------------------

proc candidates(): seq[string] =
  ## `$RESVG_LIB_PATH` alone when it is set (an explicit choice is not
  ## second-guessed), else the baked-in path and the loader's search.
  let env = getEnv("RESVG_LIB_PATH")
  if env.len > 0: return @[env]
  if resvgLibPath.len > 0: result.add resvgLibPath
  when defined(macosx): result.add "libresvg.dylib"
  else: result.add "libresvg.so"

template sym(lib: LibHandle; T: untyped; name: string): untyped =
  # `symAddr` gives an untyped address; the signature is resvg.h's.
  cast[T](lib.symAddr(name))

proc loadResvg(): bool =
  ## Load resvg once per process; false (with `gLoadError`) when it cannot be.
  if gTried: return gResvg.lib != nil
  gTried = true
  var tried: seq[string] = @[]
  for path in candidates():
    let lib = loadLib(path)
    if lib == nil:
      tried.add path
      continue
    let create = lib.sym(FnOptionsCreate, "resvg_options_create")
    let sysFonts = lib.sym(FnOptionsLoadSystemFonts, "resvg_options_load_system_fonts")
    let fontFile = lib.sym(FnOptionsLoadFontFile, "resvg_options_load_font_file")
    let family = lib.sym(FnOptionsSetFontFamily, "resvg_options_set_font_family")
    let r = Resvg(lib: lib, path: path,
                  parse: lib.sym(FnParseFromData, "resvg_parse_tree_from_data"),
                  size: lib.sym(FnGetImageSize, "resvg_get_image_size"),
                  render: lib.sym(FnRender, "resvg_render"),
                  destroy: lib.sym(FnTreeDestroy, "resvg_tree_destroy"),
                  optDestroy: lib.sym(FnOptionsDestroy, "resvg_options_destroy"))
    if create.isNil or sysFonts.isNil or r.parse.isNil or r.size.isNil or
       r.render.isNil or r.destroy.isNil:
      unloadLib(lib)
      tried.add path & " (not resvg)"
      continue
    gResvg = r
    gResvg.opt = create()
    # The font database, once per process: the system's fonts and the
    # directory the rich renderer uses.
    sysFonts(gResvg.opt)
    let dir = getEnv("FASTHTML_FONT_DIR")
    if dir.len > 0 and not fontFile.isNil and dirExists(dir):
      for f in walkDirRec(dir):
        let l = f.toLowerAscii
        if l.endsWith(".ttf") or l.endsWith(".otf"): discard fontFile(gResvg.opt, f.cstring)
    if not family.isNil: family(gResvg.opt, "DejaVu Sans")
    return true
  gLoadError = "libresvg not found (tried " & tried.join(", ") & "; set RESVG_LIB_PATH)"
  false

proc resvgAvailable*(): bool =
  ## resvg can be loaded here.
  loadResvg()

proc resvgLoadError*(): string = gLoadError
proc resvgLibrary*(): string = gResvg.path
proc clearSvgCache*() = gCache.clear()
proc svgCacheSize*(): int = gCache.len

proc resetResvgForTests*() =
  ## Forget the library (a later picture loads it again, from
  ## `$RESVG_LIB_PATH` as it is then).
  gTried = false
  gLoadError = ""
  if gResvg.opt != nil and not gResvg.optDestroy.isNil: gResvg.optDestroy(gResvg.opt)
  gResvg = Resvg()
  gCache.clear()

# ---------------------------------------------------------------------------
# Rasterizing
# ---------------------------------------------------------------------------

proc unpremultiply(px: var string) =
  var i = 0
  while i + 3 < px.len:
    let a = ord(px[i + 3])
    if a == 0:
      px[i] = '\0'; px[i + 1] = '\0'; px[i + 2] = '\0'
    elif a < 255:
      for k in 0 .. 2:
        px[i + k] = chr(min(255, (ord(px[i + k]) * 255 + a div 2) div a))
    i += 4

proc rasterizeSvg*(source: string; maxW, maxH: int): SvgRaster =
  ## `source` as a picture at most `maxW` × `maxH` (and 2048 × 2048).
  if source.len > MaxSvgBytes:
    return svgError("SVG larger than 1 MiB")
  let issues = checkSvgSource(source)
  if issues.len > 0:
    return svgError("forbidden in SVG: " & issues[0].name)
  let bw = max(1, min(maxW, MaxSvgPixels))
  let bh = max(1, min(maxH, MaxSvgPixels))
  let key = sha256Hex(source) & ":" & $bw & "x" & $bh
  if gCache.hasKey(key):
    return SvgRaster(image: some(gCache[key]))
  if not loadResvg():
    return svgError(gLoadError)
  var tree: pointer = nil
  let err = gResvg.parse(source.cstring, uint(source.len), gResvg.opt, addr tree)
  if err != 0 or tree == nil:
    return svgError("resvg could not parse the SVG (error " & $err & ")")
  defer: gResvg.destroy(tree)
  let sz = gResvg.size(tree)
  if sz.width <= 0 or sz.height <= 0:
    return svgError("SVG without a size")
  let scale = min(1.0, min(float(bw) / float(sz.width), float(bh) / float(sz.height)))
  let w = max(1, int(ceil(float(sz.width) * scale)))
  let h = max(1, int(ceil(float(sz.height) * scale)))
  var px = newString(w * h * 4)
  gResvg.render(tree, ResvgTransform(a: cfloat(scale), d: cfloat(scale)), uint32(w), uint32(h),
                px.cstring)
  unpremultiply(px)
  var bytes = newSeq[byte](px.len)
  for i in 0 ..< px.len: bytes[i] = byte(ord(px[i]))
  let img = initRgbaImage(w, h, bytes)
  if gCache.len >= MaxCached: gCache.clear()
  gCache[key] = img
  SvgRaster(image: some(img))

proc registerSvgResvgAddon*(caps: var FastHtmlCapabilities) =
  ## Draw `<svg>` and `.svg` images with resvg. The library is loaded at
  ## the first picture; when it is missing, each SVG shows a card saying so.
  caps.svg = proc (svg: string; maxW, maxH: int): SvgRaster = rasterizeSvg(svg, maxW, maxH)
