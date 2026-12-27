## fasthtml/ask/app.nim — the FastHTML Ask process: one thread running
## the web server, the send queue, the queue scan, the notify hooks and the
## terminal surface.
##
## Each loop turn polls the asyncdispatch dispatcher (the HTTP server and
## its SSE streams) for at most 50 ms, drains the PosixDriver's input
## events, ticks the send queue, rescans the queue directory every 500 ms
## and repaints when the state changed. The PosixDriver reads stdin on its
## own reader thread and hands events over a channel. Under tmux with
## `--graphics=auto`, a probe thread (`probeLoop`) reads the attached
## clients — `tmux` and `ps` commands, each killed after
## `ProbeTimeoutMs` — and hands each new `GraphicsEnv` over a channel the
## loop only `tryRecv`s: a slow or wedged tmux server never stalls the
## HTTP server or the terminal. Nothing else crosses a thread, so the
## state needs no lock.
##
## SIGINT, SIGTERM and SIGHUP end the loop instead of the process. The
## listening socket is closed first, so a successor started on the same
## `--port` can take the port over (its bind is retried for 3 s, and the
## URL token is kept in `<dir>/.web-token`: the URL stays the same); then
## held answers are committed (as a mail client sends a held message when
## it closes), the running notify hooks are given their timeout, the
## terminal is restored and `<dir>/url` is removed.

import std/[asyncdispatch, os, posix, strutils, atomics]
from std/termios import IOctl_WinSize, TIOCGWINSZ, ioctl
import ../../drivers/posix_driver
import ../../events
import ../../testing/harness
from nim_termctl/posix_backend import terminalSize
import ./store, ./core, ./notify, ./server, ./tui, ./handoff, ./client
import ../graphics, ../capabilities

export client.ClientOptions, capabilities.FastHtmlCapabilities

type
  AppOptions* = object
    dir*: string
    host*: string
    port*: int
    publicHost*: string
    noToken*: bool
    ephemeralToken*: bool        ## a fresh token for this launch (not kept)
    reconnectHint*: string       ## the shell's disconnect banner hint ("" = the default)
    undoWindowSecs*: float
    onAnswerCmd*: string
    onAnswerTimeoutSecs*: float
    onCommentCmd*: string
    onPriorityCmd*: string       ## `<cmd> <priority>` after the operator sets a session's priority
    noTui*: bool
    graphics*: GraphicsMode      ## `--graphics`, default `$FASTHTML_ASK_GRAPHICS`, else auto
    caps*: FastHtmlCapabilities  ## the add-ons the client registered (FHA-AREQ24); none by default

  AppError* = object of CatchableError

var gQuitSignal {.volatile.}: cint = 0

proc onQuitSignal(sig: cint) {.noconv.} =
  ## Async-signal-safe: only records the signal; the loop notices it.
  gQuitSignal = sig

proc installQuitHandlers() =
  var sa = Sigaction()
  sa.sa_handler = onQuitSignal
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  for s in [SIGINT, SIGTERM, SIGHUP]:
    discard sigaction(s, sa, nil)

proc defaultOptions*(): AppOptions =
  let stateHome = getEnv("XDG_STATE_HOME", getHomeDir() / ".local" / "state")
  let (_, gmode) = parseGraphicsMode(getEnv("FASTHTML_ASK_GRAPHICS", "auto"))
  AppOptions(dir: getEnv("FASTHTML_ASK_DIR", stateHome / "fasthtml-ask"),
             host: "127.0.0.1", port: 0, undoWindowSecs: 15,
             onAnswerTimeoutSecs: 60, graphics: gmode)

proc cellPixels(): (int, int) =
  ## The terminal's cell size in pixels: `$FASTHTML_ASK_CELL_PX` (`WxH`),
  ## else the window size the tty reports, else 10x20.
  let env = getEnv("FASTHTML_ASK_CELL_PX")
  if 'x' in env:
    try:
      let parts = env.split('x')
      return (parseInt(parts[0]), parseInt(parts[1]))
    except ValueError: discard
  var ws: IOctl_WinSize
  if ioctl(1, TIOCGWINSZ, addr ws) == 0 and ws.ws_col > 0 and ws.ws_row > 0 and
     ws.ws_xpixel > 0 and ws.ws_ypixel > 0:
    let w = int(ws.ws_xpixel) div int(ws.ws_col)
    let h = int(ws.ws_ypixel) div int(ws.ws_row)
    if w >= 4 and h >= 8: return (w, h)
  (DefaultCellW, DefaultCellH)

proc graphicsFrom*(mode: GraphicsMode; env: GraphicsEnv): GraphicsConfig =
  ## The graphics configuration for `--graphics mode` in `env`: fonts loaded
  ## only when a picture tier is wanted (no font: text). Runs no command.
  let (tier, _) = chooseTier(mode, env)
  let fonts = if tier != gtAsciiFallback: loadDefaultFontPack() else: nil
  let (cw, ch) = cellPixels()
  resolveGraphics(mode, env, fonts, cw, ch)

proc graphicsFor*(mode: GraphicsMode): GraphicsConfig =
  ## `graphicsFrom` with the environment probed now (on the calling thread).
  let env = graphicsEnvFromProcess()
  result = graphicsFrom(mode, env)
  if result.tmux and result.tier in {gtKittyPlaceholder, gtKittyDirect, gtITerm2Direct}:
    enableTmuxPassthrough()

const
  ClientsCheckSecs = 2.0
    ## How often `auto` under tmux looks at the attached clients again.
  FirstProbeWaitSecs = 2.0
    ## How long the start waits (serving HTTP meanwhile) for the first probe.

var
  probeChan: Channel[GraphicsEnv]   ## probe thread → loop: each new client set's environment
  probeStop: Atomic[bool]
  probeNow: Atomic[bool]            ## the loop asks for a check now (after a resize)
  prober: Thread[GraphicsMode]      ## global: it may outlive `runApp` (never joined)

proc probeLoop(mode: GraphicsMode) {.thread.} =
  ## Off the loop's thread: fingerprint the attached clients every
  ## `ClientsCheckSecs` (or when asked), and on a change read them whole
  ## and send the environment. Every command has a hard timeout.
  var sig = "\0never"
  var sockets: seq[string] = @[]
  while not probeStop.load:
    let now = tmuxClientsSignature(sockets)
    if now != sig:
      let env = graphicsEnvFromProcess()
      sockets = env.tmuxSockets
      sig = tmuxClientsSignature(sockets)
      let (tier, _) = chooseTier(mode, env)
      if tier in {gtKittyPlaceholder, gtKittyDirect, gtITerm2Direct}: enableTmuxPassthrough()
      probeChan.send(env)
    var waited = 0
    while waited < int(ClientsCheckSecs * 1000) and not probeStop.load and not probeNow.load:
      sleep(50)
      waited += 50
    probeNow.store(false)

proc pollOnce(ms: int) =
  try:
    poll(ms)
  except ValueError:
    # No handle is registered (cannot happen while the server listens).
    sleep(ms)

proc plainHttpWarning*(host: string): string =
  ## What a start on `--host host` warns of; "" for a loopback address.
  if isLoopback(host): return ""
  "warning: listening on " & (if host.len > 0: host else: "every address") &
    " over plain HTTP: whoever can read the network traffic sees the questions, the answers and the" &
    " token. Without --host only this machine is served; reach it through an HTTPS or SSH tunnel."

proc publicHostNote*(publicHost, host: string): string =
  ## What a start warns of when the URL names a host that `--host` does not
  ## serve; "" otherwise.
  if publicHost.len == 0 or isLoopback(publicHost) or not isLoopback(host): return ""
  "warning: the URL names " & publicHost & ", but only this machine is served (" & host &
    "): it works through a tunnel to this port, or with --host."

proc runApp*(opts: AppOptions) =
  ## Run until Ctrl+Q / a quit signal. Raises `AppError` for bad options
  ## and `OSError` when the server cannot bind.
  if opts.noToken and not isLoopback(opts.host):
    raise newException(AppError, "--no-token needs a loopback --host (127.0.0.1)")
  let warning = plainHttpWarning(opts.host) & publicHostNote(opts.publicHost, opts.host)
  if warning.len > 0: stderr.writeLine "fasthtml-ask: " & warning
  createDir(opts.dir)
  let store = initStore(opts.dir)
  let runner = if opts.onAnswerCmd.strip.len > 0:
                 newNotifyRunner(opts.onAnswerCmd, opts.onAnswerTimeoutSecs)
               else: nil
  let commentRunner = if opts.onCommentCmd.strip.len > 0:
                        newNotifyRunner(opts.onCommentCmd, opts.onAnswerTimeoutSecs)
                      else: nil
  let priorityRunner = if opts.onPriorityCmd.strip.len > 0:
                         newNotifyRunner(opts.onPriorityCmd, opts.onAnswerTimeoutSecs)
                       else: nil
  let core = newAskCore(store, opts.undoWindowSecs, runner, commentNotify = commentRunner,
                        priorityNotify = priorityRunner)
  core.rescan()
  let token = chooseToken(opts.dir, noToken = opts.noToken, ephemeral = opts.ephemeralToken)
  let server = newAskServer(core, opts.host, opts.port, token, opts.publicHost,
                            bindRetrySecs = (if opts.port != 0: 3.0 else: 0.0))
  server.reconnectHint = opts.reconnectHint
  asyncCheck server.serve()
  let url = server.baseUrl
  let urlFile = writeUrlFile(opts.dir, url)
  gQuitSignal = 0

  if opts.noTui:
    installQuitHandlers()
    stdout.writeLine url
    stdout.flushFile()
    while gQuitSignal == 0:
      pollOnce(50)
      core.tick()
      core.rescanIfDue()
      server.pump()
    server.close()                 # first: hand the port over
    core.flushAll()
    removeUrlFile(urlFile)
    return

  let size = try: terminalSize() except OSError: (cols: 100, rows: 30)
  let h = newTerminalTestHarness(size.cols, size.rows)
  h.clearBytesEmitted()            # the headless driver's own start sequence
  let drv = newPosixDriver(size.cols, size.rows)
  drv.start()
  installQuitHandlers()
  # Under tmux `auto` follows the attached clients (a mosh client attaching
  # turns pictures into text, its leaving brings them back), read on the
  # probe thread; the first reading is waited for a moment, serving HTTP.
  let followClients = opts.graphics == gmAuto and getEnv("TMUX").len > 0
  var gfx: GraphicsConfig
  if followClients:
    probeChan.open()
    probeStop.store(false)
    probeNow.store(false)
    createThread(prober, probeLoop, opts.graphics)
    gfx = graphicsFrom(gmOff, GraphicsEnv())
    gfx.reason = "auto: under tmux, the clients not read yet"
    let stop = monoSeconds() + FirstProbeWaitSecs
    while monoSeconds() < stop:
      let (got, env) = probeChan.tryRecv()
      if got:
        gfx = graphicsFrom(opts.graphics, env)
        break
      pollOnce(50)
  else:
    gfx = graphicsFor(opts.graphics)
  let view = newAskTui(h, core, url, opts.dir, gfx, opts.caps)
  view.message = warning            # the terminal surface covers stderr
  var lastPaint = 0.0
  var dirty = true
  try:
    while gQuitSignal == 0 and not view.quitRequested:
      pollOnce(50)
      for ev in drv.readEvents():
        view.handleEvent(ev)
        dirty = true
        if ev.kind == ekResize:
          drv.resize(ev.resize.cols, ev.resize.rows)
          if followClients: probeNow.store(true)
        if view.pendingOutput.len > 0:
          # A resize: the screen is cleared and the next paint is whole.
          drv.writeRaw(view.pendingOutput)
          view.pendingOutput = ""
      core.tick()
      core.rescanIfDue()
      server.pump()
      let now = monoSeconds()
      if followClients:
        # Never blocks: the probe thread did the reading.
        let (got, env) = probeChan.tryRecv()
        if got:
          let g = graphicsFrom(opts.graphics, env)
          if g.tier != view.gfx.tier or g.textProse != view.gfx.textProse or
             g.cellW != view.gfx.cellW or g.cellH != view.gfx.cellH:
            drv.writeRaw(view.switchGraphics(g))
            dirty = true
          else:
            view.gfx.watchSockets = g.watchSockets
            view.gfx.reason = g.reason
      # A player that ends by itself is noticed at the next paint.
      if view.playing.pid > 0 and now - lastPaint >= 0.5: dirty = true
      # Repaint on change at once; the countdown only four times a second.
      if dirty or (view.needsPaint and now - lastPaint >= 0.25):
        view.paint()
        let bytes = h.bytesEmitted
        h.clearBytesEmitted()
        if bytes.len > 0:
          drv.writeRaw(bytes)
          drv.flushPending()
        lastPaint = now
        dirty = false
  finally:
    server.close()                 # first: hand the port over
    view.shutdownMedia()           # the players this terminal started, by pid
    if followClients:
      # Told to stop, not waited for: a probe stuck on a wedged tmux must
      # not hold up the quit (the process exit ends the thread).
      probeStop.store(true)
    drv.stop()
    core.flushAll()
    removeUrlFile(urlFile)

proc runClientPane*(opts: ClientOptions) =
  ## `fasthtml-ask client`: one question in this terminal, beside the
  ## running app (`client.nim`). Raises `AppError` for bad options.
  ## The question may be named by any part of its id (FHA-AREQ26): one
  ## question matching is opened; several are listed in the error (the
  ## command exits 2).
  if opts.id.len == 0: raise newException(AppError, "client needs --question <id>")
  let r = resolveClientId(opts)
  if r.problem.len > 0: raise newException(AppError, r.problem)
  if r.candidates.len > 0: raise newException(AppError, r.ambiguityReport)
  var o = opts
  o.id = r.id
  runClient(o, graphicsFor(opts.graphics))
