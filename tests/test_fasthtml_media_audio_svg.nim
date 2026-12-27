## test_fasthtml_media_audio_svg — FHA-AREQ24 (operator R96 / R98,
## 2026-12-18): `<audio>`, `<video>`, safe SVG and a page's own script in
## FastHTML, with SVG, audio and video as add-ons (spec FastHTML-Ask §4.5,
## §5.2, §6.5).
##
## Real stack throughout: the real validator; real libresvg (the dev
## shell's `RESVG_LIB_PATH`) drawing real SVG into pixels that are read
## back; a real `AskServer` on a loopback socket answering real HTTP
## requests; real child processes for the players (a stub player script,
## `FASTHTML_ASK_AUDIO_PLAYER`, and an unrelated `sleep` as the bystander)
## signalled by pid; the app's real terminal surface over the headless
## harness, in the half-block graphics tier.
##
## falsifying_mutation: drop "audio" from `PortableElements` — "media
##   elements and their attributes" fails.
## falsifying_mutation: drop the `foreignobject` / `on*` checks of
##   `svg.checkSvgNode` — "forbidden SVG" fails.
## falsifying_mutation: return a blank image from `svg_resvg.rasterizeSvg` —
##   "an inline chart and an .svg file become pixels" fails.
## falsifying_mutation: ignore `Range` in `server.serveFile` — "Range:
##   206 Partial Content" fails.
## falsifying_mutation: drop `syncMedia`'s stop on a question switch —
##   "switching questions stops the player" fails.
## vacuity_guard: every "stopped" check first asserts the player was
##   running (its pid alive and its own log line written); pixel checks
##   first assert the picture's size; the bystander is asserted alive
##   before and after.
## negative_control: the bystander process, never started by the add-on,
##   is refused by `stop` and survives every stop and the teardown.

import std/[unittest, os, strutils, sequtils, json, options, monotimes, times,
            asyncdispatch, httpclient, osproc, posix, base64]
import isonim_tui
import isonim_tui/fasthtml/[dom, forms, layout, portable, capabilities, svg, graphics]
import isonim_tui/fasthtml/rich_html/[png, raster]
import isonim_tui/fasthtml/ask/[store, core, server, tui, question]
import isonim_tui/fasthtml/addons/[svg_resvg, audio, video, media_probe]
import ./fasthtml_ask_fixtures, ./fasthtml_media_fixtures

proc page(body: string; head = ""): string =
  "<!doctype html><html lang=en><head><meta charset=utf-8><title>t</title>" &
  "<link rel=stylesheet href=feedback-kit.css><script src=feedback-client.js></script>" &
  head & "</head><body>\n" & body & "\n</body></html>"

proc violations(body: string): seq[Violation] = validateHtml(page(body), "index.html")

proc has(vs: seq[Violation]; kind, name: string): bool =
  vs.anyIt(it.kind == kind and name in it.name)

proc near(p: Rgb; r, g, b: int; tol = 12): bool =
  abs(int(p.r) - r) <= tol and abs(int(p.g) - g) <= tol and abs(int(p.b) - b) <= tol

proc ms(d: Duration): float = float(d.inNanoseconds) / 1e6

proc fullCaps(): FastHtmlCapabilities =
  registerSvgResvgAddon(result)
  registerAudioAddon(result)
  registerVideoAddon(result)

proc alive(pid: int): bool = pid > 0 and kill(Pid(pid), 0) == 0

# ---------------------------------------------------------------------------

suite "FHA-AREQ24: the portable subset (portable.nim, svg.nim)":
  test "media elements and their attributes":
    check violations(MediaPage.split("<body>")[1].split("</body>")[0]).len == 0
    check violations("""<audio src="a.wav" controls preload="none" loop muted autoplay title="A"></audio>""").len == 0
    check violations("""<video src="data:video/mp4;base64,AAAA" poster="p.png" width="320" height="180" playsinline controls></video>""").len == 0
    check violations("""<audio controls><source src="a.ogg" type="audio/ogg"><source src="a.mp3" type="audio/mpeg"></audio>""").len == 0

  test "media from elsewhere and media handlers are refused":
    check violations("""<audio src="https://cdn.example/a.mp3"></audio>""").has("url", "https://cdn.example/a.mp3")
    check violations("""<video poster="http://x.example/p.png" src="v.mp4"></video>""").has("url", "http://x.example/p.png")
    check violations("""<video><source src="//cdn.example/v.mp4"></video>""").has("url", "//cdn.example/v.mp4")
    check violations("""<audio src="a.wav" onplay="steal()"></audio>""").has("attribute", "audio[onplay]")
    check violations("""<video src="v.mp4" crossorigin="anonymous"></video>""").has("attribute", "video[crossorigin]")

  test "the safe SVG subset, inline":
    check violations(ChartSvg).len == 0
    check violations("""<svg viewBox="0 0 10 10" preserveAspectRatio="xMidYMid meet"><defs>
<linearGradient id="g"><stop offset="0" stop-color="#f00"/></linearGradient>
<clipPath id="c" clipPathUnits="userSpaceOnUse"><rect width="5" height="5"/></clipPath></defs>
<g clip-path="url(#c)"><rect width="10" height="10" fill="url(#g)"/></g>
<polyline points="0,0 1,1"/><polygon points="0,0 1,1 1,0"/><ellipse rx="2" ry="1"/><line x2="3"/>
<text><tspan>t</tspan></text><image href="data:image/png;base64,iVBORw0KGgo=" width="1" height="1"/></svg>""").len == 0
    check violations("""<p><img src="chart.svg" alt="c"></p>""").len == 0

  test "forbidden SVG":
    check violations("""<svg><script>alert(1)</script></svg>""").has("element", "svg script")
    check violations("""<svg><foreignObject><p>x</p></foreignObject></svg>""").has("element", "svg foreignObject")
    check violations("""<svg><rect width="1" height="1"><animate attributeName="x"/></rect></svg>""").has("element", "svg animate")
    check violations("""<svg><set attributeName="x" to="1"/></svg>""").has("element", "svg set")
    check violations("""<svg><filter id="f"/></svg>""").has("element", "svg filter")
    check violations("""<svg><use href="#a"/></svg>""").has("element", "svg use")
    check violations("""<svg onload="x()"><rect/></svg>""").has("attribute", "svg svg[onload]")
    check violations("""<svg><rect onclick="x()"/></svg>""").has("attribute", "svg rect[onclick]")
    check violations("""<svg><image href="http://evil.example/x.png"/></svg>""").has("url", "http://evil.example/x.png")
    check violations("""<svg><image xlink:href="pic.png"/></svg>""").has("url", "pic.png")
    check violations("""<svg><rect fill="url(https://evil.example/p.svg#g)"/></svg>""").has("url", "https://evil.example/p.svg#g")
    check violations("""<svg><rect style="fill: url(http://e.example/a)"/></svg>""").has("url", "http://e.example/a")
    # The SVG's own text is never taken for page content.
    let issues = checkSvgSource("<svg><foreignObject/></svg>")
    check issues.len == 1 and issues[0].name == "svg foreignObject"

  test "an .svg file of the content directory is held to the subset":
    let dir = freshDir("portable-svg-files")
    writeFile(dir / "index.html", page("<p><img src=\"evil.svg\" alt=\"e\"> <img src=\"ok.svg\" alt=\"o\"></p>"))
    writeFile(dir / "ok.svg", ChartSvg)
    writeFile(dir / "evil.svg", """<svg xmlns="http://www.w3.org/2000/svg"><script>fetch('/')</script></svg>""")
    let r = validatePath(dir)
    check not r.portable
    check r.violations.len == 1
    check r.violations[0].file == "evil.svg" and r.violations[0].name == "svg script"
    removeFile(dir / "evil.svg")
    check validatePath(dir).portable

  test "a page's own script: inline or from the content directory, never remote":
    let inline = validateHtml(page("<p>x</p><script>document.title = 'y'</script>"), "i.html")
    check inline.len == 0
    check violations("""<script src="app.js" defer></script>""").len == 0
    check violations("""<script src="https://cdn.example/app.js"></script>""").has("element", "script")
    check violations("""<script src="data:text/javascript,alert(1)"></script>""").has("element", "script")
    check violations("""<script src="app.js" integrity="x"></script>""").has("attribute", "script[integrity]")
    let dir = freshDir("portable-scripted")
    writeFile(dir / "index.html", page("<p>x</p><script src=\"app.js\"></script>"))
    let r = validatePath(dir)
    check r.portable and r.scripted
    writeFile(dir / "index.html", page("<p>x</p>"))
    check not validatePath(dir).scripted
    let allow = allowlistJson()
    check "audio" in allow["elements"].to(seq[string])
    check "foreignobject" in allow["svgForbiddenElements"].to(seq[string])

# ---------------------------------------------------------------------------

suite "FHA-AREQ24: the SVG add-on (addons/svg_resvg.nim, real libresvg)":
  setup:
    doAssert getEnv("RESVG_LIB_PATH").len > 0, "run in the dev shell: RESVG_LIB_PATH names libresvg"

  test "an inline chart and an .svg file become pixels":
    var caps = FastHtmlCapabilities()
    registerSvgResvgAddon(caps)
    clearSvgCache()
    let t0 = getMonoTime()
    check resvgAvailable()
    let loadMs = ms(getMonoTime() - t0)
    let t1 = getMonoTime()
    let r = caps.svg(ChartSvg, 2048, 2048)
    let coldMs = ms(getMonoTime() - t1)
    check r.error == ""
    check r.image.isSome
    let img = r.image.get
    check img.width == 240 and img.height == 120
    check img.pixelAt(40, 75).near(255, 0, 0)          # the bar
    check img.pixelAt(120, 85).near(0, 255, 0)         # the triangle
    check img.pixelAt(200, 70).near(0, 0, 255)         # the circle
    check img.pixelAt(230, 110).near(255, 255, 255)    # the background
    var dark = 0                                       # the label's glyphs
    for y in 6 .. 24:
      for x in 8 .. 70:
        if int(img.pixelAt(x, y).r) < 100: inc dark
    check dark >= 20
    # The cache: the same source and bounds come back without resvg.
    let size0 = svgCacheSize()
    let t2 = getMonoTime()
    let again = caps.svg(ChartSvg, 2048, 2048)
    let cachedMs = ms(getMonoTime() - t2)
    check again.image.isSome and again.image.get.pixels == img.pixels
    check svgCacheSize() == size0
    # The same drawing as a file of the content directory.
    let dir = freshDir("svg-file")
    writeFile(dir / "chart.svg", ChartSvg.replace("#0000ff", "#ff00ff"))
    let t3 = getMonoTime()
    let f = caps.svg(readFile(dir / "chart.svg"), 2048, 2048)
    let fileMs = ms(getMonoTime() - t3)
    check f.image.isSome and f.image.get.pixelAt(200, 70).near(255, 0, 255)
    echo "    resvg ", resvgLibrary()
    echo "    library + font database load: ", loadMs.formatFloat(ffDecimal, 1), " ms"
    echo "    chart 240x120 cold: ", coldMs.formatFloat(ffDecimal, 2), " ms; cached: ",
         cachedMs.formatFloat(ffDecimal, 3), " ms; file (cold): ", fileMs.formatFloat(ffDecimal, 2), " ms"
    check coldMs < 50
    check fileMs < 50
    check cachedMs < 50

  test "bounds: downscaled to fit, never above 2048, aspect kept":
    let r = rasterizeSvg(ChartSvg, 120, 400)
    check r.image.isSome and r.image.get.width == 120 and r.image.get.height == 60
    let wide = rasterizeSvg("""<svg xmlns="http://www.w3.org/2000/svg" width="5000" height="100"><rect width="5000" height="100" fill="#123456"/></svg>""", 9000, 9000)
    check wide.image.isSome and wide.image.get.width == 2048 and wide.image.get.height <= 41

  test "straight alpha out of resvg's premultiplied pixels":
    let r = rasterizeSvg("""<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10" fill="#ff0000" fill-opacity="0.5"/></svg>""", 10, 10)
    check r.image.isSome
    let img = r.image.get
    check abs(int(img.alphaAt(5, 5)) - 128) <= 2
    check img.pixelAt(5, 5).near(255, 0, 0, 3)          # premultiplied would be ~128

  test "malformed, oversized and forbidden SVG are refused, never drawn":
    check rasterizeSvg("<svg><rect", 100, 100).image.isNone
    check rasterizeSvg("not svg at all", 100, 100).image.isNone
    let big = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1\" height=\"1\">" &
              repeat("<rect width=\"1\" height=\"1\"/>", 50_000) & "</svg>"
    check big.len > MaxSvgBytes
    check "1 MiB" in rasterizeSvg(big, 100, 100).error
    for bad in ["""<svg xmlns="http://www.w3.org/2000/svg"><script>x()</script></svg>""",
                """<svg xmlns="http://www.w3.org/2000/svg"><foreignObject/></svg>""",
                """<svg xmlns="http://www.w3.org/2000/svg" onload="x()"/>""",
                """<svg xmlns="http://www.w3.org/2000/svg"><image href="https://e.example/a.png"/></svg>""",
                """<svg xmlns="http://www.w3.org/2000/svg"><animate attributeName="x"/></svg>""",
                """<svg xmlns="http://www.w3.org/2000/svg"><filter id="f"/></svg>""",
                """<!DOCTYPE svg [<!ENTITY a "aaaa">]><svg xmlns="http://www.w3.org/2000/svg"/>"""]:
      let r = rasterizeSvg(bad, 100, 100)
      check r.image.isNone
      check "forbidden" in r.error or "DOCTYPE" in r.error

  test "no library: a clean card naming why, no crash":
    let saved = getEnv("RESVG_LIB_PATH")
    putEnv("RESVG_LIB_PATH", "/nonexistent/libresvg.so")
    resetResvgForTests()
    try:
      var caps = FastHtmlCapabilities()
      registerSvgResvgAddon(caps)
      let r = caps.svg(ChartSvg, 400, 400)
      check r.image.isNone and "libresvg not found" in r.error
      let doc = parseHtml(MediaPage)
      let plain = renderPlain(layoutPage(doc, extractForm(doc), 100, media = true, caps = caps),
                              extractForm(doc))
      check "[SVG: Error budget — libresvg not found" in plain
    finally:
      putEnv("RESVG_LIB_PATH", saved)
      resetResvgForTests()
    check resvgAvailable()

# ---------------------------------------------------------------------------

type Resp = object
  code: int
  body: string
  headers: HttpHeaders

proc call(url: string; headers: openArray[(string, string)] = []): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpGet, headers = newHttpHeaders(headers))
  Resp(code: r.code.int, body: waitFor r.body, headers: r.headers)

suite "FHA-AREQ24: the web surface (server.nim)":
  setup:
    let dir = freshDir("media-http")
    let qdir = addMediaQuestion(dir, "q-media", "Release review")
    writeFile(qdir / "tone.mp3", "\xFF\xFB\x90\x00" & repeat('\0', 400))
    writeFile(qdir / "tone.ogg", "OggS" & repeat('\0', 60))
    discard addQuestion(dir, "q-script", "Scripted", html = page("<p>x</p><script>document.title='s'</script>"))
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    let origin = "http://127.0.0.1:" & $srv.port.int
    let base = origin & "/t/tok/"
  teardown:
    srv.close()
    for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

  test "media and SVG types, and the CSP's media-src":
    for (file, mime) in [("greeting.wav", "audio/wav"), ("tone.mp3", "audio/mpeg"),
                         ("tone.ogg", "audio/ogg"), ("demo.mp4", "video/mp4"),
                         ("chart.svg", "image/svg+xml"), ("poster.png", "image/png")]:
      let r = call(base & "q/q-media/" & file)
      check r.code == 200
      check r.headers["content-type"] == mime
      check r.headers["accept-ranges"] == "bytes"
    let pg = call(origin & srv.pageBase("q-media"))
    check pg.code == 200
    let csp = $pg.headers["content-security-policy"]
    check "media-src 'self' blob: data:;" in csp
    check csp.endsWith("script-src 'self'")
    # An SVG opened on its own is sandboxed and fetches nothing.
    check "sandbox" in $call(base & "q/q-media/chart.svg").headers["content-security-policy"]

  test "Range: 206 Partial Content":
    let whole = readFile(qdir / "greeting.wav")
    let r = call(base & "q/q-media/greeting.wav", {"Range": "bytes=0-15"})
    check r.code == 206
    check r.body.len == 16 and r.body == whole[0 .. 15]
    check r.body.startsWith("RIFF")
    check r.headers["content-range"] == "bytes 0-15/" & $whole.len
    check r.headers["content-type"] == "audio/wav"
    let tail = call(base & "q/q-media/greeting.wav", {"Range": "bytes=-10"})
    check tail.code == 206 and tail.body == whole[^10 .. ^1]
    let open = call(base & "q/q-media/demo.mp4", {"Range": "bytes=8-"})
    check open.code == 206 and open.body.len == readFile(qdir / "demo.mp4").len - 8
    let past = call(base & "q/q-media/greeting.wav", {"Range": "bytes=999999-"})
    check past.code == 416
    check past.headers["content-range"] == "bytes */" & $whole.len
    # Several ranges: the whole file (allowed by RFC 9110).
    let multi = call(base & "q/q-media/greeting.wav", {"Range": "bytes=0-1,4-5"})
    check multi.code == 200 and multi.body.len == whole.len

  test "a scripted page: inline script allowed, flagged for the shell":
    let st = parseJson(call(base & "api/state").body)
    var scripted, plain: JsonNode
    for q in st["questions"]:
      if q["id"].getStr == "q-script": scripted = q
      if q["id"].getStr == "q-media": plain = q
    check scripted != nil and plain != nil
    let pq = core.find("q-script")
    check pq.portable and pq.scripted
    let csp = $call(origin & srv.pageBase("q-script")).headers["content-security-policy"]
    check "script-src 'self' 'unsafe-inline'" in csp
    check csp.endsWith("; sandbox allow-scripts")
    let one = parseJson(call(base & "api/questions/q-script").body)
    check one["portable"].getBool and one["scripted"].getBool
    check not parseJson(call(base & "api/questions/q-media").body)["scripted"].getBool

# ---------------------------------------------------------------------------

proc stubPlayer(dir: string): string =
  ## A player that logs its pid and arguments, then waits as that same process.
  result = dir / "stub-player.sh"
  writeFile(result, "#!/bin/sh\necho \"$$ $*\" >> \"" & dir & "/player.log\"\nexec sleep 30\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc logLines(dir: string): seq[string] =
  if fileExists(dir / "player.log"):
    for l in readFile(dir / "player.log").splitLines:
      if l.strip.len > 0: result.add l

proc waitLog(dir: string; n: int): bool =
  for _ in 0 ..< 200:
    if logLines(dir).len >= n: return true
    sleep(10)
  false

suite "FHA-AREQ24: audio and video add-ons and the terminal (audio.nim, video.nim, tui.nim)":
  test "probes: WAV exactly, MP4 from mvhd / tkhd":
    let w = parseWav(tinyWav(0.5, 8000), tinyWav(0.5, 8000).len)
    check w.format == "wav" and w.sampleRate == 8000 and w.channels == 1 and w.bitsPerSample == 16
    check abs(w.durationSecs - 0.5) < 0.001
    check w.describe == "WAV · 0:00.5 · 8000 Hz mono"
    let dir = freshDir("probe")
    writeFile(dir / "long.wav", tinyWav(2.25, 16000))
    check abs(probeMedia(dir / "long.wav").durationSecs - 2.25) < 0.001
    writeFile(dir / "demo.mp4", tinyMp4(2.5, 320, 180))
    let v = probeMedia(dir / "demo.mp4")
    check v.format == "mp4" and abs(v.durationSecs - 2.5) < 0.001
    check v.width == 320 and v.height == 180
    check probeMedia(dir / "missing.wav").error.len > 0

  test "Play starts the player on the exact file; Stop signals that pid only":
    let dir = freshDir("audio-play")
    writeFile(dir / "greeting.wav", tinyWav())
    putEnv("FASTHTML_ASK_AUDIO_PLAYER", stubPlayer(dir) & " --quiet")
    defer: delEnv("FASTHTML_ASK_AUDIO_PLAYER")
    let bystander = startProcess("sleep", args = ["30"], options = {poUsePath})
    defer: (bystander.terminate(); discard bystander.waitForExit())
    let a = newAudioAddon()
    let pb = a.play(dir / "greeting.wav")
    check pb.error == "" and pb.pid > 0
    check waitLog(dir, 1)
    check logLines(dir)[0] == $pb.pid & " --quiet " & dir / "greeting.wav"
    check alive(pb.pid) and a.running(pb.pid)
    check alive(bystander.processID)
    check not a.stop(bystander.processID)              # not one of its players
    check alive(bystander.processID)
    check a.stop(pb.pid)
    check not alive(pb.pid)                            # reaped: no such process
    check not a.running(pb.pid)
    check alive(bystander.processID)
    # Teardown stops every player it started, and nothing else.
    let p2 = a.play(dir / "greeting.wav")
    check alive(p2.pid)
    a.teardown()
    check not alive(p2.pid)
    check alive(bystander.processID)

  test "the terminal: cards become controls; switching questions stops the player":
    let dir = freshDir("media-tui")
    let qdir = addMediaQuestion(dir, "q-media", "Release review")
    discard addQuestion(dir, "q-later", "Later question", createdAt = "2026-12-18T10:00:00Z")
    putEnv("FASTHTML_ASK_AUDIO_PLAYER", stubPlayer(dir))
    defer: delEnv("FASTHTML_ASK_AUDIO_PLAYER")
    let bystander = startProcess("sleep", args = ["30"], options = {poUsePath})
    defer: (bystander.terminate(); discard bystander.waitForExit())
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    check core.current == "q-media"
    let t = newAskTui(newTerminalTestHarness(120, 80), core, "http://example.test/t/abc/", dir,
                      caps = fullCaps())
    t.paint()
    let screen = t.screenText.join("\n")
    check "♪ Audio: Greeting  · WAV · 0:00.5 · 8000 Hz mono" in screen
    check "▶ Video: demo.mp4  · MP4 · 0:02.5 · 320×180" in screen
    check "add-on not enabled" notin screen
    check t.mediaActionsOf == @[("Greeting", @[maPlay, maStop, maOpen]),
                                ("demo.mp4", @[maPlay, maStop, maWebUi])]
    # Play by the pointer, on the button's face.
    let row = t.screenText.mapIt(it).find(t.screenText.filterIt("[ ▶ Play ]" in it)[0])
    let col = t.screenText[row].find("[ ▶ Play ]")
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col + 2)))
    t.paint()
    check t.playing.pid > 0 and t.playing.kind == mkAudio and t.playing.qid == "q-media"
    let pid = t.playing.pid
    check waitLog(dir, 1)
    check logLines(dir)[0] == $pid & " " & qdir / "greeting.wav"
    check alive(pid)
    check t.screenText.anyIt("● playing" in it)
    check "Playing Greeting" in t.statusLine.lineText
    # Another question: the player is stopped, by its pid, and nothing else.
    check core.select("q-later")
    t.paint()
    check t.playing.pid == 0
    check not alive(pid)
    check alive(bystander.processID)
    check "Stopped playback (another question)" in t.statusLine.lineText
    # Back, Play by key, then teardown.
    check core.select("q-media")
    t.paint()
    check t.pressMedia("Greeting", maPlay)
    let pid2 = t.playing.pid
    check alive(pid2) and pid2 != pid
    check t.pressMedia("Greeting", maStop)
    check not alive(pid2) and t.playing.pid == 0
    check t.pressMedia("Greeting", maPlay)
    let pid3 = t.playing.pid
    check alive(pid3)
    t.shutdownMedia()
    check not alive(pid3)
    check alive(bystander.processID)
    check t.pressMedia("demo.mp4", maWebUi)
    check "http://example.test/t/abc/q/q-media/" in t.statusLine.lineText

  test "the graphics pipeline: inline SVG, the .svg image and the poster as cell pictures":
    let fonts = loadDefaultFontPack()
    doAssert fonts.hasTrueType, "set FASTHTML_FONT_DIR"
    let gfx = GraphicsConfig(tier: gtHalfBlock, textProse: true, cellW: DefaultCellW,
                             cellH: DefaultCellH, theme: rtkDark, fonts: fonts)
    let dir = freshDir("media-gfx")
    discard addMediaQuestion(dir, "q-media", "Release review")
    let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
    core.rescan()
    proc hasColour(t: AskTui; r, g, b: int): bool =
      for row in t.h.screenBuffer.rows:
        for c in row.cells:
          if (abs(int(c.fg.r) - r) + abs(int(c.fg.g) - g) + abs(int(c.fg.b) - b) <= 24) or
             (abs(int(c.bg.r) - r) + abs(int(c.bg.g) - g) + abs(int(c.bg.b) - b) <= 24):
            return true
      false
    let t = newAskTui(newTerminalTestHarness(120, 120), core, "http://example.test/t/abc/", dir,
                      gfx, fullCaps())
    t.paint()
    check not t.rasterFailed
    check t.pictures.len == 3                            # the poster, the chart, the .svg file
    check t.hasColour(255, 0, 0)                         # the chart's bar
    check t.hasColour(0, 0, 255)                         # its circle, and the poster's left half
    check t.hasColour(255, 255, 0)                       # the poster's right half
    check not t.screenText.anyIt("add-on not enabled" in it)
    check t.screenText.anyIt("[ ▶ Play ]" in it)
    # Negative control: the same page without add-ons draws only cards.
    let bare = newAskTui(newTerminalTestHarness(120, 120), core, "http://example.test/t/abc/", dir, gfx)
    bare.paint()
    check bare.pictures.len == 0
    check bare.screenText.anyIt("[SVG: Error budget — svg add-on not enabled]" in it)
    check not bare.hasColour(255, 255, 0)
