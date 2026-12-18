## fasthtml/ask/notify.nim — runs the `--on-answer-cmd` and
## `--on-comment-cmd` hooks in the background.
##
## For each committed answer the app runs `/bin/sh -c '<cmd> <id>'` (the id
## shell-quoted) with the answer's paths in the environment; for each
## operator message, `/bin/sh -c '<cmd> <id> <comment-id>'`; for each
## session priority the operator sets, `/bin/sh -c '<cmd> <priority>'`. The command
## is started and then polled from the app's loop, never waited on, so a
## slow or hung hook cannot freeze either surface. Its outcome becomes a
## `notify.delivered` or `notify.failed` event. At most `maxConcurrent`
## hooks run at once; the rest queue in order.
##
## The hook's stdout and stderr go to temporary files, not pipes, read once
## it has exited. With pipes, a hook that leaves a background child holding
## them open would make the read wait for that child (blocking the app's
## only thread), and one that writes more than a pipe buffer would block.

import std/[os, osproc, strtabs, strutils, times, deques]

type
  NotifyJob* = object
    id*: string
    args*: seq[string]    ## further arguments after the id (shell-quoted)
    env*: seq[(string, string)]
    omitId*: bool         ## run `<cmd> <args…>` without the id (`--on-priority-cmd`)

  NotifyOutcome* = object
    id*: string
    args*: seq[string]    ## the job's `args`
    delivered*: bool
    detail*: string

  RunningJob = object
    job: NotifyJob
    process: Process
    started: float
    outPath, errPath: string

  NotifyRunner* = ref object
    command*: string
    timeoutSecs*: float
    maxConcurrent*: int
    waiting: Deque[NotifyJob]
    running: seq[RunningJob]
    reaping: seq[Process]   ## killed hooks not yet reaped (`poll` reaps them, never waiting)

proc newNotifyRunner*(command: string; timeoutSecs = 60.0;
                      maxConcurrent = 4): NotifyRunner =
  NotifyRunner(command: command, timeoutSecs: timeoutSecs,
               maxConcurrent: max(1, maxConcurrent),
               waiting: initDeque[NotifyJob]())

proc enabled*(r: NotifyRunner): bool = r != nil and r.command.strip.len > 0
proc busy*(r: NotifyRunner): bool = r != nil and (r.running.len > 0 or r.waiting.len > 0)

proc enqueue*(r: NotifyRunner; job: NotifyJob) =
  if r.enabled: r.waiting.addLast job

proc tail(s: string; n: int): string =
  if s.len <= n: s else: s[s.len - n .. ^1]

var outputCounter = 0

proc outputPaths(): (string, string) =
  inc outputCounter
  let base = getTempDir() / ("fasthtml-ask-hook-" & $getCurrentProcessId() & "-" & $outputCounter)
  (base & ".out", base & ".err")

proc readAndRemove(path: string): string =
  try:
    result = readFile(path)
  except IOError, OSError:
    result = ""
  try: removeFile(path)
  except OSError: discard

proc startNext(r: NotifyRunner; now: float): seq[NotifyOutcome] =
  while r.running.len < r.maxConcurrent and r.waiting.len > 0:
    let job = r.waiting.popFirst()
    let env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    for (k, v) in job.env: env[k] = v
    let (outPath, errPath) = outputPaths()
    try:
      # The hook's output goes to files (see the module documentation);
      # its stdin is /dev/null.
      var argv = if job.omitId: "" else: " " & quoteShell(job.id)
      for a in job.args: argv.add " " & quoteShell(a)
      let script = "( " & r.command & argv & " ) </dev/null >" &
                   quoteShell(outPath) & " 2>" & quoteShell(errPath)
      let p = startProcess("/bin/sh", args = ["-c", script], env = env,
                           options = {poParentStreams})
      r.running.add RunningJob(job: job, process: p, started: now,
                               outPath: outPath, errPath: errPath)
    except OSError as e:
      result.add NotifyOutcome(id: job.id, args: job.args, delivered: false,
                               detail: "could not start: " & e.msg)

proc finish(rj: RunningJob; code: int): NotifyOutcome =
  let output = readAndRemove(rj.outPath)
  let errors = readAndRemove(rj.errPath)
  if code == 0:
    let lines = output.strip.splitLines()
    let line = if lines.len > 0: lines[0] else: ""
    NotifyOutcome(id: rj.job.id, args: rj.job.args, delivered: true, detail: line[0 ..< min(200, line.len)])
  else:
    NotifyOutcome(id: rj.job.id, args: rj.job.args, delivered: false,
      detail: "exit " & $code & (if errors.strip.len > 0: ": " & tail(errors.strip, 500) else: ""))

proc kill(r: NotifyRunner; rj: RunningJob; why: string): NotifyOutcome =
  ## SIGKILL the hook and hand it to `reaping`: the app's loop (the HTTP
  ## server's thread) never waits for a process to go away. A later `poll`
  ## reaps it.
  try: rj.process.kill()
  except OSError: discard
  r.reaping.add rj.process
  discard readAndRemove(rj.outPath)
  discard readAndRemove(rj.errPath)
  NotifyOutcome(id: rj.job.id, args: rj.job.args, delivered: false, detail: why)

proc reap(r: NotifyRunner) =
  ## Collect the killed hooks that have exited (`waitpid` with `WNOHANG`).
  var still: seq[Process] = @[]
  for p in r.reaping:
    if p.peekExitCode() == -1: still.add p
    else: p.close()
  r.reaping = still

proc reapingPids*(r: NotifyRunner): seq[int] =
  ## The killed hooks not reaped yet (tests).
  if r != nil:
    for p in r.reaping: result.add p.processID

proc poll*(r: NotifyRunner; now = epochTime()): seq[NotifyOutcome] =
  ## Start queued hooks while there is room, and collect the outcomes of
  ## those that finished or timed out. Call from the app's loop. Never
  ## waits for a process.
  if not r.enabled: return
  r.reap()
  result.add r.startNext(now)
  var still: seq[RunningJob] = @[]
  for rj in r.running:
    let code = rj.process.peekExitCode()
    if code == -1:
      if now - rj.started > r.timeoutSecs:
        result.add r.kill(rj, "timed out after " & $int(r.timeoutSecs) & " s; killed")
      else:
        still.add rj
      continue
    rj.process.close()
    result.add rj.finish(code)
  r.running = still
  result.add r.startNext(now)

proc drain*(r: NotifyRunner; deadlineSecs: float): seq[NotifyOutcome] =
  ## Run the queue to completion or until `deadlineSecs` pass (used when
  ## the app quits). Hooks still running then are killed and hooks never
  ## started are reported as not run, so every job has an outcome.
  if not r.enabled: return
  let stop = epochTime() + deadlineSecs
  while r.busy and epochTime() < stop:
    result.add r.poll()
    if r.busy: sleep(20)
  result.add r.poll()
  for rj in r.running:
    result.add r.kill(rj, "still running when the app quit; killed")
  r.running = @[]
  # Quitting: give the killed hooks a moment to be reaped, never more.
  let reapBy = epochTime() + 1.0
  while r.reaping.len > 0 and epochTime() < reapBy:
    r.reap()
    if r.reaping.len > 0: sleep(5)
  while r.waiting.len > 0:
    let job = r.waiting.popFirst()
    result.add NotifyOutcome(id: job.id, args: job.args, delivered: false,
                             detail: "not run: the app quit first")
