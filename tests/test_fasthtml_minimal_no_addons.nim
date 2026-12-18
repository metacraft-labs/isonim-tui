## test_fasthtml_minimal_no_addons — a client that registers no add-on
## (FHA-AREQ24, spec FastHTML-Ask §4.5): it imports the core FastHTML
## runtime only — never `fasthtml/addons/*` — so no SVG, audio or video
## engine is compiled into it, and still validates and shows `<audio>`,
## `<video>` and `<svg>` as fallback cards, without crashing and without
## loading libresvg.
##
## Real stack: the real parser, validator, layouts and the app's terminal
## surface (`AskTui` over the headless harness) on a real question
## directory with real media files.
##
## falsifying_mutation: make `ask/tui.nim` import `addons/svg_resvg` and
##   register it when `caps.svg` is nil — "nothing of the add-ons is in this
##   binary" fails (the add-on's modules linked, libresvg's entry-point names
##   in the binary) and the terminal draws the SVG instead of its card.
## vacuity_guard: the add-on's own marker strings are asserted present in
##   the add-on's source, so their absence here is not a misspelling; the
##   SVG is asserted to be on screen as a card before the process maps are read.
## negative_control: the same page with `caps.svg` set to a rasterizer of
##   the test's own draws a picture instead of the card.

import std/[unittest, os, strutils, sequtils, compilesettings, options, json]
import isonim_tui
import isonim_tui/fasthtml/[dom, forms, layout, portable, capabilities]
import isonim_tui/fasthtml/ask/[store, core, tui]
import ./fasthtml_ask_fixtures, ./fasthtml_media_fixtures

proc reversed(s: string): string =
  for i in countdown(s.high, 0): result.add s[i]

const
  # The add-on's entry-point names and the library's, kept reversed so that
  # this test's own binary does not carry them.
  ReversedMarkers = ["atad_morf_eert_esrap_gvser", "stnof_metsys_daol_snoitpo_gvser", "gvserbil"]

static:
  # Vacuity guard: the names are really the add-on's.
  const addonSource = staticRead("../src/isonim_tui/fasthtml/addons/svg_resvg.nim")
  for m in ReversedMarkers: doAssert reversed(m) in addonSource, reversed(m)

proc linkedObjects(): seq[string] =
  ## The object files this very build linked, from the compiler's build
  ## record (`<nimcache>/<project>.json`, its `link` list) — not a listing
  ## of the nimcache directory, which keeps files of earlier builds.
  let dir = querySetting(nimcacheDir)
  let rec = dir / (splitFile(querySetting(projectFull)).name & ".json")
  if not fileExists(rec): return
  for f in parseJson(readFile(rec))["link"]: result.add extractFilename(f.getStr)

proc isAddonModule(cfile: string): bool =
  ## A C file of a `fasthtml/addons/` module. The compiler names each after
  ## its module's path, `/` as `@f` and the letters ROT13-encoded.
  "@fnqqbaf@f" in cfile or "@faddons@f" in cfile

proc mapsMention(name: string): bool =
  when defined(linux):
    name in readFile("/proc/self/maps")
  else:
    false

suite "FHA-AREQ24: a client without add-ons":
  test "nothing of the add-ons is in this binary":
    let me = readFile(getAppFilename())
    check me.len > 100_000
    for m in ReversedMarkers:
      let marker = reversed(m)
      let inBinary = marker in me          # (not `check … notin me`: that would print the binary)
      if inBinary: echo "    in this binary: ", marker
      check not inBinary
    let cfiles = linkedObjects()
    check cfiles.len > 20                               # the record is real
    check cfiles.anyIt("@fnfx@fghv.nim.c" in it)       # ask/tui.nim is among them
    check not cfiles.anyIt(it.isAddonModule)
    let caps = FastHtmlCapabilities()
    check caps.enabledAddons.len == 0

  test "the page is portable and its media parsed":
    let doc = parseHtml(MediaPage)
    check validateDocument(doc, "index.html").len == 0
    let blocks = layoutPage(doc, extractForm(doc), 100)
    let media = blocks.filterIt(it.kind == bkMedia)
    check media.len == 2
    check media[0].media.kind == mkAudio and media[0].media.src == "greeting.wav"
    check media[0].media.label == "Greeting"
    check media[1].media.kind == mkVideo and media[1].media.poster == "poster.png"

  test "text layout: the three fallback cards":
    let doc = parseHtml(MediaPage)
    let plain = renderPlain(layoutPage(doc, extractForm(doc), 100), extractForm(doc))
    check "[Audio: Greeting — audio add-on not enabled]" in plain
    check "[Video: demo.mp4 — open in WebUI]" in plain
    check "[SVG: Error budget — svg add-on not enabled]" in plain
    check "[SVG: Budget file — svg add-on not enabled]" in plain
    check plain.splitLines.allIt(it.strip != "budget")    # the chart's <text> is not prose

  test "graphics layout: cards in the pictures, media as blocks":
    let doc = parseHtml(MediaPage)
    let blocks = layoutPageHybrid(doc, extractForm(doc), 800)
    let html = blocks.filterIt(it.kind == bkGraphic).mapIt(it.html).join("\n")
    check "[SVG: Error budget — svg add-on not enabled]" in html
    check "<svg" notin html
    check blocks.countIt(it.kind == bkMedia) == 2

  test "the terminal surface shows the cards and no media buttons":
    let dir = freshDir("minimal-tui")
    discard addMediaQuestion(dir, "q-media", "Release review")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    let h = newTerminalTestHarness(110, 60)
    let t = newAskTui(h, core, "http://example.test:8080/t/abc/", dir)
    t.paint()
    let screen = t.screenText.join("\n")
    check "[Audio: Greeting — audio add-on not enabled]" in screen
    check "[Video: demo.mp4 — open in WebUI]" in screen
    check "Open it at http://example.test:8080/t/abc/q/q-media/" in screen
    check "[SVG: Error budget — svg add-on not enabled]" in screen
    check t.mediaActionsOf.len == 0
    check "▶ Play" notin screen
    check not t.pressMedia("Greeting", maPlay)
    check not mapsMention(reversed("gvserbil"))
    t.shutdownMedia()                                   # nothing to stop; no crash

  test "negative control: a registered rasterizer draws the SVG instead":
    var caps = FastHtmlCapabilities()
    var calls = 0
    caps.svg = proc (svg: string; maxW, maxH: int): SvgRaster =
      inc calls
      var px = newSeq[byte](4 * 4 * 4)
      for i in 0 ..< 16: (px[i*4] = 255; px[i*4 + 3] = 255)
      SvgRaster(image: some(initRgbaImage(4, 4, px)))
    let doc = parseHtml(MediaPage)
    let blocks = layoutPage(doc, extractForm(doc), 100, media = true, caps = caps)
    check calls >= 1
    check blocks.anyIt(it.kind == bkGraphic and it.html.startsWith("<img src=\"data:image/png;base64,"))
    check "[SVG: Error budget — svg add-on not enabled]" notin renderPlain(
      blocks.filterIt(it.kind != bkGraphic), extractForm(doc))
