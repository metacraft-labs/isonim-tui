## widgets/image.nim — Tier-2 `Image` widget (M14).
##
## First-class terminal-graphics widget. Consumes `nim_termctl`'s L3
## image-emit API: detects supported protocols at construction
## (Kitty / iTerm2 / Sixel / text-fallback) via
## `detectImageSupport()`, picks the best supported encoder, and
## emits the byte payload to the harness driver. Hot-reload of `src`
## triggers `deleteImage(oldId)` (Kitty) followed by a fresh
## emission.
##
## Tests can drive this without a real terminal: the harness's
## `bytesEmitted` records every `writeRaw` call, so assertions can
## check the protocol-specific opening sequence (`\x1b_G` for Kitty,
## `\x1b]1337` for iTerm2, etc.). For protocol selection in tests,
## `setSupportOverride()` lets the test pin the detection result.
##
## Layout: the widget reserves `widthCells × heightCells` of the
## terminal grid via blank cells; the actual graphics overlay is
## emitted as a write-out side-channel which a real terminal
## interprets as the image.
##
## Charter §1: every public type is a value object; the widget handle
## is a `ref` so callers can mutate state directly.

import ../renderer
import ./borders
import nim_termctl/image as termctlImage

when not declared(termctlImage.TerminalCaps):
  import std/[os, strutils]

# ----------------------------------------------------------------------------
# Re-export the L3 types that callers need so user code can import
# `isonim_tui` and have `Image`, `ImageProtocols`, `detectImageSupport`,
# etc. without reaching into `nim_termctl` directly.
# ----------------------------------------------------------------------------

export termctlImage.Image, termctlImage.ImageId, termctlImage.ImageFormat,
       termctlImage.SourceFormat, termctlImage.ImagePlacement,
       termctlImage.ImageProtocols, termctlImage.detectImageSupport,
       termctlImage.drawImage, termctlImage.deleteImage,
       termctlImage.emitITerm2Inline, termctlImage.emitKittyChunked

when declared(termctlImage.TerminalCaps):
  export termctlImage.TerminalCaps, termctlImage.GraphicsTier,
         termctlImage.ProbeEnv, termctlImage.ProbeResponse,
         termctlImage.ImageCropRect, termctlImage.SixelPaletteMode,
         termctlImage.FocusThrottleState,
         termctlImage.detectTerminalCapabilities,
         termctlImage.negotiateTerminalCaps,
         termctlImage.describeGraphicsCaps,
         termctlImage.drawImageForCaps,
         termctlImage.wrapSyncOutput,
         termctlImage.initFocusThrottle,
         termctlImage.onFocusEvent,
         termctlImage.shouldPauseAnimation,
         termctlImage.isCursorAnchored

# ----------------------------------------------------------------------------
# Types
# ----------------------------------------------------------------------------

type
  ImageEmittedProtocol* = enum
    ipNone        ## Text fallback only.
    ipKitty
    ipITerm2
    ipSixel

  ImageViewportCrop* = object
    ## Visible viewport clip window in source pixels (0-based).
    ## `width <= 0` or `height <= 0` renders the uncropped full image.
    x*, y*, width*, height*: int

  ImageWidget* = ref object
    renderer*: TerminalRenderer
    node*: TerminalNode
    src*: termctlImage.Image
    placement*: termctlImage.ImagePlacement
    crop*: ImageViewportCrop          ## Active scroll/viewport clip rectangle.
    occluded*: bool                   ## True while overlapped by a floating modal.
    widthCells*: int
    heightCells*: int
    protocols*: termctlImage.ImageProtocols
    chosen*: ImageEmittedProtocol     ## Picked protocol for `src`.
    lastImageId*: termctlImage.ImageId
    nextImageId*: uint32              ## Counter for Kitty image ids.
    lastEmittedBytes*: string         ## Most recent emit payload (for tests).
    deleteSequence*: string           ## Most recent delete payload.
    lastCacheKey*: uint64             ## Content+crop+tier cache key.
    cacheHits*: int                   ## Number of 0ms cache hits on unchanged repaint.
    when declared(termctlImage.TerminalCaps):
      caps*: termctlImage.TerminalCaps
      hasCaps*: bool

# ----------------------------------------------------------------------------
# Override hook so tests can pin the detected protocol set without
# mutating the host environment.
# ----------------------------------------------------------------------------

var imageSupportOverride {.threadvar.}: termctlImage.ImageProtocols
var imageSupportOverrideSet {.threadvar.}: bool

proc setSupportOverride*(p: termctlImage.ImageProtocols) =
  ## Pin the L3 capability detection to the given protocol set. Used
  ## by tests that want to exercise specific encoder paths.
  imageSupportOverride = p
  imageSupportOverrideSet = true

proc clearSupportOverride*() =
  imageSupportOverrideSet = false

proc detectSupport(): termctlImage.ImageProtocols =
  ## Capability detection that honours the test-set override.
  if imageSupportOverrideSet: return imageSupportOverride
  termctlImage.detectImageSupport()

# ----------------------------------------------------------------------------
# Tree builder
# ----------------------------------------------------------------------------

proc clearTreeChildren(r: TerminalRenderer; node: TerminalNode) =
  while node.children.len > 0:
    let c = node.children[0]
    r.removeChild(node, c)

proc emitRow(r: TerminalRenderer; parent: TerminalNode;
             text: string; color: string = "") =
  let box = r.createElement("div")
  if color.len > 0:
    r.setStyle(box, "color", color)
  r.appendChild(box, r.createTextNode(text))
  r.appendChild(parent, box)

proc renderTree*(w: ImageWidget) =
  ## Reserve `widthCells x heightCells` cells in the layout. The
  ## actual graphics payload is emitted as a side-channel via
  ## `lastEmittedBytes`; tests inspect it to confirm protocol
  ## selection. The reserved area renders as `[image WxH]` in the
  ## text-fallback case and as blanks otherwise (so a real terminal
  ## sees an empty rectangle the graphics layer fills in).
  let r = w.renderer
  clearTreeChildren(r, w.node)
  if w.chosen == ipNone:
    let label = "[image " & $w.widthCells & "x" & $w.heightCells & "]"
    let body = padOrTruncate(label, w.widthCells)
    emitRow(r, w.node, body)
    for _ in 1 ..< w.heightCells:
      emitRow(r, w.node, spaces(w.widthCells))
  else:
    for _ in 0 ..< w.heightCells:
      emitRow(r, w.node, spaces(w.widthCells))

# ----------------------------------------------------------------------------
# Protocol selection
# ----------------------------------------------------------------------------

proc pickProtocol(p: termctlImage.ImageProtocols;
                  preferred: termctlImage.ImageFormat
                  ): ImageEmittedProtocol =
  ## Mirror of nim_termctl's drawImage selection logic. Caller's
  ## preferred encoder wins iff supported; otherwise we fall back in
  ## the order Kitty > iTerm2 > Sixel > none.
  case preferred
  of termctlImage.ifKitty:
    if p.kitty: return ipKitty
  of termctlImage.ifITerm2:
    if p.iterm2: return ipITerm2
  of termctlImage.ifSixel:
    if p.sixel: return ipSixel
  of termctlImage.ifAuto:
    discard
  if p.kitty:  return ipKitty
  if p.iterm2: return ipITerm2
  if p.sixel:  return ipSixel
  ipNone

# ----------------------------------------------------------------------------
# Viewport cropping & emission
# ----------------------------------------------------------------------------

proc sliceImageRgba(src: termctlImage.Image;
                    crop: ImageViewportCrop): termctlImage.Image =
  ## Crop an RGBA `Image` to the visible viewport intersection `[x..x+w) x [y..y+h)`.
  ## Non-RGBA or uncropped images pass through unchanged.
  if src.format != termctlImage.sfRgba or crop.width <= 0 or crop.height <= 0 or
     src.width <= 0 or src.height <= 0 or src.bytes.len < src.width * src.height * 4:
    return src
  let x0 = max(0, crop.x)
  let y0 = max(0, crop.y)
  let x1 = min(src.width, crop.x + crop.width)
  let y1 = min(src.height, crop.y + crop.height)
  if x1 <= x0 or y1 <= y0:
    return termctlImage.Image(bytes: @[], format: src.format,
                              width: 0, height: 0,
                              preferredFormat: src.preferredFormat)
  let outW = x1 - x0
  let outH = y1 - y0
  var cropped = newSeq[byte](outW * outH * 4)
  for row in 0 ..< outH:
    let srcOff = ((y0 + row) * src.width + x0) * 4
    let dstOff = row * outW * 4
    for i in 0 ..< outW * 4:
      cropped[dstOff + i] = src.bytes[srcOff + i]
  termctlImage.Image(bytes: cropped, format: src.format,
                     width: outW, height: outH,
                     preferredFormat: src.preferredFormat)

proc computeRenderKey(w: ImageWidget): uint64 =
  var h: uint64 = 14695981039346656037'u64
  for b in w.src.bytes:
    h = (h xor uint64(b)) * 1099511628211'u64
  for v in [w.src.width, w.src.height, ord(w.src.format), ord(w.chosen),
            w.crop.x, w.crop.y, w.crop.width, w.crop.height,
            w.widthCells, w.heightCells, ord(w.occluded)]:
    h = (h xor uint64(v)) * 1099511628211'u64
  when declared(termctlImage.TerminalCaps):
    if w.hasCaps:
      h = (h xor uint64(ord(w.caps.tier))) * 1099511628211'u64
  h

proc emitImage(w: ImageWidget): string =
  ## Build (but don't yet write) the protocol-specific byte sequence
  ## for the current `src`, honouring viewport slicing and modal occlusion.
  when declared(termctlImage.TerminalCaps):
    if w.hasCaps:
      let exempt = w.caps.tier in {
        termctlImage.gtKittyPlaceholder,
        termctlImage.gtUnicodeOctant,
        termctlImage.gtUnicodeSextant,
        termctlImage.gtUnicodeHalfBlock,
        termctlImage.gtAsciiFallback
      }
      if w.occluded and not exempt:
        return ""
      var pl = w.placement
      if pl.cols <= 0: pl.cols = w.widthCells
      if pl.rows <= 0: pl.rows = w.heightCells
      if uint32(pl.id) == 0'u32 and uint32(w.lastImageId) != 0'u32:
        pl.id = w.lastImageId
      let c = termctlImage.ImageCropRect(
        x: w.crop.x, y: w.crop.y, width: w.crop.width, height: w.crop.height
      )
      return termctlImage.drawImageForCaps(w.src, w.caps, pl, c)

  if w.occluded:
    return ""
  let eff = sliceImageRgba(w.src, w.crop)
  if eff.format == termctlImage.sfRgba and (eff.width <= 0 or eff.height <= 0):
    return ""
  case w.chosen
  of ipKitty:
    let id = uint32(w.lastImageId)
    try:
      return termctlImage.emitKittyChunked(eff, id)
    except termctlImage.ImageNotImplementedDefer:
      # Sixel/RGBA passthrough not shipped yet — caller will fall back.
      return ""
  of ipITerm2:
    return termctlImage.emitITerm2Inline(eff)
  of ipSixel:
    # Sixel carries pixels, so nim-termctl draws only an RGBA source
    # (`sfRgba`) and refuses an encoded one (PNG, JPEG, GIF) with
    # `ImageError`. This widget does not decode images, so an encoded
    # source emits nothing on a Sixel-only terminal; `chosen` still
    # reports Sixel. Older nim-termctl raised `ImageNotImplementedDefer`
    # for every source.
    if eff.format != termctlImage.sfRgba:
      return ""
    try:
      return termctlImage.emitSixel(eff)
    except termctlImage.ImageNotImplementedDefer:
      return ""
  of ipNone:
    return ""

# ----------------------------------------------------------------------------
# Construction
# ----------------------------------------------------------------------------

proc newImageWidget*(renderer: TerminalRenderer;
                     src: termctlImage.Image;
                     widthCells: int = 8;
                     heightCells: int = 4;
                     placement: termctlImage.ImagePlacement =
                       termctlImage.ImagePlacement()): ImageWidget =
  let node = renderer.createElement("div")
  renderer.setAttribute(node, "data-widget", "image")
  renderer.setAttribute(node, "class", "image")
  let p = detectSupport()
  let chosen = pickProtocol(p, src.preferredFormat)
  let w = ImageWidget(
    renderer: renderer, node: node,
    src: src, placement: placement,
    widthCells: max(1, widthCells),
    heightCells: max(1, heightCells),
    protocols: p, chosen: chosen,
    lastImageId: termctlImage.ImageId(0),
    nextImageId: 1,
    lastEmittedBytes: "",
    deleteSequence: "")
  renderer.setAttribute(node, "data-protocol", $chosen)
  w.renderTree()
  # Initial emit so the side-channel byte stream reflects mount.
  if chosen == ipKitty:
    w.lastImageId = termctlImage.ImageId(w.nextImageId)
    inc w.nextImageId
  w.lastEmittedBytes = w.emitImage()
  w.lastCacheKey = w.computeRenderKey()
  w

proc setViewportCrop*(w: ImageWidget; crop: ImageViewportCrop) =
  ## Update the visible scroll/viewport clip rectangle. Identical crops hit
  ## the content-hash cache (0 ms re-encode); changed crops re-slice and emit
  ## ONLY the visible pixel intersection.
  w.crop = crop
  let key = w.computeRenderKey()
  if key == w.lastCacheKey:
    inc w.cacheHits
    return
  w.lastCacheKey = key
  w.lastEmittedBytes = w.emitImage()

proc setOccluded*(w: ImageWidget; occluded: bool) =
  ## Modal / floating overlay collision contract (Spec §5.4): temporarily
  ## suspend cursor-anchored image slots while a modal overlaps them, and
  ## restore cleanly on dismissal. Tier-1 KittyPlaceholders (z=-1) and
  ## Unicode mosaics naturally layer beneath modals without suspension.
  if w.occluded == occluded:
    return
  w.occluded = occluded
  if occluded and w.chosen == ipKitty and uint32(w.lastImageId) != 0'u32:
    when declared(termctlImage.TerminalCaps):
      if not (w.hasCaps and w.caps.tier == termctlImage.gtKittyPlaceholder):
        w.deleteSequence = termctlImage.deleteImage(w.lastImageId)
    else:
      w.deleteSequence = termctlImage.deleteImage(w.lastImageId)
  else:
    w.deleteSequence = ""
  w.lastCacheKey = w.computeRenderKey()
  w.lastEmittedBytes = w.emitImage()

when declared(termctlImage.TerminalCaps):
  proc newImageWidgetForCaps*(renderer: TerminalRenderer;
                              src: termctlImage.Image;
                              caps: termctlImage.TerminalCaps;
                              widthCells: int = 8;
                              heightCells: int = 4;
                              placement: termctlImage.ImagePlacement =
                                termctlImage.ImagePlacement()): ImageWidget =
    ## Construct an `ImageWidget` bound to negotiated 7-tier `TerminalCaps`
    ## (from `detectTerminalCapabilities()`).
    let node = renderer.createElement("div")
    renderer.setAttribute(node, "data-widget", "image")
    renderer.setAttribute(node, "class", "image")
    let chosen = case caps.tier
      of termctlImage.gtKittyPlaceholder, termctlImage.gtKittyDirect: ipKitty
      of termctlImage.gtITerm2Direct: ipITerm2
      of termctlImage.gtSixelNative: ipSixel
      else: ipNone
    let protos = termctlImage.ImageProtocols(
      kitty: caps.kittyPlaceholders or caps.kittyDirect or caps.kittyPassthrough,
      iterm2: caps.iterm2Native,
      sixel: caps.sixelConfirmed
    )
    let w = ImageWidget(
      renderer: renderer, node: node,
      src: src, placement: placement,
      widthCells: max(1, widthCells),
      heightCells: max(1, heightCells),
      protocols: protos, chosen: chosen,
      lastImageId: termctlImage.ImageId(0),
      nextImageId: 1,
      lastEmittedBytes: "",
      deleteSequence: "",
      caps: caps,
      hasCaps: true
    )
    renderer.setAttribute(node, "data-protocol", $caps.tier)
    w.renderTree()
    if chosen == ipKitty:
      w.lastImageId = termctlImage.ImageId(w.nextImageId)
      inc w.nextImageId
    w.lastEmittedBytes = w.emitImage()
    w.lastCacheKey = w.computeRenderKey()
    w

# ----------------------------------------------------------------------------
# `--diagnose-graphics` CLI helper (Spec §6)
# ----------------------------------------------------------------------------

proc diagnoseGraphics*(runProbe: bool = false): string =
  ## Return a human-readable diagnostics report describing detected terminal
  ## graphics capabilities, topology, cell geometry, and tmux remediation tips.
  when declared(termctlImage.TerminalCaps):
    let caps = termctlImage.detectTerminalCapabilities(runProbe = runProbe)
    termctlImage.describeGraphicsCaps(caps)
  else:
    let p = termctlImage.detectImageSupport()
    let term = getEnv("TERM")
    let termProgram = getEnv("TERM_PROGRAM")
    let tmuxEnv = getEnv("TMUX")
    let overrideEnv = getEnv("ISONIM_TUI_GRAPHICS")
    var lines = @[
      "IsoNim-TUI Graphics Capabilities",
      "  TERM / TERM_PROGRAM: " & term & " / " & termProgram,
      "  Multiplexer:         " & (if tmuxEnv.len > 0: "tmux" else: "none"),
      "  Protocols:           kitty=" & $p.kitty & " iterm2=" & $p.iterm2 &
        " sixel=" & $p.sixel,
      "  Override:            " & (if overrideEnv.len > 0: overrideEnv else: "auto")
    ]
    if tmuxEnv.len > 0 and not (p.kitty or p.sixel or p.iterm2):
      lines.add "  Remediation Tip:     Add `set -as terminal-features \",tmux*:sixel\"` and `set -g allow-passthrough on` to ~/.tmux.conf."
    lines.join("\n")

proc handleDiagnoseGraphicsFlag*(args: openArray[string];
                                 runProbe: bool = false):
    tuple[handled: bool, output: string] =
  ## Inspect CLI arguments for `--diagnose-graphics`. When present, returns
  ## `(handled: true, output: diagnoseGraphics(runProbe))` so apps can print
  ## the diagnostic report and exit cleanly before entering alt-screen.
  for a in args:
    if a == "--diagnose-graphics":
      return (true, diagnoseGraphics(runProbe))
  (false, "")

# ----------------------------------------------------------------------------
# Hot-reload of `src`
# ----------------------------------------------------------------------------

proc setSrc*(w: ImageWidget; newSrc: termctlImage.Image) =
  ## Replace the source image. For Kitty, emit a delete-by-id for the
  ## previously-emitted image, then emit a fresh chunk. For iTerm2 and
  ## Sixel, emit the new bytes directly (those protocols have no
  ## persistent registry the way Kitty does).
  if w.chosen == ipKitty and uint32(w.lastImageId) != 0:
    w.deleteSequence = termctlImage.deleteImage(w.lastImageId)
  else:
    w.deleteSequence = ""
  w.src = newSrc
  let p = detectSupport()
  w.protocols = p
  w.chosen = pickProtocol(p, newSrc.preferredFormat)
  w.renderer.setAttribute(w.node, "data-protocol", $w.chosen)
  if w.chosen == ipKitty:
    w.lastImageId = termctlImage.ImageId(w.nextImageId)
    inc w.nextImageId
  else:
    w.lastImageId = termctlImage.ImageId(0)
  w.lastEmittedBytes = w.emitImage()
  w.lastCacheKey = w.computeRenderKey()
  w.renderTree()

# ----------------------------------------------------------------------------
# Test introspection helpers
# ----------------------------------------------------------------------------

proc emittedBytes*(w: ImageWidget): string {.inline.} = w.lastEmittedBytes
proc deleteBytes*(w: ImageWidget): string {.inline.} = w.deleteSequence
proc protocol*(w: ImageWidget): ImageEmittedProtocol {.inline.} = w.chosen
proc currentImageId*(w: ImageWidget): termctlImage.ImageId {.inline.} =
  w.lastImageId

proc imageHash*(w: ImageWidget): uint64 =
  ## Stable hash over `src.bytes` so tests can compare an image's
  ## logical content across protocol selections.
  var h: uint64 = 14695981039346656037'u64
  for b in w.src.bytes:
    h = (h xor uint64(b)) * 1099511628211'u64
  h

proc id*(w: ImageWidget): int {.inline.} = w.node.id
