## test_fasthtml_ask_tui_graphics — FHA-M6: a FastHTML question's content
## drawn as pictures in the terminal, its form controls kept as interactive
## text widgets (docs/fasthtml-ask.md, "Graphics in the terminal").
##
## The real stack: the real rich HTML renderer (layout engine, pure-Nim
## TrueType text from a font found on this machine, RGBA raster), the real
## isonim-tui harness and compositor, the real state directory and send
## queue. Only the clock is the `FakeClock`. A machine without a TrueType
## font fails the suite (set FASTHTML_FONT_DIR) rather than skipping it.
##
## falsifying_mutation: make `rasterizeFragment` return a blank picture (the
##   display list's background only) — "a rich page rasterizes" fails (no
##   variance, no image / SVG colours).
## falsifying_mutation: make `chooseTier` ignore `gmOff` (fall through to
##   detection, forced to Kitty here by the environment) — "off" fails.
## falsifying_mutation: drop the Kitty upload in `AskTui.paint` — "Kitty
##   placeholders" fails (no `ESC _ G a=T,U=1`).
## falsifying_mutation: in `layoutPageHybrid`, serialize a subtree that holds
##   controls into the picture instead of descending into it — the form's
##   widgets disappear and "the form under the pictures" fails.
## falsifying_mutation: leave the pixel width out of `rasterKey` — "resize"
##   fails (the old picture is reused at the new width).
## falsifying_mutation (FHA-AREQ17, tmux): in `chooseTier`, read
##   `TERM_PROGRAM` / `LC_TERMINAL` before `chooseUnderTmux` — the mosh and
##   no-client cases pick iTerm2.
## falsifying_mutation: make `showsSixel` skip a nested client's own
##   clients — "nested tmux … text when one is mosh" fails (Sixel).
## falsifying_mutation: in `overlayBytes`, send iTerm2 as one `iterm2Inline`
##   under tmux — "no picture escape is long enough" fails (one escape far
##   over `MaxEscapeBytes`, a `File=`).
## vacuity_guard: every escape check first asserts the picture exists and
##   is on screen; every "none" check is preceded by the same scanner
##   finding the sequence in a stream known to carry one.
## negative_control: an empty fragment draws nothing (nil); `--graphics=off`
##   paints the semantic text renderer's rows and no escape at all.

import std/[base64, unittest, json, os, strutils, sequtils, options, times, sets]
from std/unicode import runes
import isonim_tui except GraphicsTier, gtKittyPlaceholder, gtKittyDirect, gtSixelNative, gtITerm2Direct, gtUnicodeOctant, gtUnicodeSextant, gtAsciiFallback  # nim-termctl's tiers; this suite means fasthtml/graphics'
import isonim_tui/events
import isonim_tui/text/width
import isonim_tui/fasthtml/[graphics, layout, dom, forms]
import isonim_tui/fasthtml/capabilities
import isonim_tui/fasthtml/rich_html/[png, raster]
import isonim_tui/fasthtml/ask/[store, core, tui]
import ./fasthtml_ask_fixtures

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

const PlainPage = """<!doctype html>
<html><head><meta charset="utf-8"><title>Cache</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body>
<h1>Cache size</h1>
<div class="ah-card"><p>The importer keeps <strong>256</strong> entries.</p></div>
<form class="ah-stack">
  <label for="region">Region</label>
  <input id="region" type="text" name="region" value="eu-1">
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""
  ## No chart: its HTML does not depend on the width, so only the raster
  ## key's pixel width can tell two widths apart.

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

proc setup(name: string; tier: GraphicsTier; rows = 40; cols = 100; tmux = false;
           html = RichPage): (string, AskCore, AskTui, FakeClock) =
  let dir = freshDir(name)
  let qdir = addQuestion(dir, "q-001", "Rollout plan", html = html,
                         createdAt = "2026-12-16T10:00:00Z",
                         extra = %*{"referenced_files": [
                           {"id": "f-01-notes", "label": "notes.md", "origin": "host-x:~/notes.md",
                            "rev": "abc1234", "kind": "file", "src": "files/f-01-notes", "size": 30,
                            "truncated": false, "lines": [2, 3]}]})
  writeFile(qdir / "swatch.png", swatchPng())
  createDir(qdir / "files")
  writeFile(qdir / "files" / "f-01-notes", "line one\nline two\nline three\nline four\n")
  let clock = newFakeClock()
  let core = newAskCore(initStore(dir), 3, nil, clock.fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(cols, rows), core, "http://example.test/t/abc/", dir,
                    cfgFor(tier, tmux))
  t.paint()
  (dir, core, t, clock)

proc rowOf(t: AskTui; needle: string): int =
  for i, r in t.screenText:
    if needle in r: return i
  -1

proc colOf(t: AskTui; row: int; needle: string): int =
  let s = t.screenText[row]
  let b = s.find(needle)
  if b < 0: return -1
  displayWidth(s[0 ..< b])

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)

proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc click(t: AskTui; row, col: int) =
  t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
  t.paint()

proc clickText(t: AskTui; needle: string; offset = 0) =
  let r = t.rowOf(needle)
  doAssert r >= 0, "not on screen: " & needle & "\n" & t.screenText.join("\n")
  t.click(r, t.colOf(r, needle) + offset)

proc graphicRows(t: AskTui): seq[ScreenRow] =
  for sr in t.screenRows:
    if sr.kind == vrGraphic: result.add sr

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

template answerAfterSend(core: AskCore; clock: FakeClock; dir: string): JsonNode =
  clock.advance(3.5)
  core.tick()
  parseFile(dir / "answers" / "q-001.json")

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
    # m4's `terminal-features *:sixel` makes a mosh client claim Sixel: still mosh.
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
    let (_, _, t, _) = setup("gfx-raster", gtKittyPlaceholder)
    let pics = t.pictures
    check pics.len >= 1                          # the content before the radios (form text included)
    let g = pics[0]
    check g.img.width == (100 - 1) * DefaultCellW
    check g.img.height == g.rows * DefaultCellH
    check g.rows >= 8
    check pixelVariance(g.img) > 200.0           # not a blank rectangle
    check distinctColours(g.img) > 64            # anti-aliased text, not two flat colours
    check g.img.hasColour(0x5e, 0xc4, 0xe8, tol = 4)   # the chart's bars (an SVG chart)
    check g.img.hasColour(255, 0, 255, tol = 4)        # the page's own PNG (swatch.png)
    check g.img.hasColour(0xf5, 0x9e, 0x0b, tol = 40)  # the page's CSS (.lead)
    # Negative control: an empty fragment draws nothing.
    check rasterizeFragment(cfgFor(gtKittyPlaceholder), "<p></p>", "", 40) == nil

  test "the pictures of a page share one limit; over it the page is text":
    # Controls divide a page into pictures. Two of these fit on their own (a
    # little over half of the limit each) and not together.
    let px = MaxCanvasBytes div 4 div ((100 - 1) * DefaultCellW) * 11 div 20
    proc page(parts: int): string =
      result = "<form>"
      for i in 1 .. parts:
        result.add "<div style=\"height:" & $px & "px;background-color:#123456\">part " & $i &
          "</div><input type=\"text\" name=\"f" & $i & "\">"
      result.add "</form>"
    let (_, _, one, _) = setup("gfx-one-tall", gtKittyPlaceholder, html = page(1))
    check not one.rasterFailed
    check one.pictures.len >= 1
    let (_, twoCore, two, _) = setup("gfx-two-tall", gtKittyPlaceholder, html = page(2))
    check two.rasterFailed
    check two.pictures.len == 0
    check two.rowOf("part 2") >= 0
    # What is kept to send a picture counts for all questions together.
    check one.heldPictureBytes > one.pictures[0].img.pixels.len
    # And it says so; a page that fits does not.
    check two.anyRow(OverBudgetNote[0 ..< 60])
    check not one.anyRow(OverBudgetNote[0 ..< 20])
    # Built again as it is, it is not drawn again to find out the same.
    let (drawn, built) = (two.rasterCount, two.buildCount)
    twoCore.currentQuestion.comments.add %*{"id": "c-1", "text": "a message", "by": "asker"}
    two.paint()
    check two.buildCount == built + 1
    check two.rasterFailed
    check two.rasterCount == drawn
    # Another terminal is another chance: the part that did not fit is tried.
    two.setGraphics(two.gfx)
    two.paint()
    check two.rasterCount == drawn + 1

  test "the limit of a page counts its pixels, not what sends them":
    let px = MaxCanvasBytes div 4 div ((100 - 1) * DefaultCellW) div 2 - 400
    var html = "<form>"
    for i in 1 .. 2:
      html.add "<div style=\"height:" & $px & "px;background-color:#123456\">part " & $i &
        "</div><input type=\"text\" name=\"f" & $i & "\">"
    let (_, _, t, _) = setup("gfx-pixels", gtKittyPlaceholder, html = html & "</form>")
    check not t.rasterFailed
    check t.pictures.len >= 2
    check t.heldPictureBytes > MaxCanvasBytes
    var pixels = 0
    for g in t.pictures: pixels += g.img.pixels.len
    check pixels <= MaxCanvasBytes

  test "a picture that is kept counts like one that is drawn":
    # The same first part twice, alone and with a second one after it: it is
    # taken from the cache the second time, and the page is over the limit.
    proc part(style: string; n: int): string =
      "<div style=\"display:flex;height:3000px\">" & repeat("<p style=\"" & style & "\"></p>", n) & "</div>"
    # Each of these borders covers the canvas, for more than half of the work.
    const border = "flex-basis:0;flex-grow:1;border:20000px solid #123456;border-radius:1px;" &
                   "margin-top:-10000px;margin-bottom:-30000px"
    let canvas = (100 - 1) * DefaultCellW * 3000
    let half = MaxPageWork div canvas * 11 div 20
    let px = MaxCanvasBytes div 4 div ((100 - 1) * DefaultCellW) * 11 div 20
    for (name, first) in {"work": part(border, half),
                          "canvas": "<div style=\"height:" & $px & "px;background-color:#123456\">x</div>"}:
      checkpoint name
      let one = "<form>" & first & "<input type=\"text\" name=\"a\"></form>"
      let two = "<form>" & first & "<input type=\"text\" name=\"a\">" & first.replace("#123456", "#654321") &
        "<input type=\"text\" name=\"b\"></form>"
      let (dir, core, t, _) = setup("gfx-kept-" & name, gtKittyPlaceholder, html = one)
      check not t.rasterFailed
      let drawn = t.rasterCount
      discard addQuestion(dir, "q-001", "Rollout plan", html = two,
                          createdAt = "2026-12-16T10:00:00Z", extra = %*{"revision": 2})
      core.rescan()
      t.paint()
      check t.rasterFailed
      check t.rasterCount == drawn + 1    # the first part was not drawn again

  test "the add-ons draw one page's pictures within one limit":
    let dir = freshDir("gfx-addons")
    let qdir = addQuestion(dir, "q-001", "Maps", createdAt = "2026-12-16T10:00:00Z", html = "<form>" &
      repeat("<svg width=\"9000\" height=\"9000\"><title>map</title></svg>", 20) &
      "<video src=\"a.mp4\" poster=\"p.png\" controls></video>" &
      "<input type=\"text\" name=\"a\"></form>")
    writeFile(qdir / "p.png", swatchPng())
    var drawn, posters = 0
    var caps = FastHtmlCapabilities()
    caps.svg = proc (svg: string; maxW, maxH: int): SvgRaster =
      inc drawn
      SvgRaster(image: some(initRgbaImage(2048, 2048, newSeq[uint8](2048 * 2048 * 4))))
    caps.video = VideoAddon(name: "video",
      probe: proc (path: string): MediaInfo = MediaInfo(),
      poster: proc (path: string; maxW, maxH: int): SvgRaster =
        inc posters
        svgError("none"))
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    var cfg = cfgFor(gtKittyPlaceholder)
    cfg.textProse = true
    let t = newAskTui(newTerminalTestHarness(100, 60), core, "http://example.test/t/abc/", dir, cfg, caps)
    t.paint()
    let fit = MaxPageDrawnBytes div (2048 * 2048 * 4)
    check drawn == fit + 1
    check posters == 0
    var said = ""
    for v in 0 ..< 40:
      said.add t.screenText.join("\n")
      t.press("pagedown")
    check "[SVG: map — " & OverPageLimit in said
    check "poster " & OverPageLimit in said
    # Built again, the page has its limit again.
    t.setGraphics(cfg)
    t.paint()
    check drawn == 2 * (fit + 1)

  test "a page over the limit at one width is tried at another":
    let px = MaxCanvasBytes div 4 div ((60 - 1) * DefaultCellW) * 9 div 10
    let (_, _, t, _) = setup("gfx-widths", gtKittyPlaceholder,
      html = "<form><div style=\"height:" & $px & "px;background-color:#123456\">tall</div>" &
             "<input type=\"text\" name=\"a\"></form>")
    check t.rasterFailed
    discard t.resizeTo(60, 40)
    t.paint()
    check not t.rasterFailed
    check t.pictures.len >= 1

  test "a page of more pictures than the cache holds keeps them all":
    var page = "<form>"
    for i in 1 .. 100:
      page.add "<p>part " & $i & "</p><input type=\"text\" name=\"f" & $i & "\">"
    let (_, _, t, _) = setup("gfx-hundred", gtKittyPlaceholder, html = page & "</form>")
    check not t.rasterFailed
    check t.rasterCount == 100
    check t.pictures.len == 100

  test "a picture that did not fit is drawn when the page has room":
    # Two files name 128 MiB each in their headers and hold a pixel; they count
    # all the same, and leave no room for the third.
    proc named(side: uint32): string =
      result = encodePng(1, 1, [1'u8, 2, 3, 4])
      for i in 0 .. 3:
        result[16 + i] = char((side shr (24 - 8 * i)) and 255)
        result[20 + i] = result[16 + i]
      var c = 0xFFFFFFFF'u32
      for i in 12 ..< 29:
        c = c xor uint32(ord(result[i]))
        for _ in 0 ..< 8: c = if (c and 1) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
      c = c xor 0xFFFFFFFF'u32
      for i in 0 .. 3: result[29 + i] = char((c shr (24 - 8 * i)) and 255)
    proc img(file: string): string =
      "<img alt=\"left out\" src=\"data:image/png;base64," & base64.encode(file) & "\">"
    var px = newSeq[uint8](200 * 200 * 4)
    for i in 0 ..< 200 * 200: (px[i * 4] = 255; px[i * 4 + 2] = 255; px[i * 4 + 3] = 255)
    let small = "<input type=\"text\" name=\"a\">" & img(encodePng(200, 200, px)) &
      "<input type=\"text\" name=\"b\">"
    let big = img(named(5792))
    let (dir, core, t, _) = setup("gfx-budget", gtKittyPlaceholder, html = "<form>" & big & big & small & "</form>")
    check not t.pictures.anyIt(it.img.hasColour(255, 0, 255, tol = 4))
    discard addQuestion(dir, "q-001", "Rollout plan", html = "<form>" & small & "</form>",
                        createdAt = "2026-12-16T10:00:00Z", extra = %*{"revision": 2})
    core.rescan()
    t.paint()
    check t.pictures.anyIt(it.img.hasColour(255, 0, 255, tol = 4))

  test "a page's picture files are read once and share one limit":
    let dir = freshDir("gfx-files")
    createDir(dir)
    writeFile(dir / "a.png", swatchPng())
    let bytes = imageResolver(dir, FastHtmlCapabilities())("a.png").len
    check bytes > 0
    let resolve = imageResolver(dir, FastHtmlCapabilities(), maxBytes = 2 * bytes + 1)
    check resolve("a.png").len == bytes
    writeFile(dir / "a.png", "changed")
    check resolve("a.png").len == bytes
    check resolve("a.png") == LeftOutSrc
    check resolve("missing.png") == ""
    # However its name is written, a file is one file.
    writeFile(dir / "a.png", swatchPng())
    let spelled = imageResolver(dir, FastHtmlCapabilities(), maxBytes = 2 * bytes + 1)
    check spelled("a.png?1").len == bytes
    writeFile(dir / "a.png", "changed")
    check spelled("a.png#2").len == bytes
    check spelled("a.png?3") == LeftOutSrc
    # A second name of the same file is the same file; a copy counts as well.
    createHardlink(dir / "a.png", dir / "link.png")
    let linked = imageResolver(dir, FastHtmlCapabilities(), maxBytes = 3 * bytes)
    writeFile(dir / "a.png", swatchPng())
    check linked("a.png").len == bytes
    writeFile(dir / "a.png", "changed")
    check linked("link.png").len == bytes
    writeFile(dir / "b.png", swatchPng())
    check linked("b.png").len == bytes
    check linked("b.png") == LeftOutSrc
    check imageResolver(dir, FastHtmlCapabilities(), maxBytes = bytes - 1)("b.png") == LeftOutSrc

  test "SVG files are drawn while they can fit, and no longer":
    let dir = freshDir("gfx-svgs")
    createDir(dir)
    for i in 1 .. 40: writeFile(dir / $i & ".svg", "<svg/>")
    writeFile(dir / "a.png", swatchPng())
    var drawn = 0
    proc caps(side: int; ok = true): FastHtmlCapabilities =
      drawn = 0
      result = FastHtmlCapabilities()
      result.svg = proc (svg: string; maxW, maxH: int): SvgRaster =
        inc drawn
        if ok: SvgRaster(image: some(initRgbaImage(side, side, newSeq[uint8](side * side * 4))))
        else: SvgRaster(error: "refused")
    proc fitting(resolve: ImageResolver): int =
      for i in 1 .. 40:
        if resolve($i & ".svg") notin ["", LeftOutSrc]: inc result
    # Over the limit of the files: one more is drawn, which tells.
    let one = imageResolver(dir, caps(16))("1.svg").len
    check one > LeftOutSrc.len
    drawn = 0
    let few = imageResolver(dir, caps(16), maxBytes = 3 * one)
    check few.fitting == 3
    check drawn == 4
    check few("9.svg") == LeftOutSrc
    # A blank picture is small as a file, and counts by its pixels.
    let blank = imageResolver(dir, caps(2048).forOnePage)
    check blank.fitting == MaxPageDrawnBytes div (2048 * 2048 * 4)
    check drawn == MaxPageDrawnBytes div (2048 * 2048 * 4) + 1
    # One that is too large by itself is left out, and says so.
    writeFile(dir / "large.png", newString(8_000_001))
    writeFile(dir / "large.svg", newString(MaxSvgBytes + 1))
    check imageResolver(dir, caps(16))("large.png") == LeftOutSrc
    check imageResolver(dir, caps(16))("large.svg") == LeftOutSrc
    # A PNG that fits is still read.
    check blank("a.png") notin ["", LeftOutSrc]
    # Controls: small ones all fit, and one that is refused is no picture.
    check imageResolver(dir, caps(16).forOnePage).fitting == 40
    check drawn == 40
    check imageResolver(dir, caps(16, ok = false))("1.svg") == ""

  test "the pictures of many questions share one limit; what was typed stays":
    let dir = freshDir("gfx-many")
    for i in 1 .. 4:
      discard addQuestion(dir, "q-00" & $i, "Question " & $i, createdAt = "2026-12-16T10:00:0" & $i & "Z",
                          html = "<form><div style=\"height:600px;background-color:#123456\">part " & $i &
                                 "</div><input type=\"text\" name=\"f\"></form>")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 40), core, "http://example.test/t/abc/", dir,
                      cfgFor(gtKittyPlaceholder))
    check t.maxPictureBytes == 2 * MaxCanvasBytes
    t.paint()
    let first = core.current
    let onePage = t.heldPictureBytes
    check onePage > 600 * 900 * 4
    # Room for the page on screen and the one before it.
    t.maxPictureBytes = 2 * onePage + onePage div 2
    t.press("tab")
    t.typeText("typed")
    t.paint()
    check t.anyRow("typed")
    for i in 1 .. 3:
      t.press("n", {modCtrl})
      check core.current != first
      check t.pictures.len == 1
      check t.heldPictureBytes <= t.maxPictureBytes
    check t.unsent == 1
    for i in 1 .. 3: t.press("p", {modCtrl})
    check core.current == first
    check t.pictures.len == 1
    check t.pictures[0].img.height >= 600
    check t.anyRow("typed")
    check t.heldPictureBytes <= t.maxPictureBytes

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

suite "FHA-M6: tiers on the wire":
  test "Kitty placeholders: one upload, U+10EEEE cells, and the form still answers":
    let (dir, core, t, clock) = setup("gfx-kitty", gtKittyPlaceholder, rows = 70)
    let bytes = t.h.bytesEmitted
    check t.graphicRows.len > 0
    check "\x1b_Ga=T,U=1," in bytes             # the virtual-placement upload
    check "f=100" in bytes and "q=2" in bytes
    check PlaceholderRune in bytes               # the cells that show it
    let first = t.pictures[0]
    check idColour(first.imageIds[0]) == first.lines[0][0].style.fg
    # Row 0 of the picture carries row diacritic 0, column 0..n column diacritics.
    let r0 = t.graphicRows[0].row
    check t.screenText[r0].startsWith(PlaceholderRune & diacritic(0) & diacritic(0))
    # Uploaded once: a repaint after a keypress sends no second upload.
    t.h.clearBytesEmitted()
    t.press("down")
    check "\x1b_Ga=T" notin t.h.bytesEmitted
    # The controls are native text widgets below the pictures.
    check t.anyRow("( ) Canary")
    check t.rowOf("( ) Canary") > r0
    t.clickText("( ) Canary", offset = 1)
    check t.fieldValue("strategy") == "Canary"
    t.clickText("│eu-1", offset = 5)
    check t.focusedLabel == "Region"
    t.press("end")
    t.handleEvent(keyEvent("backspace"))
    t.typeText("west-2")
    t.paint()
    check t.fieldValue("Region") == "eu-west-2"
    t.press("s", {modCtrl})
    check core.isHeld("q-001")
    let ans = answerAfterSend(core, clock, dir)
    check ans["response"]["strategy"].getStr == "canary"
    check ans["response"]["region"].getStr == "eu-west-2"

  test "Kitty under tmux: each upload wrapped in the DCS passthrough":
    let (_, _, t, _) = setup("gfx-kitty-tmux", gtKittyPlaceholder, tmux = true)
    let bytes = t.h.bytesEmitted
    check "\x1bPtmux;\x1b\x1b_Ga=T,U=1," in bytes
    check "\x1b_Ga=T" notin bytes.replace("\x1b\x1b_G", "")   # never bare
    check PlaceholderRune in bytes                            # cells stay plain text

  test "a file link drawn inside a picture opens the file at its range":
    let (_, _, t, _) = setup("gfx-ref", gtKittyPlaceholder)
    let g = t.pictures[0]
    check g.refs.len >= 1
    let rf = g.refs[0]
    var screenRow = -1
    for sr in t.screenRows:
      if sr.kind == vrGraphic and sr.sub == rf.row: screenRow = sr.row
    check screenRow > 0
    t.click(screenRow, max(0, rf.col0 - 2))             # beside the link: nothing
    check not t.filesOpen
    t.click(screenRow, rf.col0 + 1)
    check t.filesOpen
    check t.anyRow("line two")

  test "a file link of many rows opens the file from each, and not from below":
    proc tall(): AskTui =
      setup("gfx-tall-ref", gtKittyPlaceholder, html = "<form><p style=\"line-height:300px\"><a class=\"ah-file-ref\" " &
        "href=\"files/f-01-notes#L2-L3\">notes</a></p>" &
        "<p>after</p><input type=\"text\" name=\"a\"></form>")[2]
    let rf = tall().pictures[0].refs[0]
    var opened: seq[int]
    let rows = tall().screenRows.filterIt(it.kind == vrGraphic).mapIt((it.sub, it.row))
    for (sub, row) in rows:
      let t = tall()
      t.click(row, rf.col0 + 1)
      if t.filesOpen: opened.add sub
    check rf.rows in 300 div DefaultCellH .. 300 div DefaultCellH + 1
    check opened == toSeq(rf.row ..< rf.row + rf.rows)
    check opened.len < rows.len

  test "Kitty direct placements, Sixel and iTerm2: overlays at the picture's rows":
    for tier in [gtKittyDirect, gtSixelNative, gtITerm2Direct]:
      let (_, _, t, _) = setup("gfx-pixel-" & $tier, tier)
      check t.graphicRows.len > 0
      let bytes = t.h.bytesEmitted
      check PlaceholderRune notin bytes
      case tier
      of gtKittyDirect:
        check "\x1b_Ga=t,f=100" in bytes and "\x1b_Ga=p,i=" in bytes
      of gtSixelNative:
        check "\x1bPq" in bytes and hasSixel(bytes)
      else:
        check "\x1b]1337;File=" in bytes and hasITerm2(bytes)
      # The first overlay is placed at the first picture row on screen.
      let r0 = t.graphicRows[0].row
      check ("\x1b7\x1b[" & $(r0 + 1) & ";1H") in t.lastOverlay

  test "under tmux no picture escape is long enough for tmux to cut it into text":
    # tmux resets a DCS that has not ended five seconds after it began and
    # prints the rest; it drops one longer than `input-buffer-size`. Every
    # escape is kept short: iTerm2 in parts, Sixel in bands of whole rows.
    proc escapes(bytes: string): seq[string] =
      var i = 0
      while true:
        let a = bytes.find("\x1bP", i)
        if a < 0: break
        var b = a + 2
        while true:
          b = bytes.find("\x1b\\", b)
          if b < 0 or bytes[b - 1] != '\x1b': break
          b += 2
        if b < 0: break
        result.add bytes[a .. b + 1]
        i = b + 2
    for tier in [gtITerm2Direct, gtSixelNative]:
      let (_, _, t, _) = setup("gfx-tmux-bounded-" & $tier, tier, rows = 60, cols = 140, tmux = true)
      check t.graphicRows.len > 20                       # a tall picture on screen
      let es = escapes(t.lastOverlay)
      check es.len > 3
      var longest = 0
      for e in es: longest = max(longest, e.len)
      check longest <= MaxEscapeBytes + 64
      if tier == gtITerm2Direct:
        check hasITerm2(t.lastOverlay)
        check "\x1bPtmux;\x1b\x1b]1337;MultipartFile=inline=1;" in t.lastOverlay
        check "\x1b]1337;FileEnd\x07" in t.lastOverlay
        check "]1337;File=" notin t.lastOverlay          # never one escape for the picture
        check t.lastOverlay.count("]1337;FilePart=") == es.len - 2
      else:
        check hasSixel(t.lastOverlay)
        check "\x1bPtmux;" notin t.lastOverlay           # native, tmux decodes it
        # The bands cover the picture's rows in order, each at its own row.
        let r0 = t.graphicRows[0].row
        check ("\x1b7\x1b[" & $(r0 + 1) & ";1H\x1bP") in t.lastOverlay
        check es.len == t.lastOverlay.count("\x1b7\x1b[")

  test "Unicode octants, sextants and half blocks: cells only, no escape":
    for (tier, probe) in [(gtUnicodeOctant, 0x1CD00), (gtUnicodeSextant, 0x1FB00), (gtHalfBlock, 0x2580)]:
      let (_, _, t, _) = setup("gfx-cells-" & $tier, tier)
      check t.graphicRows.len > 0
      let bytes = t.h.bytesEmitted
      check not hasGraphicsEscape(bytes)
      check PlaceholderRune notin bytes
      var blockGlyphs = 0
      for sr in t.graphicRows:
        for ch in t.screenText[sr.row].runes:
          let c = int(ch)
          if (tier == gtUnicodeOctant and c in 0x1CD00 .. 0x1CDE5) or
             (tier == gtUnicodeSextant and c in 0x1FB00 .. 0x1FB3B) or
             (c in 0x2580 .. 0x259F):
            inc blockGlyphs
      check blockGlyphs > 50
      check "\x1b[38;2;" in bytes                # 24-bit colour per cell
      discard probe

  test "off: the semantic renderer, and no graphics escape at all":
    # Positive control for the scanner first: a stream known to carry one.
    let (_, _, k, _) = setup("gfx-off-control", gtKittyPlaceholder)
    check hasGraphicsEscape(k.h.bytesEmitted)
    let (dir, core, t, clock) = setup("gfx-off", gtAsciiFallback)
    let bytes = t.h.bytesEmitted
    check not hasGraphicsEscape(bytes)
    check PlaceholderRune notin bytes
    check t.graphicRows.len == 0
    check t.pictures.len == 0
    check t.anyRow("Rollout plan")
    check t.anyRow("━━━")                         # the text renderer's h1 rule
    check t.anyRow("Canary sends 5% of traffic")
    t.clickText("( ) Canary", offset = 1)
    t.press("s", {modCtrl})
    check answerAfterSend(core, clock, dir)["response"]["strategy"].getStr == "canary"

  test "a renderer failure falls back to the text renderer":
    # A picture tier asked for with no font to draw text with: the renderer
    # refuses, and the page is the text renderer's, still answerable.
    let dir = freshDir("gfx-fallback")
    discard addQuestion(dir, "q-001", "Rollout plan", html = RichPage)
    let clock = newFakeClock()
    let core = newAskCore(initStore(dir), 3, nil, clock.fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 40), core, "http://example.test/t/abc/", dir,
                      GraphicsConfig(tier: gtKittyPlaceholder, cellW: DefaultCellW,
                                     cellH: DefaultCellH, fonts: nil))
    t.paint()
    check t.rasterFailed
    check t.pictures.len == 0
    check not hasGraphicsEscape(t.h.bytesEmitted)
    check t.anyRow("Canary sends 5% of traffic")
    t.clickText("( ) Canary", offset = 1)
    t.press("s", {modCtrl})
    check answerAfterSend(core, clock, dir)["response"]["strategy"].getStr == "canary"

suite "FHA-M6: scrolling, resizing and the cache":
  test "scrolled pictures stay inside the body, header and help rows intact":
    for tier in [gtKittyPlaceholder, gtSixelNative, gtUnicodeOctant]:
      let (_, _, t, _) = setup("gfx-scroll-" & $tier, tier, rows = 16)
      let header = t.screenText[0]
      check "http://example.test" in header
      for step in 0 ..< 6:
        t.press("pagedown")
        check t.screenText[0] == header
        check "http://example.test" in t.screenText[0]
        let help = t.screenText[^1]
        check "^Q" in help or "quit" in help or help.len > 0
        for sr in t.graphicRows:
          check sr.row >= t.bodyTop
          check sr.row < t.bodyTop + t.bodyHeight
        if tier == gtKittyPlaceholder and t.graphicRows.len > 0:
          # The row on screen shows the picture row it claims (its diacritic).
          let sr = t.graphicRows[0]
          check t.screenText[sr.row].startsWith(PlaceholderRune & diacritic(sr.sub mod KittyChunkRows))
        if tier == gtSixelNative and t.lastOverlay.len > 0:
          # Every Sixel was positioned inside the body.
          var i = 0
          while true:
            let a = t.lastOverlay.find("\x1b7\x1b[", i)
            if a < 0: break
            let semi = t.lastOverlay.find(';', a)
            let row = parseInt(t.lastOverlay[a + 4 ..< semi]) - 1
            check row >= t.bodyTop and row < t.bodyTop + t.bodyHeight
            i = semi
      check t.scrollTop > 0                      # it did scroll

  test "resizing draws the pictures again at the new width; typing does not":
    let (_, _, t, _) = setup("gfx-resize", gtKittyPlaceholder, cols = 100, rows = 70,
                             html = PlainPage)
    let n0 = t.rasterCount
    check n0 >= 1
    check t.pictures[0].img.width == 99 * DefaultCellW
    # Typing, moving and repainting reuse the cached pictures, fast.
    t.clickText("│eu-1", offset = 5)
    let start = epochTime()
    for ch in "abcdefghijklmnopqrst":
      t.handleEvent(keyEvent($ch))
      t.paint()
    let perKey = (epochTime() - start) / 20.0
    check t.rasterCount == n0
    check perKey < 0.05
    echo "    paint per keypress (cached pictures): ", formatFloat(perKey * 1000, ffDecimal, 2), " ms"
    discard t.resizeTo(72, 70)
    t.paint()
    check t.rasterCount > n0
    check t.pictures[0].img.width == 71 * DefaultCellW
    check t.pictures[0].cols == 71
    check t.fieldValue("Region") == "eu-1abcdefghijklmnopqrst"   # the draft survived
