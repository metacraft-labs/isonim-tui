## test_fasthtml_graphics — a FastHTML page as pictures: which way a terminal
## shows them, and the pictures themselves (docs/fasthtml.md, "Pictures"). How
## an app reads a page's files and puts the pictures on its screen is the app's
## to test.
##
## The real rich HTML renderer (layout engine, pure-Nim TrueType text from a
## font found on this machine, RGBA raster). A machine without a
## TrueType font fails the suite (set FASTHTML_FONT_DIR) rather than skipping it.
##
## falsifying_mutation: make `rasterizeFragment` return a blank picture (the
##   display list's background only) — "a rich page rasterizes" fails.
## falsifying_mutation: in `layoutPageHybrid`, serialize a subtree that holds
##   controls into the picture instead of descending into it — "the hybrid
##   split" fails.
## falsifying_mutation (FHA-AREQ17, tmux): in `chooseTier`, read
##   `TERM_PROGRAM` / `LC_TERMINAL` before `chooseUnderTmux` — the mosh and
##   no-client cases pick iTerm2.
## falsifying_mutation: make `showsSixel` skip a nested client's own
##   clients — "nested tmux" fails (Sixel).
## falsifying_mutation: in `overlayBytes`, send iTerm2 as one `iterm2Inline`
##   under tmux — "no picture escape is long enough" fails.
## negative_control: an empty fragment draws nothing (nil); the same picture
##   outside tmux is one escape over the limit.

import std/[base64, unittest, strutils, sequtils, sets]
import isonim_tui/fasthtml/[graphics, layout, dom, forms]
import isonim_tui/fasthtml/rich_html/[png, raster]

const RichPage = """<!doctype html>
<html><head><meta charset="utf-8"><title>Rollout</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script>
<style>.lead { color: #f59e0b; font-weight: 700; }</style></head>
<body>
<h1>Rollout plan</h1>
<p class="lead">The release train leaves on Thursday.</p>
<div class="ah-card"><p>Canary sends <strong>5%</strong> of traffic first; see
<a class="ah-file-ref" href="files/f-01-notes#L2-L3">the notes</a>.</p></div>
<table><tr><th>Strategy</th><th>Risk</th></tr>
<tr><td>Rolling</td><td>low</td></tr><tr><td>Canary</td><td>lowest</td></tr></table>
<figure class="ah-chart" data-ah-chart='{"type":"bar","x":["mon","tue","wed"],"series":[{"name":"errors","values":[3,7,5]}]}'><figcaption>Errors per day</figcaption></figure>
<p><img src="swatch.png" alt="swatch"></p>
<form class="ah-stack">
  <p>Pick a strategy and a region.</p>
  <fieldset><legend>Strategy</legend>
    <label><input type="radio" name="strategy" value="rolling" checked> Rolling</label>
    <label><input type="radio" name="strategy" value="canary"> Canary</label>
  </fieldset>
  <label for="region">Region</label>
  <input id="region" type="text" name="region" value="eu-1">
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""

let fonts = loadDefaultFontPack()
doAssert fonts.hasTrueType, "no TrueType font found: set FASTHTML_FONT_DIR to a directory with DejaVuSans.ttf"

proc cfgFor(tier: GraphicsTier; tmux = false): GraphicsConfig =
  GraphicsConfig(tier: tier, tmux: tmux, cellW: DefaultCellW, cellH: DefaultCellH,
                 theme: rtkDark, fonts: fonts)

proc swatchPng(): string =
  ## 24x12 pixels of magenta: a colour nothing else on the page uses.
  var px = newSeq[uint8](24 * 12 * 4)
  for i in 0 ..< 24 * 12:
    px[i * 4] = 255; px[i * 4 + 1] = 0; px[i * 4 + 2] = 255; px[i * 4 + 3] = 255
  encodePng(24, 12, px)

proc hasColour(img: RgbaImage; r, g, b: int; tol = 24): bool =
  for i in 0 ..< img.width * img.height:
    if abs(int(img.pixels[i * 4]) - r) <= tol and abs(int(img.pixels[i * 4 + 1]) - g) <= tol and
       abs(int(img.pixels[i * 4 + 2]) - b) <= tol:
      return true
  false

proc distinctColours(img: RgbaImage): int =
  var seen = initHashSet[int]()
  for i in 0 ..< img.width * img.height:
    seen.incl (int(img.pixels[i * 4]) shl 16) or (int(img.pixels[i * 4 + 1]) shl 8) or
              int(img.pixels[i * 4 + 2])
  seen.len

const
  SixelFeatures = "256,bpaste,clipboard,RGB,sixel,sync,title"
  PlainFeatures = "bpaste,ccolour,clipboard,hyperlinks,cstyle,focus,RGB,title"

proc underTmux(clients: seq[TmuxClient]; sixel = true; probed = true): GraphicsEnv =
  ## Inside tmux, with the stale environment the server was started from:
  ## an iTerm2 window, long gone.
  GraphicsEnv(term: "tmux-256color", termProgram: "iTerm.app", lcTerminal: "iTerm2",
              kittyWindowId: "", tmux: "/tmp/tmux-1/default,1,0", tmuxProbed: probed,
              tmuxSixel: sixel, tmuxClients: clients)

suite "FHA-AREQ17: the tier under tmux follows the attached clients":
  let iterm = TmuxClient(pid: 10, termname: "xterm-256color", termtype: "iTerm2 3.6.1",
                         features: SixelFeatures)
  let mosh = TmuxClient(pid: 11, termname: "xterm-256color", features: PlainFeatures, mosh: true)
  let nested = TmuxClient(pid: 12, termname: "tmux-256color", termtype: "tmux 3.8",
                          features: SixelFeatures, nested: true)
  let kitty = TmuxClient(pid: 13, termname: "xterm-kitty", termtype: "kitty(0.42.0)",
                         features: PlainFeatures)

  proc isMedia(c: (GraphicsTier, bool, string)): bool = c[0] == gtHalfBlock and c[1]

  test "only mosh clients: media mode (text prose, images and charts as half blocks)":
    check chooseGraphics(gmAuto, underTmux(@[mosh])).isMedia
    check "mosh" in chooseTier(gmAuto, underTmux(@[mosh]))[1]
    # A server's `terminal-features *:sixel` makes a mosh client claim Sixel: still mosh.
    var forced = mosh
    forced.features = SixelFeatures
    check chooseGraphics(gmAuto, underTmux(@[forced, mosh])).isMedia

  test "FHA-AREQ18: one Sixel client beside a stale mosh client: native Sixel":
    # tmux decodes the Sixel and sends it only to the client that shows it.
    let c = chooseGraphics(gmAuto, underTmux(@[iterm, mosh]))
    check c[0] == gtSixelNative and not c[1]
    check "not to the mosh clients" in c[2]
    check chooseGraphics(gmAuto, underTmux(@[mosh, mosh, iterm]))[0] == gtSixelNative
    # A tmux without Sixel support cannot: media mode then.
    check chooseGraphics(gmAuto, underTmux(@[iterm, mosh], sixel = false)).isMedia

  test "a client with the sixel feature: native Sixel, never passthrough":
    check chooseTier(gmAuto, underTmux(@[iterm])) == (gtSixelNative,
          "auto: under tmux, which draws Sixel for each of its clients")
    # A tmux built without Sixel cannot draw it: iTerm2's own images then.
    check chooseTier(gmAuto, underTmux(@[iterm], sixel = false))[0] == gtITerm2Direct
    # A client without the feature beside it: Sixel for the one that shows it.
    let plain = TmuxClient(pid: 14, termname: "xterm-256color", features: PlainFeatures)
    check chooseTier(gmAuto, underTmux(@[iterm, plain]))[0] == gtSixelNative
    check chooseGraphics(gmAuto, underTmux(@[plain])).isMedia

  test "direct iTerm2 outside tmux: iTerm2 images":
    check chooseTier(gmAuto, GraphicsEnv(term: "xterm-256color", termProgram: "iTerm.app",
                                         lcTerminal: "iTerm2"))[0] == gtITerm2Direct

  test "nested tmux: native Sixel when one of its own clients shows it, media when only mosh":
    check chooseTier(gmAuto, underTmux(@[nested]))[0] == gtSixelNative     # outer not read
    var viaITerm = nested
    viaITerm.outerProbed = true
    viaITerm.outer = @[iterm]
    check chooseTier(gmAuto, underTmux(@[viaITerm]))[0] == gtSixelNative
    var viaMosh = nested
    viaMosh.outerProbed = true
    viaMosh.outer = @[mosh]
    check chooseGraphics(gmAuto, underTmux(@[viaMosh])).isMedia
    var viaBoth = nested
    viaBoth.outerProbed = true
    viaBoth.outer = @[mosh, iterm]
    check chooseTier(gmAuto, underTmux(@[viaBoth]))[0] == gtSixelNative
    var detachedOuter = nested
    detachedOuter.outerProbed = true
    check chooseGraphics(gmAuto, underTmux(@[detachedOuter])).isMedia
    # A nested tmux never gets single-hop passthrough, whatever is behind it.
    var nestedKitty = TmuxClient(pid: 15, termname: "tmux-256color", termtype: "tmux 3.8",
                                 features: PlainFeatures, nested: true, outerProbed: true,
                                 outer: @[kitty])
    check chooseGraphics(gmAuto, underTmux(@[nestedKitty])).isMedia
    check chooseGraphics(gmAuto, underTmux(@[viaITerm], sixel = false)).isMedia

  test "Kitty clients: placeholders; no client, or tmux unreadable: media":
    check chooseTier(gmAuto, underTmux(@[kitty]))[0] == gtKittyPlaceholder
    check chooseTier(gmAuto, underTmux(@[kitty, mosh]))[0] != gtKittyPlaceholder
    check chooseGraphics(gmAuto, underTmux(@[])).isMedia
    check chooseGraphics(gmAuto, underTmux(@[iterm], probed = false)).isMedia
    # Explicit modes are the user's: kept under tmux too.
    check chooseTier(gmITerm2, underTmux(@[mosh]))[0] == gtITerm2Direct
    check chooseGraphics(gmMedia, underTmux(@[iterm])).isMedia
    check not chooseGraphics(gmHalfBlock, underTmux(@[mosh]))[1]   # whole-page half blocks

  test "list-clients output parsed, filtered to the app's sessions":
    let listing = "101\t$1\txterm-256color\tiTerm2 3.6.1\t" & SixelFeatures & "\n" &
                  "102\t$2\txterm-256color\t\t" & PlainFeatures & "\n" &
                  "103\t$1\ttmux-256color\ttmux 3.8\t" & SixelFeatures & "\n" &
                  "garbage\n"
    let cs = parseTmuxClients(listing, ["$1"])
    check cs.len == 2
    check cs[0].pid == 101 and cs[0].termtype == "iTerm2 3.6.1" and not cs[0].nested
    check cs[1].pid == 103 and cs[1].nested
    check parseTmuxClients(listing, []).len == 3

suite "FHA-M6: choosing the tier":
  test "explicit modes, auto detection, tmux's client terminal, and no font":
    let plain = GraphicsEnv(term: "xterm-256color")
    check chooseTier(gmOff, GraphicsEnv(kittyWindowId: "1", term: "xterm-kitty"))[0] == gtAsciiFallback
    check chooseTier(gmKitty, plain)[0] == gtKittyPlaceholder
    check chooseTier(gmKittyDirect, plain)[0] == gtKittyDirect
    check chooseTier(gmSixel, plain)[0] == gtSixelNative
    check chooseTier(gmITerm2, plain)[0] == gtITerm2Direct
    check chooseTier(gmUnicode, plain)[0] == gtUnicodeOctant
    check chooseTier(gmSextant, plain)[0] == gtUnicodeSextant
    check chooseTier(gmHalfBlock, plain)[0] == gtHalfBlock
    check chooseTier(gmAuto, plain)[0] == gtAsciiFallback
    check chooseTier(gmAuto, GraphicsEnv(term: "dumb"))[0] == gtAsciiFallback
    check chooseTier(gmAuto, GraphicsEnv(term: "xterm-kitty", kittyWindowId: "3"))[0] == gtKittyPlaceholder
    check chooseTier(gmAuto, GraphicsEnv(term: "xterm-ghostty", termProgram: "ghostty"))[0] ==
          gtKittyPlaceholder
    check chooseTier(gmAuto, GraphicsEnv(term: "xterm-256color", termProgram: "iTerm.app"))[0] ==
          gtITerm2Direct
    check chooseTier(gmAuto, GraphicsEnv(term: "foot"))[0] == gtSixelNative
    # Outside tmux, mosh shows no picture escape whatever LC_TERMINAL says.
    check chooseGraphics(gmAuto, GraphicsEnv(term: "xterm-256color", lcTerminal: "iTerm2",
                                             underMosh: true)) ==
          (gtHalfBlock, true, "auto: under mosh, which shows no picture escape: " &
                              "text, images and charts as half-block cells")
    # No pixel protocol: media mode on a 24-bit colour terminal, text otherwise.
    check chooseGraphics(gmAuto, GraphicsEnv(term: "xterm-256color", colorTerm: "truecolor"))[1]
    check chooseTier(gmAuto, GraphicsEnv(term: "xterm-256color", colorTerm: ""))[0] == gtAsciiFallback
    for s in ["auto", "kitty", "kitty-direct", "sixel", "iterm2", "unicode", "octant", "sextant",
              "halfblock", "media", "off"]:
      check parseGraphicsMode(s)[0]
    check not parseGraphicsMode("bogus")[0]
    # No TrueType font anywhere: every mode is text, and says why.
    let none = loadFontPack(["/nonexistent-font-dir"])
    check not none.hasTrueType
    let c = resolveGraphics(gmKitty, plain, none)
    check c.tier == gtAsciiFallback
    check "font" in c.reason
    check resolveGraphics(gmKitty, plain, fonts).tier == gtKittyPlaceholder

suite "FHA-M6: the page as pictures":
  test "a rich page rasterizes: typography, card, table, chart and the page's image":
    proc resolve(src: string): string =
      if src == "swatch.png": "data:image/png;base64," & encode(swatchPng()) else: ""
    let doc = parseHtml(RichPage)
    let blocks = layoutPageHybrid(doc, extractForm(doc), 99 * DefaultCellW,
                                  resolve)
    check blocks[0].kind == bkGraphic
    let cfg = cfgFor(gtKittyPlaceholder)
    let g = rasterizeFragment(cfg, blocks[0].html, doc.pageCss, 99, blocks[0].refs)
    doAssert g != nil
    check g.img.width == 99 * DefaultCellW
    check g.img.height == g.rows * DefaultCellH
    check g.rows >= 8
    check pixelVariance(g.img) > 200.0                 # not a blank rectangle
    check distinctColours(g.img) > 64                  # anti-aliased text, not two flat colours
    check g.img.hasColour(0x5e, 0xc4, 0xe8, tol = 4)   # the chart's bars
    check g.img.hasColour(255, 0, 255, tol = 4)        # the page's own PNG (swatch.png)
    check g.img.hasColour(0xf5, 0x9e, 0x0b, tol = 40)  # the page's CSS (.lead)
    # Negative control: an empty fragment draws nothing.
    check rasterizeFragment(cfg, "<p></p>", "", 40) == nil

  test "the hybrid split: pictures between native controls, in document order":
    let doc = parseHtml(RichPage)
    let form = extractForm(doc)
    let blocks = layoutPageHybrid(doc, form, 990)
    var kinds: seq[BlockKind] = @[]
    for b in blocks: kinds.add b.kind
    check kinds[0] == bkGraphic
    check bkRadioGroup in kinds
    check bkControl in kinds
    check kinds[^1] == bkSubmit
    check kinds.find(bkGraphic) < kinds.find(bkRadioGroup)
    check "<h1>Rollout plan</h1>" in blocks[0].html
    check "rh-card" in blocks[0].html
    check blocks[0].refs == @[("ah-ref-0", "files/f-01-notes#L2-L3")]
    for b in blocks:
      if b.kind == bkGraphic:
        check "<input" notin b.html and "<button" notin b.html
    # The legend and the paragraph inside the form are drawn too.
    check blocks.anyIt(it.kind == bkGraphic and "Pick a strategy" in it.html)
    # A <label for> is printed with its control, never in a picture.
    check not blocks.anyIt(it.kind == bkGraphic and "Region" in it.html)

suite "FHA-M6: pictures on the wire":
  test "under tmux no picture escape is long enough for tmux to cut it into text":
    # tmux drops an escape that has not ended five seconds after it began, or
    # that is longer than its input buffer. A picture of noise packs badly.
    const cols = 100
    const rows = 40
    let (w, h) = (cols * DefaultCellW, rows * DefaultCellH)
    var px = newSeq[uint8](w * h * 4)
    var x = 1'u32
    for i in 0 ..< px.len:
      x = x xor (x shl 13); x = x xor (x shr 17); x = x xor (x shl 5)
      px[i] = if i mod 4 == 3: 255'u8 else: uint8(x and 255)
    let g = PageGraphic(img: initRgbaImage(w, h, px), cols: cols, rows: rows)
    let slice = GraphicSlice(g: g, first: 0, n: rows, screenRow: 2, screenCol: 0)
    proc longest(bytes: string): int =
      ## The longest run from one ESC-started sequence to its end.
      for part in bytes.split("\x1b7"): result = max(result, part.len)

    let sixel = cfgFor(gtSixelNative, tmux = true).overlayBytes(@[slice])
    check hasSixel(sixel)
    check "\x1bPtmux;" notin sixel                       # native: tmux decodes it
    check sixel.count("\x1b7\x1b[") > 3                  # bands, each at its own cell
    check sixel.longest <= MaxEscapeBytes + 64
    check "\x1b7\x1b[3;1H\x1bP" in sixel                 # the first at the slice's row

    let parts = cfgFor(gtITerm2Direct, tmux = true).overlayBytes(@[slice])
    check "\x1bPtmux;\x1b\x1b]1337;MultipartFile=inline=1;" in parts
    check "]1337;File=" notin parts                      # never one escape for the picture
    check parts.count("]1337;FilePart=") > 3
    for part in parts.split("\x1bPtmux;"): check part.len <= MaxEscapeBytes + 64
    # Negative control: outside tmux it is one escape, far over the limit.
    let whole = cfgFor(gtITerm2Direct).overlayBytes(@[slice])
    check "]1337;File=" in whole and whole.len > MaxEscapeBytes

    let png = encodePng(w, h, px)
    let up = kittyUpload(png, 7, cols, rows, virtual = true, tmux = true)
    check up.count("\x1bPtmux;") > 3
    for part in up.split("\x1bPtmux;"): check part.len <= MaxEscapeBytes
