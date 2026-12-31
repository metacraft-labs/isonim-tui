## fasthtml/addons/players.nim — external players started as exact child
## processes (shared by the audio and video add-ons).
##
## A player is started with `posix_spawnp`, its standard streams on
## `/dev/null` (a player's own output must never reach the terminal the
## app draws on), its signal mask cleared and SIGTERM / SIGINT / SIGHUP at
## their defaults, and remembered by the pid it was given. Stopping signals
## that pid only — SIGTERM, then SIGKILL after a grace period — and reaps
## it; a pid this set did not start is never signalled. Nothing here looks
## processes up by name.

import std/[posix, os, strutils, tables, monotimes, times]
import ../capabilities

type
  PlayerSet* = ref object
    live: Table[int, string]   ## pid → the file it plays

when defined(macosx):
  # macOS's <unistd.h> does not declare `environ`; <crt_externs.h> gives it.
  proc nsGetEnviron(): ptr cstringArray {.importc: "_NSGetEnviron", header: "<crt_externs.h>".}
  proc currentEnviron(): cstringArray = nsGetEnviron()[]
else:
  var environ {.importc, header: "<unistd.h>".}: cstringArray
  proc currentEnviron(): cstringArray = environ

proc newPlayerSet*(): PlayerSet = PlayerSet(live: initTable[int, string]())

proc spawnArgv*(argv: seq[string]): (int, string) =
  ## Start `argv` (looked up on PATH); (pid, "") or (0, the reason).
  if argv.len == 0: return (0, "no command")
  var fa: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(fa)
  discard posix_spawnattr_init(attr)
  defer:
    discard posix_spawn_file_actions_destroy(fa)
    discard posix_spawnattr_destroy(attr)
  for fd in 0.cint .. 2.cint:
    discard posix_spawn_file_actions_addopen(fa, fd, "/dev/null",
                                             (if fd == 0: O_RDONLY else: O_WRONLY), 0.Mode)
  var empty: Sigset
  discard sigemptyset(empty)
  var defaults: Sigset
  discard sigemptyset(defaults)
  for sig in [SIGTERM, SIGINT, SIGHUP, SIGPIPE]: discard sigaddset(defaults, sig)
  discard posix_spawnattr_setsigmask(attr, empty)
  discard posix_spawnattr_setsigdefault(attr, defaults)
  discard posix_spawnattr_setflags(attr, cint(POSIX_SPAWN_SETSIGMASK or POSIX_SPAWN_SETSIGDEF))
  let args = allocCStringArray(argv)
  defer: deallocCStringArray(args)
  var pid: Pid
  let rc = posix_spawnp(pid, argv[0].cstring, fa, attr, args, currentEnviron())
  if rc != 0: return (0, argv[0] & ": " & $strerror(rc))
  (int(pid), "")

proc start*(ps: PlayerSet; argv: seq[string]; path: string): Playback =
  let (pid, err) = spawnArgv(argv)
  result = Playback(pid: pid, path: path, command: argv.join(" "), error: err)
  if pid > 0: ps.live[pid] = path

proc owns*(ps: PlayerSet; pid: int): bool = pid > 0 and ps.live.hasKey(pid)

proc running*(ps: PlayerSet; pid: int): bool =
  ## `pid` is one of this set's players and has not ended (an ended one is
  ## reaped and forgotten).
  if not ps.owns(pid): return false
  var status: cint
  let r = waitpid(Pid(pid), status, WNOHANG)
  if r == 0: return true
  ps.live.del pid
  false

proc stop*(ps: PlayerSet; pid: int; graceMs = 1000): bool =
  ## Stop the player `pid` — that process only — and reap it. False when
  ## `pid` is not this set's or had already ended.
  if not ps.owns(pid): return false
  if not ps.running(pid): return false
  discard kill(Pid(pid), SIGTERM)
  let deadline = getMonoTime() + initDuration(milliseconds = graceMs)
  var status: cint
  while getMonoTime() < deadline:
    if waitpid(Pid(pid), status, WNOHANG) != 0:
      ps.live.del pid
      return true
    sleep(10)
  discard kill(Pid(pid), SIGKILL)
  discard waitpid(Pid(pid), status, 0)
  ps.live.del pid
  true

proc stopAll*(ps: PlayerSet) =
  var pids: seq[int] = @[]
  for pid in ps.live.keys: pids.add pid
  for pid in pids: discard ps.stop(pid)

proc livePids*(ps: PlayerSet): seq[int] =
  for pid in ps.live.keys: result.add pid

proc commandFromEnv*(name: string): seq[string] =
  ## `$name` split like a shell command line ("" → none).
  let v = getEnv(name).strip
  if v.len > 0: result = parseCmdLine(v)

proc commandFromEnv*(name, oldName: string): seq[string] =
  ## `$name`, else `$oldName`, the name it had before.
  result = commandFromEnv(name)
  if result.len == 0: result = commandFromEnv(oldName)

proc firstOnPath*(cands: openArray[seq[string]]): seq[string] =
  ## The first candidate whose program is on PATH (or an absolute path that exists).
  for c in cands:
    if c.len == 0: continue
    if (c[0].isAbsolute and fileExists(c[0])) or findExe(c[0]).len > 0: return c
  @[]

proc hostOpener*(): seq[string] =
  ## The host's "open this file" command.
  when defined(macosx): @["open"]
  else: firstOnPath([@["xdg-open"], @["gio", "open"]])
