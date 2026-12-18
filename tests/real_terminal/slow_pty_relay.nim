## slow_pty_relay — `slow_pty_relay RATE CMD [ARGS…]`: runs CMD on a pty of
## its own and copies what it writes to stdout at no more than RATE bytes a
## second; stdin goes to CMD unchanged and the window size follows stdout's.
##
## It stands for a terminal multiplexer that takes a program's output slowly
## (a tmux server busy with other panes and clients, on a platform whose ptys
## hand over little at a time): run inside a tmux pane, the pane's parser sees
## each escape sequence arrive over as many seconds as its size takes at RATE.
## tmux gives a DCS / OSC / APC five seconds from its start before it resets
## to the ground state and prints the rest as text (`input.c`,
## `input_start_ground_timer`), so this is what turns an over-long escape
## into a wall of base64 on screen, deterministically.

import std/[monotimes, os, posix, strutils, termios, times]
import nim_pty

proc cfMakeRaw(t: ptr Termios) {.importc: "cfmakeraw", header: "<termios.h>".}

proc winsize(): (int, int) =
  var ws: IOctl_WinSize
  if ioctl(STDOUT_FILENO, TIOCGWINSZ, addr ws) == 0 and ws.ws_col > 0 and ws.ws_row > 0:
    (int(ws.ws_col), int(ws.ws_row))
  else:
    (80, 24)

proc writeAll(fd: cint; data: openArray[byte]) =
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n < 0:
      if errno == EINTR or errno == EAGAIN:
        sleep(1)
        continue
      quit(1)
    off += n

proc main() =
  if paramCount() < 2:
    stderr.writeLine "usage: slow_pty_relay RATE CMD [ARGS...]"
    quit(2)
  let rate = max(1, parseInt(paramStr(1)))
  var args: seq[string] = @[]
  for i in 3 .. paramCount(): args.add paramStr(i)
  var env: seq[(string, string)] = @[]
  for k, v in envPairs(): env.add (k, v)
  var (cols, rows) = winsize()
  let exe = if '/' in paramStr(2): paramStr(2) else: findExe(paramStr(2), followSymlinks = false)
  if exe.len == 0:
    stderr.writeLine "slow_pty_relay: not found: " & paramStr(2)
    quit(127)
  var s = spawnPty(exe, args, env, SpawnOptions(cols: cols, rows: rows))
  # The relay's own tty passes keys through untouched.
  var saved: Termios
  let isTty = isatty(STDIN_FILENO) == 1
  if isTty:
    discard tcGetAttr(STDIN_FILENO, addr saved)
    var raw = saved
    cfMakeRaw(addr raw)
    discard tcSetAttr(STDIN_FILENO, TCSANOW, addr raw)
  let fl = fcntl(STDIN_FILENO, F_GETFL)
  discard fcntl(STDIN_FILENO, F_SETFL, fl or O_NONBLOCK)
  let start = getMonoTime()
  var sent = 0
  let chunk = max(1, min(4096, rate div 50))
  var buf = newSeq[byte](chunk)
  var inBuf = newSeq[byte](4096)
  var lastSize = getMonoTime()
  try:
    while true:
      let n = s.read(buf, initDuration(milliseconds = 20))
      if n == 0: break
      if n > 0:
        writeAll(STDOUT_FILENO, buf.toOpenArray(0, n - 1))
        sent += n
        # Hold the average at RATE.
        let due = int64(sent) * 1_000_000 div int64(rate)
        let spent = inMicroseconds(getMonoTime() - start)
        if due > spent: sleep(int((due - spent) div 1000))
      let k = posix.read(STDIN_FILENO, addr inBuf[0], inBuf.len)
      if k > 0: s.write(inBuf.toOpenArray(0, k - 1))
      if getMonoTime() - lastSize > initDuration(milliseconds = 200):
        lastSize = getMonoTime()
        let (c, r) = winsize()
        if c != cols or r != rows:
          (cols, rows) = (c, r)
          s.setWindowSize(cols, rows)
  finally:
    if isTty: discard tcSetAttr(STDIN_FILENO, TCSANOW, addr saved)
  quit(s.waitExitCode())

main()
