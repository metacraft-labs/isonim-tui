## test_real_fasthtml_ask — the `fasthtml-ask` binary in a real pty
## (docs/fasthtml-ask.md).
##
## Builds `tools/fasthtml_ask/fasthtml_ask.nim`, spawns it under TermAssert
## (a real pty, screen decoded by libvterm) on a temporary state directory
## with a 2 s undo window, and answers a question by keyboard. The same
## process is queried over HTTP, at the URL read off its first row. No
## stand-ins.
##
## falsifying_mutation: in `runApp`, skip `drv.writeRaw(bytes)` — nothing
##   renders and the first wait times out.
## falsifying_mutation: make `AskCore.submit` commit at once — the "no
##   answer while held" check fails.
## vacuity_guard: the answer file is checked absent during the window and
##   present (with the typed value) after it.
##
## test_real_fasthtml_ask_mouse_and_keys (FHA-M7) clicks with real SGR-1006
## reports (TermAssert encodes its 0-based cells 1-based on the wire, as a
## terminal does) at the cells where the radio options, the checkbox and the
## header buttons are drawn, and moves with Shift+Tab as the terminal sends
## it (`CSI Z`).
## falsifying_mutation: in `input/parser.translate`, pass termctl's 1-based
##   row / col through unchanged — the click on "( ) Canary" selects the
##   option below it and "(•) Canary" never appears.
## falsifying_mutation: make `isBackTab` ignore "shift+tab" — the typed "Z"
##   never reaches Region.
##
## test_real_fasthtml_ask_graphics_kitty / _unicode (FHA-M6) run the binary
## with `--graphics=kitty` (TMUX set to a socket that does not exist, so the
## uploads go through tmux's DCS passthrough and no tmux server is touched)
## and `--graphics=unicode`, with a byte transcript: the page is drawn as
## Kitty placeholders after one wrapped upload, or as octant cells with no
## graphics escape at all; the form under it is answered with real clicks and
## keys, and the app quits cleanly.
## falsifying_mutation: drop the Kitty upload in `AskTui.paint` — no
##   `ESC _ G a=T,U=1` in the transcript.
## falsifying_mutation: in `layoutPageHybrid`, serialize the form into the
##   picture — "( ) Canary" is never drawn as text and the wait times out.

import std/[unittest, times, os, osproc, json, strutils, httpclient, options]
from std/unicode import runeLen, runes
import term_assert
import ./test_helpers
import ./diagnostics

proc buildAskBinary(): string =
  ## Compile the app into the real-terminal bin directory (when stale).
  let here = currentSourcePath().parentDir()
  let repoRoot = here.parentDir().parentDir()
  let src = repoRoot / "tools" / "fasthtml_ask" / "fasthtml_ask.nim"
  result = realTerminalBinDir() / "fasthtml-ask"
  let cmd = "nim c --styleCheck:usages --styleCheck:error --mm:orc -d:release " &
            "--hints:off --warnings:off -o:" & quoteShell(result) & " " & quoteShell(src)
  let (output, code) = execCmdEx(cmd, workingDir = repoRoot)
  if code != 0:
    raise newException(IOError, "failed to compile fasthtml-ask:\n" & output)

proc writeQuestion(state, id, title, createdAt: string) =
  let dir = state / "queue" / id
  createDir(dir)
  writeFile(dir / "request.json", $(%*{"id": id, "title": title, "type": "custom_form",
    "created_at": createdAt, "asker": "host-a:w1", "html_entry": "index.html"}))
  writeFile(dir / "index.html", """<!doctype html><html><head><title>t</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>""" & title & """</h1><p>How many retries should the importer allow?</p>
<form><label for="n">Retries</label><input id="n" type="number" name="retries" value="3" data-ah-required>
<div class="ah-actions"><button data-ah-submit>Send</button></div></form></body></html>""")

proc writeDeployQuestion(state, id: string) =
  let dir = state / "queue" / id
  createDir(dir)
  writeFile(dir / "request.json", $(%*{"id": id, "title": "Deploy plan", "type": "custom_form",
    "created_at": "2026-12-16T10:00:00Z", "asker": "host-a:w1", "html_entry": "index.html"}))
  writeFile(dir / "index.html", """<!doctype html><html><head><title>t</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Deploy plan</h1><p>Pick how the build rolls out.</p>
<form><label for="r">Region</label><input id="r" type="text" name="region" value="eu-1">
<fieldset><legend>Strategy</legend>
<label><input type="radio" name="strategy" value="rolling" checked> Rolling</label>
<label><input type="radio" name="strategy" value="canary"> Canary</label>
<label><input type="radio" name="strategy" value="bluegreen"> Blue/green</label></fieldset>
<label><input type="checkbox" name="notify"> Notify on-call</label>
<div class="ah-actions"><button data-ah-submit>Send</button></div></form></body></html>""")

proc findText(sess: var TuiTestSession; needle: string; rows = 32; cols = 100): (int, int) =
  ## The (row, cell column) where `needle` is drawn, else (-1, -1).
  for r in 0 ..< rows:
    let line = sess.regionText(r, 0, cols, 1)
    let b = line.find(needle)
    if b >= 0: return (r, line[0 ..< b].runeLen)
  (-1, -1)

suite "real terminal: fasthtml-ask":
  test "test_real_fasthtml_ask_keyboard_answer":
    let bin = buildAskBinary()
    let root = getTempDir() / ("fasthtml-ask-pty-" & $getCurrentProcessId())
    removeDir(root)
    let state = root / "state"
    writeQuestion(state, "q-001", "Retry budget", "2026-12-16T10:00:00Z")
    writeQuestion(state, "q-002", "Cache size", "2026-12-16T10:01:00Z")
    let marker = root / "hook"
    var sess = newTuiTest(bin, @["--dir", state, "--host", "127.0.0.1",
                                 "--undo-window-secs", "2",
                                 "--on-answer-cmd", "printf '%s' > " & quoteShell(marker)])
               .width(100).height(32).spawn()
    let name = "test_real_fasthtml_ask_keyboard_answer"
    try:
      sess.waitForText("http://127.0.0.1:", initDuration(seconds = 10))
      sess.waitForText("Retries", initDuration(seconds = 5))
      let row0 = sess.regionText(0, 0, 100, 1)
      check "◀ Prev" in row0 and "1/2" in row0 and "2 pending" in row0
      let start = row0.find("http://")
      let url = row0[start .. ^1].splitWhitespace()[0]
      check sess.screenContents().contains("How many retries should the importer allow?")
      # The same process serves the page.
      let client = newHttpClient()
      let st = parseJson(client.getContent(url & "api/state"))
      check st["current"]["id"].getStr == "q-001"
      check client.getContent(url & "q/q-001/").contains("Retry budget")
      # Answer by keyboard: replace 3 with 6, Ctrl+S.
      sess.sendKey("backspace")
      sess.send("6")
      sess.sendControl('s')
      sess.waitForText("Sending the answer to", initDuration(seconds = 5))
      sess.waitForText("Cache size", initDuration(seconds = 5))
      check not fileExists(state / "answers" / "q-001.json")
      # Prev, cancel the send: the draft (6) is back, nothing written.
      sess.sendControl('p')
      sess.waitForText("This answer is being sent", initDuration(seconds = 5))
      sess.send("u")
      sess.waitForText("Cancelled sending", initDuration(seconds = 5))
      sleep(2500)
      discard sess.drainOutput()
      check not fileExists(state / "answers" / "q-001.json")
      check sess.screenContents().contains("│6 ")
      # Send again and let the window expire.
      sess.sendControl('s')
      sess.waitForText("Sending the answer to", initDuration(seconds = 5))
      var waited = 0
      while not fileExists(marker) and waited < 8000:
        sleep(100)
        waited += 100
        discard sess.drainOutput(5)
      let answer = parseFile(state / "answers" / "q-001.json")
      check answer["response"]["retries"].getInt == 6
      check answer["surface"].getStr == "tui"
      check readFile(state / "events.jsonl").contains("\"question.answered\"")
      check readFile(marker) == "q-001"
      sess.waitForText("1 pending", initDuration(seconds = 5))
      check parseJson(client.getContent(url & "api/state"))["total"].getInt == 1
      client.close()
      sess.sendControl('q')
      check sess.waitExit(initDuration(seconds = 5)).isSome
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()

  test "test_real_fasthtml_ask_mouse_and_keys":
    let bin = buildAskBinary()
    let root = getTempDir() / ("fasthtml-ask-pty-mouse-" & $getCurrentProcessId())
    removeDir(root)
    let state = root / "state"
    writeDeployQuestion(state, "q-001")
    writeQuestion(state, "q-002", "Cache size", "2026-12-16T10:01:00Z")
    var sess = newTuiTest(bin, @["--dir", state, "--host", "127.0.0.1",
                                 "--undo-window-secs", "1"])
               .width(100).height(32).spawn()
    let name = "test_real_fasthtml_ask_mouse_and_keys"
    try:
      sess.waitForText("( ) Canary", initDuration(seconds = 10))
      check sess.screenContents().contains("(•) Rolling")
      # A real click on the row where Canary is drawn selects Canary — not
      # the option below it (the 1-based report taken as 0-based).
      let (cr, cc) = sess.findText("( ) Canary")
      check cr > 2
      sess.sendMouseClick(cr, cc + 4)
      sess.waitForText("(•) Canary", initDuration(seconds = 5))
      check sess.screenContents().contains("( ) Rolling")
      check sess.screenContents().contains("( ) Blue/green")
      let (br, bc) = sess.findText("( ) Blue/green")
      check br == cr + 1
      sess.sendMouseClick(br, bc + 1)
      sess.waitForText("(•) Blue/green", initDuration(seconds = 5))
      check sess.screenContents().contains("( ) Canary")
      # The checkbox under the pointer.
      let (kr, kc) = sess.findText("[ ] Notify on-call")
      sess.sendMouseClick(kr, kc + 6)
      sess.waitForText("[x] Notify on-call", initDuration(seconds = 5))
      # Header buttons, at their own cells.
      let (_, nc) = sess.findText("Next ▶")
      sess.sendMouseClick(0, nc + 1)
      sess.waitForText("Cache size", initDuration(seconds = 5))
      check "2/2" in sess.regionText(0, 0, 100, 1)
      let (_, pc) = sess.findText("◀ Prev")
      sess.sendMouseClick(0, pc)
      sess.waitForText("Deploy plan", initDuration(seconds = 5))
      check "1/2" in sess.regionText(0, 0, 100, 1)
      sess.waitForText("(•) Blue/green", initDuration(seconds = 5))   # the draft was kept
      # Focus: the last click left it on the checkbox; Shift+Tab (CSI Z)
      # twice goes back over the radios to Region, whose caret is drawn
      # in reverse video after its text.
      sess.sendKey("Shift+Tab")
      sess.sendKey("Shift+Tab")
      sess.waitForText("▶ Region", initDuration(seconds = 5))
      let (rr, rc) = sess.findText("│eu-1")
      check rr > 0
      check caReverse in sess.cellAt(rr, rc + 5).attrs
      sess.send("Z")
      sess.waitForText("│eu-1Z", initDuration(seconds = 5))
      # Send from anywhere; the answer has what the mouse and keys set.
      sess.sendControl('s')
      sess.waitForText("Sending the answer to", initDuration(seconds = 5))
      var waited = 0
      while not fileExists(state / "answers" / "q-001.json") and waited < 8000:
        sleep(100)
        waited += 100
        discard sess.drainOutput(5)
      let answer = parseFile(state / "answers" / "q-001.json")
      check answer["response"]["strategy"].getStr == "bluegreen"
      check answer["response"]["region"].getStr == "eu-1Z"
      check answer["response"]["notify"].getBool == true
      sess.sendControl('q')
      check sess.waitExit(initDuration(seconds = 5)).isSome
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()

proc graphicsSession(bin, state, mode: string; tmuxEnv: bool): TuiTestSession =
  var b = newTuiTest(bin, @["--dir", state, "--host", "127.0.0.1", "--undo-window-secs", "1",
                            "--graphics=" & mode])
          .width(100).height(32).transcript()
          .envRemove("TMUX", "TMUX_PANE", "KITTY_WINDOW_ID", "TERM_PROGRAM", "FASTHTML_ASK_GRAPHICS")
  if tmuxEnv: b = b.envSet("TMUX", "/nonexistent/fasthtml-ask-test-socket,1,0")
  b.spawn()

proc answerByMouseAndKeys(sess: var TuiTestSession; state: string) =
  sess.waitForText("( ) Canary", initDuration(seconds = 15))
  let (cr, cc) = sess.findText("( ) Canary")
  check cr > 2
  sess.sendMouseClick(cr, cc + 4)
  sess.waitForText("(•) Canary", initDuration(seconds = 5))
  let (rr, rc) = sess.findText("│eu-1")
  check rr > 0
  sess.sendMouseClick(rr, rc + 6)
  sess.send("Z")
  sess.waitForText("│eu-1Z", initDuration(seconds = 5))
  sess.sendControl('s')
  var waited = 0
  while not fileExists(state / "answers" / "q-001.json") and waited < 8000:
    sleep(100)
    waited += 100
    discard sess.drainOutput(5)
  let answer = parseFile(state / "answers" / "q-001.json")
  check answer["response"]["strategy"].getStr == "canary"
  check answer["response"]["region"].getStr == "eu-1Z"
  sess.sendControl('q')
  let code = sess.waitExit(initDuration(seconds = 5))
  check code.isSome
  check code.get == 0

suite "real terminal: fasthtml-ask graphics (FHA-M6)":
  test "test_real_fasthtml_ask_graphics_kitty":
    let bin = buildAskBinary()
    let root = getTempDir() / ("fasthtml-ask-pty-gfx-kitty-" & $getCurrentProcessId())
    removeDir(root)
    let state = root / "state"
    writeDeployQuestion(state, "q-001")
    var sess = graphicsSession(bin, state, "kitty", tmuxEnv = true)
    let name = "test_real_fasthtml_ask_graphics_kitty"
    try:
      sess.waitForText("( ) Canary", initDuration(seconds = 15))
      let tr = sess.transcriptBytes
      check sess.transcriptDroppedBytes == 0
      check "\x1bPtmux;\x1b\x1b_Ga=T,U=1," in tr        # the upload, through tmux
      check "\u{10EEEE}" in tr                            # the placeholder cells
      check "Pick how the build rolls out." notin sess.screenContents()   # drawn, not typed
      sess.answerByMouseAndKeys(state)
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()

  test "test_real_fasthtml_ask_graphics_unicode":
    let bin = buildAskBinary()
    let root = getTempDir() / ("fasthtml-ask-pty-gfx-unicode-" & $getCurrentProcessId())
    removeDir(root)
    let state = root / "state"
    writeDeployQuestion(state, "q-001")
    var sess = graphicsSession(bin, state, "unicode", tmuxEnv = false)
    let name = "test_real_fasthtml_ask_graphics_unicode"
    try:
      sess.waitForText("( ) Canary", initDuration(seconds = 15))
      let tr = sess.transcriptBytes
      check sess.transcriptDroppedBytes == 0
      check "\x1b_G" notin tr and "\x1bPq" notin tr and "\x1b]1337" notin tr
      var octants = 0
      for ch in tr.runes:
        if int(ch) in 0x1CD00 .. 0x1CDE5: inc octants
      check octants > 20
      sess.answerByMouseAndKeys(state)
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()
