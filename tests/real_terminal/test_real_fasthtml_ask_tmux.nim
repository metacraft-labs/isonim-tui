## test_real_fasthtml_ask_tmux — `fasthtml-ask` pictures inside a real tmux
## (FHA-AREQ17, docs/fasthtml-ask.md "Graphics in the terminal").
##
## Private tmux servers (`-S` sockets in a temporary directory, the
## operator's options: `allow-passthrough on`, `terminal-features
## tmux*:sixel`, a 4 MiB `input-buffer-size`) run the built binary on a real
## pty; what tmux keeps of the pane is read back with `capture-pane`, what the
## app wrote with `pipe-pane -O`.
##
## tmux gives a DCS / OSC / APC five seconds from its start before it resets
## to the ground state and prints what follows as text (`input.c`,
## `input_start_ground_timer`). A tmux that takes a long escape in slowly —
## busy with other panes and clients, on a platform whose ptys hand over
## little at a time — so draws a wall of base64 where the picture was. The
## pane runs the app behind `slow_pty_relay`, which hands its output to
## tmux at 40 KB/s: the same thing, deterministically.
##
## test_real_tmux_negative_control: one picture as a single passthrough
##   escape (the shape written before) through the same slow pane: tmux
##   prints its base64 (vacuity guard for the scanner and the relay).
## test_real_tmux_iterm2_slow_pane: `--graphics=iterm2`: the picture goes
##   out as iTerm2 multipart escapes, every one short, and no base64 is
##   left in the pane.
## test_real_tmux_sixel_slow_pane: `--graphics=sixel`: Sixel bands, every
##   one short, no Sixel data printed.
## test_real_tmux_auto_follows_clients: `--graphics=auto` with the stale
##   `TERM_PROGRAM=iTerm.app` / `LC_TERMINAL=iTerm2` of a server started
##   from iTerm2: no client → text; a nested tmux whose own client is a
##   Sixel terminal (a pty here that answers DA1 with 4 and XTVERSION as
##   iTerm2) → Sixel, which reaches that terminal through both tmuxes; that
##   client replaced by a real `mosh-server` / `mosh-client` → media mode:
##   the prose as text, the chart as half-block cells, no picture escape
##   (skipped, said so, when mosh is not installed).
## test_real_tmux_sixel_beside_mosh (FHA-AREQ18): a Sixel terminal and a
##   real mosh client attached to the app's session at once: native Sixel,
##   in bands, reaching the Sixel terminal; the mosh client's screen keeps
##   the text and shows no escape debris.
## test_real_tmux_self_nested_mosh (FHA-AREQ18, the m4 layout): the app's
##   window linked into a second session whose only client is a tmux client
##   running in a pane of the SAME server, that pane's session viewed over
##   mosh: never Sixel (nobody would see it) — media mode.
## test_real_tmux_wedged_server_http_prompt: the tmux server the app asks
##   about is stopped (SIGSTOP on our own private server): the app starts,
##   and every HTTP request in the next 9 s is answered within a second —
##   the probing runs on its own thread, each command killed after
##   `ProbeTimeoutMs`.
##
## falsifying_mutation: in `overlayBytes`, write the iTerm2 picture as one
##   `iterm2Inline` escape under tmux again — the iterm2 test finds base64
##   in the pane.
## falsifying_mutation: in `sixelBands`, emit the whole slice as one Sixel —
##   the sixel test finds an escape over `MaxEscapeBytes` (and, slow enough,
##   Sixel data printed).
## falsifying_mutation: in `chooseTier`, read `TERM_PROGRAM` / `LC_TERMINAL`
##   under tmux again — the auto test finds iTerm2 escapes with no client.
## falsifying_mutation: make `showsSixel` skip a nested client's own clients
##   AND `anyMosh` ignore them (each guards the mosh case alone) — the mosh
##   phase keeps Sixel.
## falsifying_mutation: in `chooseUnderTmux`, drop the `anySixel` branch
##   (back to "every client must show Sixel") — sixel_beside_mosh finds no
##   Sixel.
## falsifying_mutation: in `probeTmux`, stop at a client nested in our own
##   server (`outerSock == here: break`, as a73fe97 did) — self_nested_mosh
##   finds Sixel.
## falsifying_mutation: in `runApp`, read `tmuxClientsSignature` on the loop
##   again (synchronously, every 2 s) — wedged_server finds requests that
##   take the whole probe timeout.

import std/[os, osproc, strutils, times, monotimes, unittest, posix, sequtils, termios]
import nim_pty
import isonim_tui/fasthtml/rich_html/emit
import isonim_tui/fasthtml/graphics

var TiocSWinSz {.importc: "TIOCSWINSZ", header: "<sys/ioctl.h>".}: culong

const
  Rate = 40_000          ## bytes a second the slow pane takes in
  Cols = 100
  Rows = 32

proc repoRoot(): string = currentSourcePath().parentDir.parentDir.parentDir

proc build(src, output: string) =
  let cmd = "nim c --styleCheck:usages --styleCheck:error --mm:orc -d:release --threads:on " &
            "--hints:off --warnings:off -o:" & quoteShell(output) & " " & quoteShell(src)
  let (log, code) = execCmdEx(cmd, workingDir = repoRoot())
  if code != 0: raise newException(IOError, "failed to compile " & src & ":\n" & log)

var binDir = getTempDir() / ("fasthtml-ask-tmux-bin-" & $getCurrentProcessId())
createDir(binDir)
let askBin = binDir / "fasthtml-ask"
let relayBin = binDir / "slow_pty_relay"
build(repoRoot() / "tools" / "fasthtml_ask" / "fasthtml_ask.nim", askBin)
build(repoRoot() / "tests" / "real_terminal" / "slow_pty_relay.nim", relayBin)

type Tmux = object
  sock, conf: string

proc run(t: Tmux; args: varargs[string]): string =
  ## `tmux args…`'s output, through a file: a server the command starts
  ## would hold a pipe open for good.
  let outFile = t.sock & ".out"
  var cmd = "tmux -S " & quoteShell(t.sock) & " -f " & quoteShell(t.conf)
  for a in args: cmd.add " " & quoteShell(a)
  discard execShellCmd(cmd & " < /dev/null > " & quoteShell(outFile) & " 2>&1")
  result = try: readFile(outFile) except IOError: ""

proc kill(t: Tmux) = discard t.run("kill-server")

proc newRoot(name: string): string =
  result = getTempDir() / ("fha-tmux-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)
  writeFile(result / "tmux.conf", """set -g default-terminal "tmux-256color"
set -as terminal-features ",*:RGB:hyperlinks"
set -as terminal-features ",tmux*:sixel"
set -g allow-passthrough on
set -qs input-buffer-size 4194304
set -g history-limit 50000
set -g status off
""")

proc tmuxAt(root, name: string): Tmux = Tmux(sock: root / (name & ".sock"), conf: root / "tmux.conf")

proc writeQuestion(state: string) =
  let dir = state / "queue" / "q-001"
  createDir(dir)
  writeFile(dir / "request.json", """{"id":"q-001","title":"Deploy plan","type":"custom_form",""" &
    """"created_at":"2026-12-16T10:00:00Z","asker":"host-a:w1","html_entry":"index.html"}""")
  var body = ""
  for i in 1 .. 5:
    body.add "<h2>Stage " & $i & "</h2><p>" &
      "The importer retries failed batches with exponential backoff; each retry re-reads the " &
      "manifest, checks every shard and reports progress to the coordinator. ".repeat(3) &
      "</p><ul><li>alpha</li><li>beta</li><li>gamma</li></ul>"
  writeFile(dir / "index.html", "<!doctype html><html><head><title>t</title></head><body>" &
    "<h1>Deploy plan</h1><p>Pick how the build rolls out.</p>" &
    """<figure data-ah-chart='{"type":"bar","x":["mon","tue","wed"],"series":[{"name":"errors",""" &
    """"values":[3,7,5]}]}'><figcaption>Errors per day</figcaption></figure>""" & body &
    """<form><label for="r">Region</label><input id="r" type="text" name="region" value="eu-1">
<fieldset><legend>Strategy</legend>
<label><input type="radio" name="strategy" value="rolling" checked> Rolling</label>
<label><input type="radio" name="strategy" value="canary"> Canary</label></fieldset>
<div class="ah-actions"><button data-ah-submit>Send</button></div></form></body></html>""")

proc longestBase64Run(s: string): int =
  ## The longest run of base64 characters: a sentence has spaces every few
  ## letters, a leaked picture none for thousands.
  var run = 0
  for ch in s:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9', '+', '/'}:
      inc run
      result = max(result, run)
    else: run = 0

proc longestSixelRun(s: string): int =
  ## Sixel data printed as text: `#`, `;`, digits and the sixel characters.
  var run = 0
  for ch in s:
    if ch in {'#', ';', '!', '$', '-'} or ch in '0'..'9' or ch in '?'..'~':
      inc run
      result = max(result, run)
    else: run = 0

proc stringEscapes(raw: string): seq[string] =
  ## Every DCS (`ESC P … ESC \`) in `raw`, a passthrough's doubled ESCs
  ## kept inside it.
  var i = 0
  while true:
    let a = raw.find("\x1bP", i)
    if a < 0: break
    var b = a + 2
    while true:
      b = raw.find("\x1b\\", b)
      if b < 0 or raw[b - 1] != '\x1b': break
      b += 2
    if b < 0: break
    result.add raw[a .. b + 1]
    i = b + 2

proc pane(t: Tmux; target = "q"): string =
  ## What tmux keeps of the pane, history included, wrapped lines joined.
  t.run("capture-pane", "-p", "-J", "-S", "-", "-t", target)

proc waitUntil(cond: proc (): bool; secs: float): bool =
  let stop = getMonoTime() + initDuration(milliseconds = int(secs * 1000))
  while getMonoTime() < stop:
    if cond(): return true
    sleep(200)
  cond()

proc waitQuiet(path: string; quietSecs, maxSecs: float) =
  ## Until the file has not grown for `quietSecs`.
  var last = -1
  var since = getMonoTime()
  let stop = getMonoTime() + initDuration(milliseconds = int(maxSecs * 1000))
  while getMonoTime() < stop:
    let n = (if fileExists(path): int(getFileSize(path)) else: 0)
    if n != last:
      last = n
      since = getMonoTime()
    elif getMonoTime() - since > initDuration(milliseconds = int(quietSecs * 1000)):
      return
    sleep(200)

proc startSlowPane(t: Tmux; root, command: string): string =
  ## A detached session whose pane runs `command` behind the slow relay;
  ## the raw output file.
  result = root / "pane.raw"
  discard t.run("new-session", "-d", "-s", "q", "-x", $Cols, "-y", $Rows,
                relayBin & " " & $Rate & " " & command & "; sleep 600")
  discard t.run("pipe-pane", "-O", "-t", "q", "cat >> " & quoteShell(result))

proc askCommand(state, mode: string; env = ""): string =
  "env -u TERM_PROGRAM -u LC_TERMINAL -u KITTY_WINDOW_ID -u FASTHTML_ASK_GRAPHICS " & env & " " &
    quoteShell(askBin) & " --dir " & quoteShell(state) & " --host 127.0.0.1 --graphics=" & mode

suite "real tmux: fasthtml-ask pictures (FHA-AREQ17)":
  test "test_real_tmux_negative_control":
    let root = newRoot("neg")
    let t = tmuxAt(root, "a")
    # One 300 KB picture as a single passthrough escape: 10 s at 40 KB/s.
    var payload = newSeq[byte](300_000)
    var x = 0x2545F491'u32
    for b in payload.mitems:
      x = x xor (x shl 13); x = x xor (x shr 17); x = x xor (x shl 5)
      b = byte(x and 0xFF)
    writeFile(root / "one.esc", tmuxPassthrough(iterm2Inline(payload, 40, 20)) & "AFTER\r\n")
    try:
      discard t.startSlowPane(root, "cat " & quoteShell(root / "one.esc"))
      check waitUntil(proc (): bool = "AFTER" in t.pane, 25)
      sleep(500)
      let leaked = longestBase64Run(t.pane)
      echo "  negative control: ", leaked, " base64 characters printed in the pane"
      check leaked > 10_000
    finally:
      t.kill()

  test "test_real_tmux_iterm2_slow_pane":
    let root = newRoot("iterm2")
    let state = root / "state"
    writeQuestion(state)
    let t = tmuxAt(root, "a")
    try:
      let raw = t.startSlowPane(root, askCommand(state, "iterm2"))
      check waitUntil(proc (): bool = "Deploy plan" in t.pane, 20)
      waitQuiet(raw, 2.0, 60)
      sleep(6000)                       # past tmux's five seconds
      let output = readFile(raw)
      let es = stringEscapes(output)
      check es.len > 20                 # the picture went out, in parts
      check "\x1bPtmux;\x1b\x1b]1337;MultipartFile=inline=1;" in output
      check "]1337;File=" notin output
      var longest = 0
      for e in es: longest = max(longest, e.len)
      echo "  iterm2: ", es.len, " escapes, the longest ", longest, " bytes"
      check longest <= MaxEscapeBytes + 64
      let text = t.pane
      check "Deploy plan" in text and "^Q quit" in text
      check "Pick how the build rolls out." notin text     # drawn, not typed
      let leaked = longestBase64Run(text)
      check leaked < 64
    finally:
      t.kill()

  test "test_real_tmux_sixel_slow_pane":
    let root = newRoot("sixel")
    let state = root / "state"
    writeQuestion(state)
    let t = tmuxAt(root, "a")
    try:
      let raw = t.startSlowPane(root, askCommand(state, "sixel"))
      check waitUntil(proc (): bool = "Deploy plan" in t.pane, 20)
      waitQuiet(raw, 2.0, 60)
      sleep(6000)
      let output = readFile(raw)
      let es = stringEscapes(output)
      check es.len > 3
      check es.allIt(it.startsWith("\x1bP") and not it.startsWith("\x1bPtmux;"))
      var longest = 0
      for e in es: longest = max(longest, e.len)
      echo "  sixel: ", es.len, " bands, the longest ", longest, " bytes"
      check longest <= MaxEscapeBytes + 64
      let text = t.pane
      check "Deploy plan" in text and "^Q quit" in text
      check longestBase64Run(text) < 64
      check longestSixelRun(text) < 64
    finally:
      t.kill()

  test "test_real_tmux_auto_follows_clients":
    let root = newRoot("auto")
    let state = root / "state"
    writeQuestion(state)
    let a = tmuxAt(root, "a")       # the app's tmux
    let o = tmuxAt(root, "o")       # an outer tmux, nesting a's client
    let m = tmuxAt(root, "m")       # holds mosh-client's terminal
    var outerTerm: PtySession
    var outerLog = ""
    var termUp = false
    var moshPid = 0
    proc pump(secs: float) =
      ## The outer terminal at work: read, answer DA1 (Sixel) and
      ## XTVERSION (iTerm2), as iTerm2 does.
      let stop = getMonoTime() + initDuration(milliseconds = int(secs * 1000))
      var buf = newSeq[byte](65536)
      while getMonoTime() < stop:
        let n = outerTerm.read(buf, initDuration(milliseconds = 50))
        if n <= 0: continue
        let tail = outerLog[max(0, outerLog.len - 16) .. ^1]
        var chunk = newString(n)
        for i in 0 ..< n: chunk[i] = char(buf[i])
        outerLog.add chunk
        let look = tail & chunk
        var answer = ""
        if "\x1b[c" in look or "\x1b[0c" in look: answer.add "\x1b[?62;4;22c"
        if "\x1b[>q" in look or "\x1b[>0q" in look: answer.add "\x1bP>|iTerm2 3.6.1\x1b\\"
        if "\x1b[16t" in look: answer.add "\x1b[6;20;10t"
        if answer.len > 0: outerTerm.write(answer.toOpenArrayByte(0, answer.high))
    try:
      discard a.run("new-session", "-d", "-s", "q", "-x", $Cols, "-y", $Rows,
                    askCommand(state, "auto", "TERM_PROGRAM=iTerm.app LC_TERMINAL=iTerm2") &
                      "; sleep 600")
      let raw = root / "pane.raw"
      discard a.run("pipe-pane", "-O", "-t", "q", "cat >> " & quoteShell(raw))
      # No client: nobody to show a picture to, and the stale iTerm2
      # environment is not believed.
      check waitUntil(proc (): bool = "Pick how the build rolls out." in a.pane, 20)
      sleep(1500)
      var output = readFile(raw)
      check not hasGraphicsEscape(output)
      check "1337" notin output
      check waitUntil(proc (): bool = "▀" in a.run("capture-pane", "-p", "-t", "q"), 10)  # media: the chart
      # A nested tmux whose client is a Sixel terminal: Sixel.
      var mark = output.len
      discard o.run("new-session", "-d", "-s", "outer", "-x", $Cols, "-y", $(Rows + 1),
                    "env -u TMUX tmux -S " & quoteShell(a.sock) & " -f " & quoteShell(a.conf) &
                      " attach -t q")
      var env: seq[(string, string)] = @[]
      for k, v in envPairs():
        if k notin ["TMUX", "TMUX_PANE", "TERM"]: env.add (k, v)   # TERM set below, once
      env.add ("TERM", "xterm-256color")
      outerTerm = spawnPty(findExe("tmux", followSymlinks = false), ["-S", o.sock, "-f", o.conf, "attach", "-t", "outer"], env,
                           SpawnOptions(cols: Cols, rows: Rows + 2))
      termUp = true
      var ws = IOctl_WinSize(ws_row: uint16(Rows + 2), ws_col: uint16(Cols),
                             ws_xpixel: uint16(Cols * 10), ws_ypixel: uint16((Rows + 2) * 20))
      discard ioctl(outerTerm.fileDescriptor, TiocSWinSz, addr ws)
      var sawSixel = false
      let stop = getMonoTime() + initDuration(seconds = 25)
      while getMonoTime() < stop and not sawSixel:
        pump(0.5)
        sawSixel = stringEscapes(readFile(raw)[mark .. ^1]).len > 0
      if not sawSixel:                  # what tmux saw, for the failure report
        echo "  a's clients: ", a.run("list-clients", "-F", "#{client_pid} #{client_termname} [#{client_termtype}] #{client_termfeatures}")
        echo "  o's clients: ", o.run("list-clients", "-F", "#{client_pid} #{client_termname} [#{client_termtype}] #{client_termfeatures}")
        echo "  bytes the outer terminal read: ", outerLog.len
      check sawSixel
      pump(3.0)
      output = readFile(raw)[mark .. ^1]
      check hasSixel(output)
      check "1337" notin output and "\x1b_G" notin output and "\x1bPtmux;" notin output
      check stringEscapes(output).allIt(it.len <= MaxEscapeBytes + 64)
      # ...and reached the terminal behind both tmuxes.
      check outerLog.count("\x1bP") > 0 and "q\"" in outerLog
      check longestBase64Run(outerLog) < 64
      check longestBase64Run(a.pane) < 64 and longestSixelRun(a.pane) < 64
      # That terminal replaced by mosh: text again.
      if findExe("mosh-server").len == 0 or findExe("mosh-client").len == 0:
        echo "  SKIPPED the mosh phase: mosh-server / mosh-client not installed"
      else:
        outerTerm.terminate()
        outerTerm.close()
        termUp = false
        mark = readFile(raw).len
        discard execShellCmd("mosh-server new -i 127.0.0.1 -- env TERM=xterm-256color " &
                             "tmux -S " & quoteShell(o.sock) & " -f " & quoteShell(o.conf) &
                             " attach -t outer < /dev/null > " & quoteShell(root / "mosh.out") & " 2>&1")
        let moshOut = readFile(root / "mosh.out")
        var port, key = ""
        for line in moshOut.splitLines:
          let f = line.splitWhitespace
          if f.len >= 4 and f[0] == "MOSH" and f[1] == "CONNECT": (port, key) = (f[2], f[3])
          let p = line.find("pid = ")
          if p >= 0: moshPid = parseInt(line[p + 6 .. ^1].strip(chars = {' ', ']'}))
        check port.len > 0 and key.len > 0
        discard m.run("new-session", "-d", "-x", $Cols, "-y", $(Rows + 2),
                      "MOSH_KEY=" & key & " mosh-client 127.0.0.1 " & port)
        check waitUntil(proc (): bool = "Pick how the build rolls out." in a.run(
                          "capture-pane", "-p", "-t", "q"), 20)
        sleep(1000)
        output = readFile(raw)[mark .. ^1]
        check not hasGraphicsEscape(output)
        check longestBase64Run(a.pane) < 64
        # Media mode: the prose is text, the chart half-block cells — and
        # the mosh client's own screen shows both.
        check waitUntil(proc (): bool = "▀" in a.run("capture-pane", "-p", "-t", "q"), 10)
        check waitUntil(proc (): bool = "Pick how the build rolls out." in m.run("capture-pane", "-p"), 10)
    finally:
      if termUp:
        outerTerm.terminate()
        outerTerm.close()
      m.kill()
      o.kill()
      a.kill()
      if moshPid > 0: discard posix.kill(Pid(moshPid), SIGTERM)

# ----------------------------------------------------------------------------
# FHA-AREQ18: mixed clients, self-nesting, a wedged server
# ----------------------------------------------------------------------------

proc haveMosh(): bool = findExe("mosh-server").len > 0 and findExe("mosh-client").len > 0

proc startMosh(root, name, command: string; m: Tmux; rows: int): int =
  ## A real mosh session on loopback: `mosh-server` running `command`, its
  ## `mosh-client` in a session of `m`. The server's pid (ours to stop).
  let outFile = root / (name & ".mosh.out")
  discard execShellCmd("mosh-server new -i 127.0.0.1 -- env TERM=xterm-256color " & command &
                       " < /dev/null > " & quoteShell(outFile) & " 2>&1")
  var port, key = ""
  for line in readFile(outFile).splitLines:
    let f = line.splitWhitespace
    if f.len >= 4 and f[0] == "MOSH" and f[1] == "CONNECT": (port, key) = (f[2], f[3])
    let p = line.find("pid = ")
    if p >= 0: result = parseInt(line[p + 6 .. ^1].strip(chars = {' ', ']'}))
  doAssert port.len > 0 and key.len > 0, "mosh-server did not start: " & readFile(outFile)
  discard m.run("new-session", "-d", "-s", name, "-x", $Cols, "-y", $rows,
                "MOSH_KEY=" & key & " mosh-client 127.0.0.1 " & port)

type SixelTerm = object
  ## A pty running `tmux attach` whose terminal answers DA1 with Sixel and
  ## XTVERSION as iTerm2, as iTerm2 does; what it was sent is kept.
  pty: PtySession
  log: string

proc attachSixelTerm(t: Tmux; session: string; rows: int): SixelTerm =
  var env: seq[(string, string)] = @[]
  for k, v in envPairs():
    if k notin ["TMUX", "TMUX_PANE", "TERM"]: env.add (k, v)   # TERM set below, once
  env.add ("TERM", "xterm-256color")
  result.pty = spawnPty(findExe("tmux", followSymlinks = false),
                        ["-S", t.sock, "-f", t.conf, "attach", "-t", session], env,
                        SpawnOptions(cols: Cols, rows: rows))
  var ws = IOctl_WinSize(ws_row: uint16(rows), ws_col: uint16(Cols),
                         ws_xpixel: uint16(Cols * 10), ws_ypixel: uint16(rows * 20))
  discard ioctl(result.pty.fileDescriptor, TiocSWinSz, addr ws)

proc pump(st: var SixelTerm; secs: float) =
  let stop = getMonoTime() + initDuration(milliseconds = int(secs * 1000))
  var buf = newSeq[byte](65536)
  while getMonoTime() < stop:
    let n = st.pty.read(buf, initDuration(milliseconds = 50))
    if n <= 0: continue
    let tail = st.log[max(0, st.log.len - 16) .. ^1]
    var chunk = newString(n)
    for i in 0 ..< n: chunk[i] = char(buf[i])
    st.log.add chunk
    let look = tail & chunk
    var answer = ""
    if "\x1b[c" in look or "\x1b[0c" in look: answer.add "\x1b[?62;4;22c"
    if "\x1b[>q" in look or "\x1b[>0q" in look: answer.add "\x1bP>|iTerm2 3.6.1\x1b\\"
    if "\x1b[16t" in look: answer.add "\x1b[6;20;10t"
    if answer.len > 0: st.pty.write(answer.toOpenArrayByte(0, answer.high))

suite "real tmux: FHA-AREQ18 mixed clients":
  test "test_real_tmux_sixel_beside_mosh":
    if not haveMosh():
      echo "  SKIPPED: mosh-server / mosh-client not installed"
      skip()
    else:
      let root = newRoot("mixed")
      let state = root / "state"
      writeQuestion(state)
      let a = tmuxAt(root, "a")
      let m = tmuxAt(root, "m")
      var term: SixelTerm
      var termUp = false
      var moshPid = 0
      try:
        discard a.run("new-session", "-d", "-s", "q", "-x", $Cols, "-y", $Rows,
                      askCommand(state, "auto") & "; sleep 600")
        let raw = root / "pane.raw"
        discard a.run("pipe-pane", "-O", "-t", "q", "cat >> " & quoteShell(raw))
        # First the stale mosh client alone: media mode, no escape.
        moshPid = startMosh(root, "viewer", "tmux -S " & quoteShell(a.sock) & " -f " &
                            quoteShell(a.conf) & " attach -t q", m, Rows)
        check waitUntil(proc (): bool = "Pick how the build rolls out." in m.run("capture-pane", "-p", "-t", "viewer"), 25)
        sleep(2500)
        check not hasGraphicsEscape(readFile(raw))
        check "▀" in a.run("capture-pane", "-p", "-t", "q")
        # A Sixel terminal attaches beside it: Sixel, for that terminal.
        let mark = readFile(raw).len
        term = a.attachSixelTerm("q", Rows)
        termUp = true
        var sawSixel = false
        let stop = getMonoTime() + initDuration(seconds = 25)
        while getMonoTime() < stop and not sawSixel:
          term.pump(0.5)
          sawSixel = stringEscapes(readFile(raw)[mark .. ^1]).len > 0
        if not sawSixel:
          echo "  a's clients: ", a.run("list-clients", "-F", "#{client_pid} #{client_termname} [#{client_termtype}] #{client_termfeatures}")
        check sawSixel
        term.pump(3.0)
        let output = readFile(raw)[mark .. ^1]
        check hasSixel(output)
        check stringEscapes(output).allIt(it.len <= MaxEscapeBytes + 64)
        check "\x1bPtmux;" notin output and "1337" notin output
        check term.log.count("\x1bP") > 0 and "q\"" in term.log      # it reached the Sixel terminal
        # The mosh viewer: the title as text, no escape debris.
        var longest = 0
        for e in stringEscapes(output): longest = max(longest, e.len)
        echo "  beside mosh: ", stringEscapes(output).len, " Sixel escapes, the longest ", longest, " bytes"
        # The mosh viewer: the text, and in the picture areas tmux's own
        # placeholder for a client without Sixel (`SIXEL IMAGE (WxH)+++`) —
        # never escape debris.
        let mv = m.run("capture-pane", "-p", "-t", "viewer")
        check "Deploy plan" in mv
        check "SIXEL IMAGE (" in mv
        var rest = ""
        for line in mv.splitLines:
          if not line.startsWith("SIXEL IMAGE ("): rest.add line & "\n"
        if longestBase64Run(rest) >= 64 or longestSixelRun(rest) >= 64: echo "  the mosh viewer:\n", mv
        check longestBase64Run(rest) < 64 and longestSixelRun(rest) < 64
      finally:
        if termUp:
          term.pty.terminate()
          term.pty.close()
        m.kill()
        a.kill()
        if moshPid > 0: discard posix.kill(Pid(moshPid), SIGTERM)

  test "test_real_tmux_self_nested_mosh":
    if not haveMosh():
      echo "  SKIPPED: mosh-server / mosh-client not installed"
      skip()
    else:
      let root = newRoot("selfnest")
      let state = root / "state"
      writeQuestion(state)
      let a = tmuxAt(root, "a")
      let m = tmuxAt(root, "m")
      var moshPid = 0
      try:
        discard a.run("new-session", "-d", "-s", "q", "-x", $Cols, "-y", $Rows,
                      askCommand(state, "auto") & "; sleep 600")
        let raw = root / "pane.raw"
        discard a.run("pipe-pane", "-O", "-t", "q", "cat >> " & quoteShell(raw))
        # The app's window linked into a second session, q2, …
        discard a.run("new-session", "-d", "-s", "q2", "-x", $Cols, "-y", $Rows, "sleep 600")
        discard a.run("link-window", "-s", "q:0", "-t", "q2:5")
        discard a.run("select-window", "-t", "q2:5")
        # … whose only client is a tmux client in a pane of this same server
        # (it claims Sixel: `tmux*:sixel`), …
        discard a.run("new-session", "-d", "-s", "viewer", "-x", $Cols, "-y", $(Rows + 2),
                      "env -u TMUX TERM=tmux-256color tmux -S " & quoteShell(a.sock) & " -f " &
                        quoteShell(a.conf) & " attach -t q2")
        # … and that pane's session is watched over mosh.
        moshPid = startMosh(root, "mv", "tmux -S " & quoteShell(a.sock) & " -f " &
                            quoteShell(a.conf) & " attach -t viewer", m, Rows + 4)
        check waitUntil(proc (): bool = "Pick how the build rolls out." in m.run("capture-pane", "-p", "-t", "mv"), 25)
        let clients = a.run("list-clients", "-F", "#{session_name} #{client_termname} #{client_termfeatures}")
        check "q2 tmux-256color" in clients and "sixel" in clients     # the trap is set
        sleep(6000)                    # past two probes
        check not hasGraphicsEscape(readFile(raw))
        check "▀" in a.run("capture-pane", "-p", "-t", "q")
      finally:
        m.kill()
        a.kill()
        if moshPid > 0: discard posix.kill(Pid(moshPid), SIGTERM)

  test "test_real_tmux_wedged_server_http_prompt":
    let root = newRoot("wedged")
    let state = root / "state"
    writeQuestion(state)
    let w = tmuxAt(root, "w")
    discard w.run("new-session", "-d", "-s", "x", "-x", $Cols, "-y", $Rows, "sleep 600")
    let serverPid = parseInt(w.run("display-message", "-p", "-t", "x", "#{pid}").strip)
    let paneId = w.run("display-message", "-p", "-t", "x", "#{pane_id}").strip
    check serverPid > 1 and paneId.startsWith("%")
    var app: PtySession
    var appUp = false
    discard posix.kill(Pid(serverPid), SIGSTOP)        # our own private server: wedged
    try:
      var env: seq[(string, string)] = @[]
      for k, v in envPairs():
        if k notin ["TMUX", "TMUX_PANE", "TERM", "TERM_PROGRAM", "LC_TERMINAL", "FASTHTML_ASK_GRAPHICS"]:
          env.add (k, v)
      env.add ("TMUX", w.sock & "," & $serverPid & ",0")
      env.add ("TMUX_PANE", paneId)
      env.add ("TERM", "xterm-256color")
      app = spawnPty(askBin, ["--dir", state, "--host", "127.0.0.1", "--no-token", "--graphics=auto"],
                     env, SpawnOptions(cols: Cols, rows: Rows))
      appUp = true
      var buf0 = newSeq[byte](65536)
      check waitUntil(proc (): bool =
                        while app.read(buf0, initDuration(milliseconds = 5)) > 0: discard
                        fileExists(state / "url"), 15)
      let url = readFile(state / "url").strip
      var slowest = 0.0
      var answered = 0
      let stop = getMonoTime() + initDuration(seconds = 9)
      var buf = newSeq[byte](65536)
      proc drain() =
        ## Keep the app's terminal output flowing (a full pty would block it).
        while app.read(buf, initDuration(milliseconds = 5)) > 0: discard
      while getMonoTime() < stop:
        drain()
        let t0 = getMonoTime()
        let (body, code) = execCmdEx("curl -s -m 5 " & quoteShell(url & "api/state"))
        let took = float((getMonoTime() - t0).inMilliseconds) / 1000.0
        slowest = max(slowest, took)
        if code == 0 and "questions" in body: inc answered
        sleep(150)
      echo "  wedged tmux: ", answered, " requests answered, the slowest in ", slowest, " s"
      check answered >= 20
      check slowest < 1.0
    finally:
      discard posix.kill(Pid(serverPid), SIGCONT)
      if appUp:
        app.terminate()
        app.close()
      w.kill()
