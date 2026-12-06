## test_real_cross_emulator — M29 cross-terminal-emulator suite.
##
## *Status: complete (all three emulators).* The previous draft of
## this file shipped three `skip()` placeholders because headless CI
## had no X11 / Wayland display. The follow-up plan called for an
## Xvfb-based lane; this module is that lane.
##
## ## Architecture
##
## For each emulator (xterm, kitty, alacritty):
##
##   1. Compile a small isonim-tui app (`apps/cross_emulator_app`)
##      that mounts a bordered Static widget with a known marker
##      string (`ISONIM-TUI-M29-CROSS-EMU-OK`) and paints it to
##      stdout via the production `encodeAnsi` byte path.
##   2. Spawn `xvfb-run -a --server-args="-screen 0 1024x768x24"`
##      hosting the emulator.
##   3. Inside the emulator, run `tmux -L <sock> new-session -s app
##      "<app>; sleep 5"`. tmux is the in-emulator capture surface —
##      the test process reads back the cell grid via
##      `tmux -L <sock> capture-pane -t app -p`, which produces the
##      exact characters the emulator put on screen (after consuming
##      the app's ANSI byte stream as a real terminal emulator
##      would).
##   4. Assert the marker text appears in the captured pane.
##   5. Send `q` to quit the app, then kill the tmux server and the
##      emulator process.
##
## ## Why this exercises real cross-emulator behaviour
##
## The libvterm parser TermAssert uses is *one* terminal emulator
## implementation. xterm, kitty, and alacritty each have their own
## independent VT parser (xterm's hand-written state machine, kitty's
## Rust-based parser, alacritty's vte crate). Running the same byte
## stream through all three exercises the SGR + cursor-positioning +
## border-glyph code paths against three independent implementations
## — exactly the bug class the M29 spec calls out.
##
## ## Skip semantics
##
## If any of `xvfb-run`, `xterm`, `kitty`, `alacritty`, or `tmux` is
## not on PATH (e.g. the test is run outside the dev shell), the
## corresponding sub-test calls `skip()` with an explicit message.
## When run via `nix develop --command just test-cross-emulator` all
## five binaries are present and the tests execute for real.

import std/[unittest, os, osproc, strutils, times, monotimes]

import ./test_helpers

const
  Marker = "ISONIM-TUI-M29-CROSS-EMU-OK"
  # How long to wait for the emulator to bring up its tmux session. The
  # wait polls every 100 ms and returns as soon as the session exists, so
  # the budget costs nothing when the emulator is healthy; it only bounds a
  # failure, which is then explained by emulator_output.txt. It has two
  # parts:
  #   * xvfb-run sleeps a fixed 3 s (its STARTWAIT default) before it starts
  #     the emulator at all, so that time can never count as the emulator's;
  #   * the emulator's own cold start plus tmux. kitty, a Python
  #     application, took 4.4 s from its own start to its first line of
  #     output on a fresh CI runner (cold page cache, software GL); locally
  #     it takes about 0.6 s, of which building an empty fontconfig cache is
  #     about 0.3 s. 20 s is several times the slowest start observed.
  # The previous flat 8 s left kitty about 0.6 s on CI once xvfb-run's 3 s
  # and kitty's 4.4 s were spent, and it failed there.
  XvfbRunStartDelay = initDuration(seconds = 3)
  EmulatorReadyBudget = initDuration(seconds = 20)
  AppStem = "cross_emulator_app"
  TmuxTmpDir = "/tmp/isonim-tui-m29-cross-emu"

proc which(bin: string): string =
  ## Best-effort PATH lookup. Returns the absolute path or "" if not
  ## found. Avoids osproc.execProcess so the lookup itself can't hang.
  let pathEnv = getEnv("PATH")
  for dir in pathEnv.split(':'):
    if dir.len == 0: continue
    let candidate = dir / bin
    if fileExists(candidate): return candidate
  ""

proc waitForTmuxSession(sock, name: string;
                       timeout: Duration): bool =
  ## Poll `tmux -L <sock> has-session -t <name>` until it succeeds or
  ## the timeout expires.
  let deadline = getTime() + timeout
  while getTime() < deadline:
    let (_, ec) = execCmdEx("tmux -L " & sock & " has-session -t " &
                            name & " 2>/dev/null")
    if ec == 0: return true
    sleep(100)
  false

proc capturePane(sock, name: string): string =
  let (output, _) = execCmdEx("tmux -L " & sock & " capture-pane -t " &
                              name & " -p")
  output

proc killTmux(sock: string) =
  discard execCmdEx("tmux -L " & sock & " kill-server 2>/dev/null")

proc descendants(pid: int): seq[int] =
  ## Every live descendant of `pid`, children before grandchildren, read
  ## with `pgrep -P` one generation at a time.
  var frontier = @[pid]
  while frontier.len > 0:
    var next: seq[int] = @[]
    for parent in frontier:
      let (output, code) = execCmdEx("pgrep -P " & $parent)
      if code != 0: continue
      for line in output.splitLines:
        let s = line.strip
        if s.len == 0: continue
        try:
          let child = parseInt(s)
          result.add child
          next.add child
        except ValueError:
          discard
    frontier = next

proc killProcess(pid: int) =
  ## Stop the spawned `xvfb-run` and everything under it: Xvfb, the
  ## emulator, and whatever the emulator started.
  ##
  ## The tree is collected BEFORE anything is signalled. Killing `xvfb-run`
  ## first (as this used to) reparents its Xvfb child at once, so a
  ## `pkill -P <pid>` afterwards matched nothing and one Xvfb per emulator
  ## outlived the test. Descendants are signalled before the wrapper, then
  ## anything that ignored SIGTERM gets SIGKILL after a short grace.
  if pid <= 0: return
  let tree = descendants(pid)
  for child in tree:
    discard execCmdEx("kill " & $child & " 2>/dev/null")
  discard execCmdEx("kill " & $pid & " 2>/dev/null")
  let deadline = getMonoTime() + initDuration(seconds = 3)
  # The wrapper itself is this process's child: the caller reaps it with
  # `waitForExit`, so only its descendants are waited for here.
  var alive = tree
  while alive.len > 0 and getMonoTime() < deadline:
    var still: seq[int] = @[]
    for p in alive:
      # `kill -0` succeeds while the process exists.
      if execCmdEx("kill -0 " & $p & " 2>/dev/null").exitCode == 0:
        still.add p
    alive = still
    if alive.len > 0: sleep(100)
  for p in alive:
    discard execCmdEx("kill -9 " & $p & " 2>/dev/null")

proc spawnEmulator(emu, app, sock, logPath: string): Process =
  ## Spawn the emulator under xvfb-run, instructed to run tmux which
  ## hosts the test app. Each emulator's invocation is slightly
  ## different (xterm uses `-e`; kitty / alacritty take a command tail
  ## via different conventions), so we shell out to bash for kitty and
  ## alacritty so they uniformly see a single shell-quoted command.
  let cmd =
    case emu
    of "xterm":
      # xterm's `-e` interprets the remaining args as the child command
      # directly — no shell needed.
      "xvfb-run -a --server-args='-screen 0 1024x768x24' " &
        "xterm -geometry 80x24 -e tmux -L " & sock &
        " new-session -s app \"" & app & "; sleep 5\""
    of "kitty":
      # kitty under -o allow_remote_control=no avoids needing a kitten
      # control socket. The tail is a bash invocation that hosts tmux.
      "xvfb-run -a --server-args='-screen 0 1024x768x24' " &
        # `--config NONE`: no kitty.conf from the host or the user's home,
        # so the run does not depend on the machine it runs on.
        "kitty --config NONE -o allow_remote_control=no bash -c " &
        "'tmux -L " & sock & " new-session -s app \"" & app &
        "; sleep 5\"'"
    of "alacritty":
      "xvfb-run -a --server-args='-screen 0 1024x768x24' " &
        "alacritty -e bash -c " &
        "'tmux -L " & sock & " new-session -s app \"" & app &
        "; sleep 5\"'"
    else:
      raise newException(ValueError, "unknown emulator: " & emu)
  # The emulator's stdout and stderr go to `logPath` -- a file rather than
  # a pipe, because a pipe nobody reads can fill and stall the emulator, and
  # reading one to EOF would block on any descendant (Xvfb, the tmux
  # server) still holding it open. `exec` keeps xvfb-run as the spawned
  # process, so `killProcess` still reaches Xvfb and the emulator as its
  # children.
  startProcess("/bin/sh", args = ["-c",
    "exec " & cmd & " > '" & logPath & "' 2>&1"], options = {})

type
  EmulatorOutcome = enum
    eoOk, eoMissingTool, eoNoSession, eoNoMarker

proc runEmulatorOnce(emu: string;
                    paneOut: var string;
                    missingTool: var string;
                    logPath: string): EmulatorOutcome =
  ## Run the emulator end-to-end once. The test bodies call this and
  ## then translate the outcome into a `skip()` or a `check` — `skip()`
  ## must run inside the `test` block, not from a helper.
  ##
  ## Everything the emulator (and the xvfb-run wrapper around it) writes,
  ## followed by its exit status, lands in `logPath`, so a failure bundle
  ## says WHY an emulator produced no session -- for example a GL terminal
  ## that could not create its window.
  let needed = ["xvfb-run", emu, "tmux"]
  for n in needed:
    if which(n) == "":
      missingTool = n
      return eoMissingTool
  compileApp(AppStem)
  let app = childAppPath(AppStem)
  createDir(TmuxTmpDir)
  putEnv("TMUX_TMPDIR", TmuxTmpDir)
  let sock = "isonim-m29-" & emu
  killTmux(sock)
  let p = spawnEmulator(emu, app, sock, logPath)
  let pid = processID(p)
  defer:
    # An emulator that never brought up its session has usually exited on
    # its own by now; record how, before the teardown below kills anything.
    let exitNote =
      if running(p): "[still running at teardown; killed]"
      else: "[exit status: " & $peekExitCode(p) & "]"
    killTmux(sock)
    killProcess(pid)
    if running(p): discard p.waitForExit(timeout = 2000)
    p.close()
    let f = open(logPath, fmAppend)
    f.writeLine(exitNote)
    f.close()
  let ready = waitForTmuxSession(sock, "app",
                                 XvfbRunStartDelay + EmulatorReadyBudget)
  if not ready:
    return eoNoSession
  sleep(800) # give the app a beat to paint after tmux comes up
  paneOut = capturePane(sock, "app")
  # Tell the app to quit cleanly so the emulator process winds down.
  discard execCmdEx("tmux -L " & sock & " send-keys -t app q 2>/dev/null")
  if paneOut.contains(Marker):
    eoOk
  else:
    eoNoMarker

template runEmulatorTest(emu, testName: string) =
  var pane = ""
  var missing = ""
  let emuLog = bundleDir(testName) / "emulator_output.txt"
  let outcome = runEmulatorOnce(emu, pane, missing, emuLog)
  case outcome
  of eoMissingTool:
    skip()
  of eoNoSession:
    let dir = bundleDir(testName)
    writeFile(dir / "result.txt",
      "Emulator " & emu & " did not produce a tmux session.\n")
    check outcome == eoOk
  of eoNoMarker:
    let dir = bundleDir(testName)
    writeFile(dir / "captured_pane.txt", pane)
    check outcome == eoOk
  of eoOk:
    check outcome == eoOk

suite "M29 cross-emulator (xvfb + tmux)":

  test "test_real_xterm_compat":
    runEmulatorTest("xterm", "test_real_xterm_compat")

  test "test_real_kitty_compat":
    runEmulatorTest("kitty", "test_real_kitty_compat")

  test "test_real_alacritty_compat":
    runEmulatorTest("alacritty", "test_real_alacritty_compat")
