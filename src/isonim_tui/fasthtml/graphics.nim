## fasthtml/graphics.nim — FastHTML page content drawn as pictures in a terminal.
##
## The terminal view's graphical mode: `layout.layoutPageHybrid` splits a
## page into runs of content without form controls (HTML fragments) and the
## controls themselves; this module draws each fragment with the rich HTML
## renderer (`rich_html/`: layout engine, pure-Nim TrueType text, RGBA
## raster) into a `PageGraphic` exactly `cols` cells wide and a whole number
## of cells tall, and turns it into what one of eight graphics tiers shows:
##
## ```
## tier                 what the view draws                       escapes
## gtKittyPlaceholder   U+10EEEE cells + one Kitty upload (U=1)    APC G, once per image
## gtKittyDirect        blank cells + Kitty placements (a=p)       APC G, on layout change
## gtSixelNative        blank cells + a Sixel per visible slice     DCS q, on layout change
## gtITerm2Direct       blank cells + an iTerm2 PNG per slice       OSC 1337, on layout change
## gtUnicodeOctant      U+1CD00 octant cells, 24-bit colour         SGR only
## gtUnicodeSextant     U+1FB00 sextant cells, 24-bit colour        SGR only
## gtHalfBlock          ▀ half-block cells, 24-bit colour           SGR only
## gtAsciiFallback      nothing: the semantic text renderer         none
## ```
##
## **Media mode** (`textProse`, `--graphics=media`): the page is laid out by
## the text renderer — prose, headings and forms stay crisp terminal text —
## and only its `<img>`s and `<figure data-ah-chart>`s are pictures, drawn in
## a Unicode cell tier (`gtHalfBlock` by default): 24-bit colour SGR and
## text, which every terminal and multiplexer carries, mosh included.
##
## The cell tiers (placeholder and Unicode) are ordinary text cells, so the
## compositor diffs, scrolls and clips them like any other row, inside tmux
## too (the Kitty upload goes through tmux's DCS passthrough; the
## placeholder cells are text). The pixel tiers are drawn over blank cells
## after each paint whose visible slices changed, each slice cropped to the
## rows on screen.
##
## **Choosing the tier** (`chooseTier`) is a pure function of the requested
## mode (`--graphics=auto|kitty|kitty-direct|sixel|iterm2|unicode|octant|
## sextant|halfblock|off`, else `$FASTHTML_ASK_GRAPHICS`) and the
## environment. `auto` picks a pixel protocol the terminal is known to speak
## (Kitty / Ghostty → placeholders; iTerm2 / WezTerm → iTerm2; foot / mlterm
## / a `*sixel*` TERM → Sixel) and otherwise media mode (text prose, images
## and charts in half blocks) on a 24-bit colour terminal or under mosh,
## else the text renderer alone: Unicode block pictures of text are shapes,
## not reading matter, so prose is never drawn that way automatically. Under
## tmux the environment is the server's, not the viewers': `auto` reads the
## clients attached to the app's session (`probeTmux`: features, mosh among
## their parents, a nested tmux's own clients). Every client a Kitty or
## iTerm2 terminal: that tier. Otherwise native Sixel as soon as ONE client
## that is not mosh shows Sixel — tmux 3.4+ decodes the Sixel itself and
## sends it only to the clients that can show it, so a stale mosh client
## does not take the pictures away from the others. Otherwise media mode.
## No picture escape is longer than `MaxEscapeBytes`: tmux turns one that
## has not ended five seconds after it began into pane text; a Sixel band of
## one row still too long is cut into column pieces. Without a
## TrueType font (`truetype_raster.loadDefaultFontPack`) every mode falls
## back to text.

import std/[base64, hashes, math, os, osproc, posix, streams, strutils]
import ./layout
import ./rich_html/[layout_engine, rgba_raster, truetype_raster, raster, png, tiers, aspect,
                    cell_render, emit]

export RichThemeKind, FontPack, RgbaImage, hasTrueType, loadDefaultFontPack, loadFontPack, fontDirs,
  MaxCanvasBytes, MaxPageWork, PageBudget, PageLimitError, LeftOutSrc, newPageBudget

type
  GraphicsTier* = enum
    gtKittyPlaceholder = "kitty"
    gtKittyDirect = "kitty-direct"
    gtSixelNative = "sixel"
    gtITerm2Direct = "iterm2"
    gtUnicodeOctant = "octant"
    gtUnicodeSextant = "sextant"
    gtHalfBlock = "halfblock"
    gtAsciiFallback = "off"

  GraphicsMode* = enum
    gmAuto = "auto"
    gmKitty = "kitty"
    gmKittyDirect = "kitty-direct"
    gmSixel = "sixel"
    gmITerm2 = "iterm2"
    gmUnicode = "unicode"        ## the best Unicode tier: octants
    gmOctant = "octant"
    gmSextant = "sextant"
    gmHalfBlock = "halfblock"
    gmMedia = "media"            ## text prose; images and charts as half-block cells
    gmOff = "off"

  TmuxClient* = object
    ## A client attached to the tmux session the app's pane is in: what the
    ## pictures reach. Read with `list-clients`; `mosh` and `nested` from the
    ## client process's ancestry and terminal type.
    pid*: int
    termname*: string            ## `#{client_termname}`: the TERM it was started with
    termtype*: string            ## `#{client_termtype}`: its XTVERSION answer ("iTerm2 3.6.1", "tmux 3.8")
    features*: string            ## `#{client_termfeatures}`: "…,sixel,…" from DA1 / `terminal-features`
    mosh*: bool                  ## run by `mosh-server`: no picture escape reaches the screen
    nested*: bool                ## another tmux's client: a second multiplexer in between
    outerProbed*: bool           ## nested, and that tmux's own clients were read
    outer*: seq[TmuxClient]      ## nested: the clients of the tmux it runs in

  GraphicsEnv* = object
    ## The environment `chooseTier` reads (a value, so tests sweep it).
    term*, termProgram*, kittyWindowId*, tmux*, lcTerminal*, weztermPane*: string
    underMosh*: bool             ## outside tmux: the app runs under `mosh-server`
    colorTerm*: string           ## `$COLORTERM` (`truecolor` / `24bit`: 24-bit SGR)
    tmuxProbed*: bool            ## under tmux: its clients were read
    tmuxSixel*: bool             ## under tmux: the server decodes Sixel (`#{sixel_support}`)
    tmuxClients*: seq[TmuxClient] ## under tmux: the clients of the app's session
    tmuxSockets*: seq[string]    ## under tmux: the outer tmux servers read for nested clients

  GraphicsConfig* = object
    tier*: GraphicsTier
    tmux*: bool                  ## wrap pixel-protocol escapes for tmux's passthrough
    cellW*, cellH*: int          ## pixels per cell the pictures are drawn at
    theme*: RichThemeKind
    fonts*: FontPack
    textProse*: bool             ## media mode: text layout, only images and charts drawn in `tier`
    reason*: string              ## why this tier (diagnostics)
    watchSockets*: seq[string]   ## outer tmux servers whose clients also decide the tier

  GraphicRef* = object
    ## An `a.ah-file-ref` link drawn inside a picture.
    row*, rows*: int             ## its rows within the picture: `rows` from `row` on
    col0*, col1*: int            ## its columns there, [col0, col1)
    href*: string

  PageGraphic* = ref object
    key*: string                 ## the raster cache key it was drawn for
    img*: RgbaImage              ## cols*cellW x rows*cellH pixels
    cols*, rows*: int
    refs*: seq[GraphicRef]
    imageBytes*: int       ## what its pictures took from the page's budget
    work*: int             ## what drawing it took from the budget
    leftOut*: int          ## the smallest picture that did not fit in it (0: all did)
    lines*: seq[Line]            ## the cell rows (placeholder and Unicode tiers)
    imageIds*: seq[uint32]       ## Kitty image ids, one per chunk of `KittyChunkRows` rows
    uploads*: seq[string]        ## the Kitty upload of each chunk (placeholder, direct)

const
  DefaultCellW* = 10
  DefaultCellH* = 20
  KittyChunkRows* = 96           ## rows per Kitty image (within the diacritics table)
  KittyIdBase = 0x4A0000'u32     ## image ids: 24-bit, so a placeholder's fg colour carries them
  MaxEscapeBytes* = 32_768       ## the longest picture escape written
  ITerm2PartBytes* = 4096        ## base64 per iTerm2 `FilePart`, as Kitty's chunks
  SixelBandPixels = 60_000       ## first guess at a Sixel band's pixels before measuring

# ----------------------------------------------------------------------------
# Choosing a tier
# ----------------------------------------------------------------------------

proc parseGraphicsMode*(s: string): (bool, GraphicsMode) =
  let v = s.strip.toLowerAscii
  for m in GraphicsMode:
    if v == $m: return (true, m)
  case v
  of "", "on", "yes", "1": (true, gmAuto)
  of "no", "none", "text", "0", "false": (true, gmOff)
  of "kitty-placeholder": (true, gmKitty)
  of "half-block", "halfblocks": (true, gmHalfBlock)
  else: (false, gmAuto)

proc graphicsModeNames*(): string =
  var names: seq[string] = @[]
  for m in GraphicsMode: names.add $m
  names.join("|")

const ProbeTimeoutMs* = 3000
  ## The longest a probe command (`tmux`, `ps`) may run: a wedged tmux
  ## server never answers `list-clients`; past this the child is killed and
  ## the probe reads as failed.

var probeTimeoutMs* {.threadvar.}: int   ## 0: ProbeTimeoutMs (tests lower it)

proc runQuiet(exe: string; args: openArray[string]): (string, bool) =
  ## `exe args…`'s output, and whether it exited 0 within the probe timeout
  ## (killed, and failed, past it).
  let limit = if probeTimeoutMs > 0: probeTimeoutMs else: ProbeTimeoutMs
  var p: Process = nil
  try:
    p = startProcess(exe, args = @args, options = {poUsePath, poStdErrToStdOut})
    let code = p.waitForExit(limit)
    if p.running:
      p.kill()                       # our own child, never anything else
      discard p.waitForExit(500)
      p.close()
      return ("", false)
    let output = p.outputStream.readAll()
    p.close()
    (output.strip, code == 0)
  except CatchableError, OSError:
    if p != nil:
      try: p.close() except CatchableError, OSError: discard
    ("", false)

proc tmuxQuery(args: openArray[string]; socket = ""): string =
  ## `tmux args…`'s output, "" when it fails. `socket`: another server's
  ## (`-S`), else the one `$TMUX` names.
  let exe = findExe("tmux")
  if exe.len == 0: return ""
  let (output, ok) = runQuiet(exe, (if socket.len > 0: @["-S", socket] else: @[]) & @args)
  if ok: output else: ""

proc ancestors(pid: int): seq[(int, string)] =
  ## The parents of process `pid`, nearest first, with their command names
  ## (`ps`, the same on Linux and macOS), up to init.
  var p = pid
  for _ in 0 ..< 32:
    let (output, ok) = runQuiet("ps", ["-o", "ppid=", "-p", $p])
    if not ok: break
    let pp = try: parseInt(output.strip) except ValueError: 0
    if pp <= 1: break
    let (comm, _) = runQuiet("ps", ["-o", "comm=", "-p", $pp])
    result.add (pp, comm.strip.extractFilename)
    p = pp

proc isMoshServer(comm: string): bool =
  comm.startsWith("mosh-server") or comm.startsWith(".mosh-server")

proc underMoshServer*(pid: int): bool =
  ## Whether `mosh-server` is an ancestor of process `pid`. mosh draws the
  ## remote screen from its own terminal emulator, which keeps text and
  ## colours and drops every picture escape, Sixel, Kitty and iTerm2 alike.
  for (_, comm) in ancestors(pid):
    if comm.isMoshServer: return true
  false

const ClientFormat = "#{client_pid}\t#{session_id}\t#{client_termname}\t#{client_termtype}\t#{client_termfeatures}"

proc parseTmuxClients*(listing: string; sessions: openArray[string]): seq[TmuxClient] =
  ## The clients in `list-clients -F ClientFormat` output attached to one of
  ## `sessions` (session ids; all clients when empty).
  for line in listing.splitLines:
    let f = line.split('\t')
    if f.len < 5: continue
    if sessions.len > 0 and f[1] notin sessions: continue
    let pid = try: parseInt(f[0]) except ValueError: 0
    let nested = f[2].toLowerAscii.startsWith("tmux") or f[2].toLowerAscii.startsWith("screen") or
                 f[3].toLowerAscii.startsWith("tmux")
    result.add TmuxClient(pid: pid, termname: f[2], termtype: f[3], features: f[4], nested: nested)

proc tmuxSocketOf(serverPid: int; near: string): string =
  ## The socket of the tmux server with process id `serverPid`: one of the
  ## sockets beside `near` (our own server's) or in `$TMUX_TMPDIR`'s / /tmp's
  ## `tmux-<uid>` directory, asked for its `#{pid}`.
  var dirs: seq[string] = @[]
  if near.len > 0: dirs.add near.parentDir
  let uidDir = "tmux-" & $getuid()
  for base in [getEnv("TMUX_TMPDIR"), "/tmp", "/private/tmp"]:
    if base.len > 0 and (base / uidDir) notin dirs: dirs.add base / uidDir
  for d in dirs:
    if not dirExists(d): continue
    for kind, path in walkDir(d):
      if kind == pcDir: continue
      if tmuxQuery(["display-message", "-p", "#{pid}"], path) == $serverPid: return path
  ""

proc probeTmux(socket, pane: string; depth: int; seen: seq[string] = @[];
               visited: var seq[string]): (bool, bool, seq[TmuxClient]) =
  ## (read, the server decodes Sixel, the clients of the sessions holding
  ## `pane`) of the tmux at `socket` ("" for `$TMUX`'s), each client's
  ## ancestry checked for mosh, and a nested client's own tmux read the same
  ## way, `depth` levels out. Nesting is done with `$TMUX` unset, so that
  ## tmux is found as the nearest tmux server among the client's ancestors,
  ## and the pane as the process just below it.
  let window = if pane.len > 0: tmuxQuery(["display-message", "-p", "-t", pane, "#{window_id}"], socket)
               else: tmuxQuery(["display-message", "-p", "#{window_id}"], socket)
  if window.len == 0: return (false, false, @[])
  var sessions: seq[string] = @[]
  for line in tmuxQuery(["list-windows", "-a", "-F", "#{session_id} #{window_id}"], socket).splitLines:
    let f = line.splitWhitespace
    if f.len == 2 and f[1] == window and f[0] notin sessions: sessions.add f[0]
  let sixel = tmuxQuery(["display-message", "-p", "#{sixel_support}"], socket) == "1"
  let serverPid = try: parseInt(tmuxQuery(["display-message", "-p", "#{pid}"], socket)) except ValueError: -1
  var clients = parseTmuxClients(tmuxQuery(["list-clients", "-F", ClientFormat], socket), sessions)
  let here = if socket.len > 0: socket else: getEnv("TMUX").split(',')[0]
  for c in clients.mitems:
    if c.pid <= 0: continue
    let chain = ancestors(c.pid)
    for (_, comm) in chain:
      if comm.isMoshServer: c.mosh = true
    if not c.nested or c.mosh or depth <= 0: continue
    for i, (pid, comm) in chain:
      if not comm.startsWith("tmux"): continue
      # A client nested in a pane of this very server (a session viewing
      # another) reaches whoever views that pane here: its "outer" clients
      # are read from this server, once (`seen` stops the loop).
      let outerSock = if pid == serverPid: here else: tmuxSocketOf(pid, here)
      if outerSock.len == 0 or outerSock in seen: break
      let panePid = if i > 0: chain[i - 1][0] else: c.pid
      var outerPane = ""
      for line in tmuxQuery(["list-panes", "-a", "-F", "#{pane_pid} #{pane_id}"], outerSock).splitLines:
        let f = line.splitWhitespace
        if f.len == 2 and f[0] == $panePid: outerPane = f[1]
      if outerSock notin visited and outerSock != here: visited.add outerSock
      if outerPane.len > 0:
        let (ok, _, outer) = probeTmux((if outerSock == here and socket.len == 0: "" else: outerSock),
                                       outerPane, depth - 1, seen & @[here], visited)
        c.outerProbed = ok
        c.outer = outer
      break
  (true, sixel, clients)

proc tmuxClientsSignature*(outer: openArray[string] = []): string =
  ## A cheap fingerprint of the attached clients (one `tmux` call a server:
  ## ours and the `outer` ones nested clients run in), to see when the tier
  ## has to be chosen again: a client attached, detached, or learned its
  ## features.
  if getEnv("TMUX").len == 0: return ""
  result = tmuxQuery(["list-clients", "-F", ClientFormat])
  for sock in outer:
    result.add "\n@" & sock & "\n" & tmuxQuery(["list-clients", "-F", ClientFormat], sock)

proc graphicsEnvFromProcess*(): GraphicsEnv =
  result = GraphicsEnv(term: getEnv("TERM"), termProgram: getEnv("TERM_PROGRAM"),
                       kittyWindowId: getEnv("KITTY_WINDOW_ID"), tmux: getEnv("TMUX"),
                       lcTerminal: getEnv("LC_TERMINAL"), weztermPane: getEnv("WEZTERM_PANE"),
                       colorTerm: getEnv("COLORTERM"))
  if result.tmux.len > 0:
    var visited: seq[string] = @[]
    let (ok, sixel, clients) = probeTmux("", getEnv("TMUX_PANE"), depth = 3, visited = visited)
    result.tmuxSockets = visited
    result.tmuxProbed = ok
    result.tmuxSixel = sixel
    result.tmuxClients = clients
  else:
    result.underMosh = underMoshServer(getCurrentProcessId())

proc enableTmuxPassthrough*() =
  ## Let this pane's graphics escapes through tmux (`allow-passthrough`, a
  ## pane option: no other pane changes). Off by default since tmux 3.3.
  if getEnv("TMUX").len == 0: return
  let pane = getEnv("TMUX_PANE")
  if tmuxQuery(@["show-options", "-pqv"] & (if pane.len > 0: @["-t", pane] else: @[]) &
               @["allow-passthrough"]) notin ["on", "all"]:
    discard tmuxQuery(@["set-option", "-pq"] & (if pane.len > 0: @["-t", pane] else: @[]) &
                      @["allow-passthrough", "on"])

proc hasFeature(c: TmuxClient; name: string): bool =
  name in c.features.toLowerAscii.split(',')

proc anyMosh(cs: seq[TmuxClient]): bool =
  for c in cs:
    if c.mosh or c.nested and anyMosh(c.outer): return true
  false

proc showsSixel*(c: TmuxClient): bool =
  ## Whether a Sixel picture tmux sends this client reaches a screen: the
  ## client says it decodes Sixel (DA1, or `terminal-features`), is not
  ## mosh, and, when it is another tmux whose clients were read, at least
  ## one of those shows it (that tmux, too, sends Sixel only to the clients
  ## that show it).
  if c.mosh or not c.hasFeature("sixel"): return false
  if c.nested and c.outerProbed:
    for o in c.outer:
      if o.showsSixel: return true
    return false
  true

proc showsEverySixel(c: TmuxClient): bool =
  ## `showsSixel`, and a nested client's outer clients all of them.
  if c.mosh or not c.hasFeature("sixel"): return false
  if c.nested and c.outerProbed:
    if c.outer.len == 0: return false
    for o in c.outer:
      if not o.showsEverySixel: return false
  true

proc terminalName(c: TmuxClient): string = (c.termtype & " " & c.termname).toLowerAscii

type Choice = object
  tier: GraphicsTier
  textProse: bool
  why: string

const MediaTier = gtHalfBlock    ## the cell tier of media mode: ▀ is in every font

proc media(why: string): Choice =
  Choice(tier: MediaTier, textProse: true,
         why: why & ": text, images and charts as half-block cells")

proc chooseUnderTmux(env: GraphicsEnv): Choice =
  ## `auto` inside tmux. `TERM_PROGRAM`, `LC_TERMINAL` and `KITTY_WINDOW_ID`
  ## are the environment of whoever started the tmux server, long ago and
  ## maybe elsewhere; what decides is the clients attached to this pane's
  ## session now. Kitty and iTerm2 need every client to speak them (tmux
  ## passes the escapes to all); Sixel needs one (tmux decodes it and sends
  ## it to those that show it); else media mode, text cells every client
  ## shows, mosh included.
  if not env.tmuxProbed:
    return media("auto: under tmux, its clients could not be read")
  let cs = env.tmuxClients
  if cs.len == 0:
    return media("auto: under tmux, no client attached")
  let mosh = anyMosh(cs)
  var allSixel = env.tmuxSixel
  var anySixel = false
  var allKitty, allITerm2 = true
  for c in cs:
    if not c.showsEverySixel: allSixel = false
    if c.showsSixel: anySixel = true
    let name = c.terminalName
    if c.mosh or c.nested or not ("kitty" in name or "ghostty" in name): allKitty = false
    if c.mosh or c.nested or not ("iterm2" in name or "wezterm" in name): allITerm2 = false
  if allSixel:
    return Choice(tier: gtSixelNative, why: "auto: under tmux, which draws Sixel for each of its clients")
  if allKitty:
    return Choice(tier: gtKittyPlaceholder, why: "auto: under tmux, Kitty clients (Unicode placeholders)")
  if allITerm2:
    return Choice(tier: gtITerm2Direct, why: "auto: under tmux, iTerm2 clients (inline images, in parts)")
  if anySixel and env.tmuxSixel:
    return Choice(tier: gtSixelNative,
                  why: "auto: under tmux, a client that shows Sixel (tmux sends it to those that can" &
                       (if mosh: "; not to the mosh clients)" else: ")"))
  if mosh:
    return media("auto: under tmux, a mosh client (no picture escape reaches it)")
  media("auto: under tmux, no client shows pixel pictures")

proc chooseGraphics*(mode: GraphicsMode; env: GraphicsEnv): (GraphicsTier, bool, string) =
  ## The tier for `mode` in `env`, whether the prose stays text (media
  ## mode), and why.
  var c: Choice
  case mode
  of gmOff: c = Choice(tier: gtAsciiFallback, why: "--graphics=off")
  of gmKitty: c = Choice(tier: gtKittyPlaceholder, why: "--graphics=kitty")
  of gmKittyDirect: c = Choice(tier: gtKittyDirect, why: "--graphics=kitty-direct")
  of gmSixel: c = Choice(tier: gtSixelNative, why: "--graphics=sixel")
  of gmITerm2: c = Choice(tier: gtITerm2Direct, why: "--graphics=iterm2")
  of gmUnicode, gmOctant: c = Choice(tier: gtUnicodeOctant, why: "--graphics=" & $mode)
  of gmSextant: c = Choice(tier: gtUnicodeSextant, why: "--graphics=sextant")
  of gmHalfBlock: c = Choice(tier: gtHalfBlock, why: "--graphics=halfblock")
  of gmMedia: c = media("--graphics=media")
  of gmAuto:
    let term = env.term.toLowerAscii
    let prog = env.termProgram.toLowerAscii
    let truecolor = env.colorTerm.toLowerAscii in ["truecolor", "24bit"] or "direct" in term
    if env.tmux.len > 0: c = chooseUnderTmux(env)
    elif env.underMosh:
      c = media("auto: under mosh, which shows no picture escape")
    elif term == "dumb" or term.len == 0 and prog.len == 0 and env.kittyWindowId.len == 0:
      c = Choice(tier: gtAsciiFallback, why: "auto: no terminal type")
    elif env.kittyWindowId.len > 0 or "kitty" in term or "ghostty" in term or
         prog in ["kitty", "ghostty"]:
      c = Choice(tier: gtKittyPlaceholder, why: "auto: Kitty graphics (Unicode placeholders)")
    elif prog in ["iterm.app", "iterm2", "wezterm"] or env.lcTerminal.toLowerAscii == "iterm2" or
         env.weztermPane.len > 0:
      c = Choice(tier: gtITerm2Direct, why: "auto: iTerm2 inline images")
    elif term in ["foot", "foot-extra", "mlterm", "yaft-256color", "contour"] or "sixel" in term:
      c = Choice(tier: gtSixelNative, why: "auto: Sixel")
    elif truecolor:
      c = media("auto: no pixel graphics protocol, 24-bit colour")
    else:
      c = Choice(tier: gtAsciiFallback, why: "auto: no pixel graphics protocol detected")
  (c.tier, c.textProse, c.why)

proc chooseTier*(mode: GraphicsMode; env: GraphicsEnv): (GraphicsTier, string) =
  ## The tier for `mode` in `env`, and why (`chooseGraphics` without the
  ## media flag).
  let (tier, _, why) = chooseGraphics(mode, env)
  (tier, why)

proc resolveGraphics*(mode: GraphicsMode; env: GraphicsEnv; fonts: FontPack;
                      cellW = DefaultCellW; cellH = DefaultCellH;
                      theme = rtkDark): GraphicsConfig =
  ## The configuration the view draws with: `chooseTier`, then the text
  ## fallback when no TrueType font was found.
  let (tier, prose, why) = chooseGraphics(mode, env)
  result = GraphicsConfig(tier: tier, textProse: prose, reason: why, tmux: env.tmux.len > 0,
                          watchSockets: env.tmuxSockets,
                          cellW: max(4, cellW), cellH: max(8, cellH), theme: theme, fonts: fonts)
  if tier != gtAsciiFallback and (fonts.isNil or not fonts.hasTrueType):
    result.tier = gtAsciiFallback
    result.textProse = false
    result.reason = why & "; no TrueType font found (set FASTHTML_FONT_DIR): text"

proc graphical*(cfg: GraphicsConfig): bool {.inline.} = cfg.tier != gtAsciiFallback

proc isPixelOverlay*(t: GraphicsTier): bool {.inline.} =
  ## Tiers drawn over blank cells after the paint.
  t in {gtKittyDirect, gtSixelNative, gtITerm2Direct}

# ----------------------------------------------------------------------------
# Kitty Unicode placeholders
# ----------------------------------------------------------------------------

const
  RowColDiacritics = [
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A,
    0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357, 0x035B, 0x0363, 0x0364, 0x0365,
    0x0366, 0x0367, 0x0368, 0x0369, 0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F,
    0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
    0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1, 0x05A8, 0x05A9,
    0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615,
    0x0616, 0x0617, 0x0657, 0x0658, 0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6,
    0x06D7, 0x06D8, 0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
    0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736,
    0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743, 0x0745, 0x0747, 0x0749, 0x074A,
    0x07EB, 0x07EC, 0x07ED, 0x07EE, 0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817,
    0x0818, 0x0819, 0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822,
    0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C, 0x082D, 0x0951,
    0x0953, 0x0954, 0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD,
    0x193A, 0x1A17, 0x1A75, 0x1A76, 0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C,
    0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71, 0x1B72, 0x1B73, 0x1CD0, 0x1CD1,
    0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4, 0x1DC5, 0x1DC6,
    0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1, 0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5,
    0x1DD6, 0x1DD7, 0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF,
    0x1DE0, 0x1DE1, 0x1DE2, 0x1DE3, 0x1DE4, 0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1,
    0x20D4, 0x20D5, 0x20D6, 0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0,
    0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2, 0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6,
    0x2DE7, 0x2DE8, 0x2DE9, 0x2DEA, 0x2DEB, 0x2DEC, 0x2DED, 0x2DEE, 0x2DEF, 0x2DF0,
    0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4, 0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA,
    0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C, 0xA67D, 0xA6F0, 0xA6F1,
    0xA8E0, 0xA8E1, 0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5, 0xA8E6, 0xA8E7, 0xA8E8, 0xA8E9,
    0xA8EA, 0xA8EB, 0xA8EC, 0xA8ED, 0xA8EE, 0xA8EF, 0xA8F0, 0xA8F1, 0xAAB0, 0xAAB2,
    0xAAB3, 0xAAB7, 0xAAB8, 0xAABE, 0xAABF, 0xAAC1, 0xFE20, 0xFE21, 0xFE22, 0xFE23,
    0xFE24, 0xFE25, 0xFE26, 0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187, 0x1D188,
    0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244]
    ## Kitty's `rowcolumn-diacritics.txt`: diacritic `i` on a placeholder cell
    ## names row (first) or column (second) `i` of the image.

  PlaceholderRune* = "\u{10EEEE}"

proc utf8Of(cp: int): string =
  if cp < 0x80: result.add char(cp)
  elif cp < 0x800:
    result.add char(0xC0 or (cp shr 6))
    result.add char(0x80 or (cp and 0x3F))
  elif cp < 0x10000:
    result.add char(0xE0 or (cp shr 12))
    result.add char(0x80 or ((cp shr 6) and 0x3F))
    result.add char(0x80 or (cp and 0x3F))
  else:
    result.add char(0xF0 or (cp shr 18))
    result.add char(0x80 or ((cp shr 12) and 0x3F))
    result.add char(0x80 or ((cp shr 6) and 0x3F))
    result.add char(0x80 or (cp and 0x3F))

proc diacritic*(i: int): string = utf8Of(RowColDiacritics[min(i, RowColDiacritics.high)])

proc maxPlaceholderCols*(): int = RowColDiacritics.len

proc idColour*(id: uint32): string =
  ## The foreground colour that names Kitty image `id` on a placeholder cell.
  "#" & toHex(int((id shr 16) and 0xFF), 2).toLowerAscii & toHex(int((id shr 8) and 0xFF), 2).toLowerAscii &
    toHex(int(id and 0xFF), 2).toLowerAscii

proc kittyUpload*(png: string; id: uint32; cols, rows: int; virtual: bool; tmux: bool): string =
  ## Transmit a PNG as Kitty image `id`: displayed through a virtual
  ## placement of `cols` x `rows` cells (`U=1`) for the placeholders, else
  ## stored only (`a=t`), for placements. Quiet (`q=2`), chunked.
  let b64 = base64.encode(png)
  var pos = 0
  while pos < b64.len or pos == 0:
    let stop = min(pos + KittyChunkBytes, b64.len)
    let more = if stop >= b64.len: 0 else: 1
    var ctrl = ""
    if pos == 0:
      ctrl = (if virtual: "a=T,U=1,c=" & $cols & ",r=" & $rows & "," else: "a=t,") &
             "f=100,t=d,i=" & $id & ",q=2,m=" & $more
    else:
      ctrl = "m=" & $more & ",q=2"
    let esc = ApcPrefix & ctrl & ";" & b64[pos ..< stop] & StringTerminator
    result.add(if tmux: tmuxPassthrough(esc) else: esc)
    pos = stop
    if b64.len == 0: break

proc kittyPlace*(id: uint32; srcY, srcW, srcH, cols, rows: int; tmux: bool): string =
  ## Place rows `[srcY, srcY + srcH)` of Kitty image `id` at the cursor over
  ## `cols` x `rows` cells, the cursor kept (`C=1`).
  let esc = ApcPrefix & "a=p,i=" & $id & ",p=1,x=0,y=" & $srcY & ",w=" & $srcW & ",h=" & $srcH &
            ",c=" & $cols & ",r=" & $rows & ",C=1,q=2" & StringTerminator
  if tmux: tmuxPassthrough(esc) else: esc

proc kittyDeletePlacements*(id: uint32; tmux: bool): string =
  let esc = ApcPrefix & "a=d,d=i,i=" & $id & ",q=2" & StringTerminator
  if tmux: tmuxPassthrough(esc) else: esc

# ----------------------------------------------------------------------------
# Drawing a fragment
# ----------------------------------------------------------------------------

proc pixelWidth*(cfg: GraphicsConfig; cols: int): int = max(1, cols) * cfg.cellW

proc rasterKey*(cfg: GraphicsConfig; qid, html, css: string; cols: int): string =
  ## What a picture depends on: the question, its content, the pixel width
  ## (so a resize draws it again), the cell size, the theme and the tier.
  qid & "|" & $hash(html & "\0" & css) & "|" & $cfg.pixelWidth(cols) & "x" & $cfg.cellH & "|" &
    $cfg.theme & "|" & $cfg.tier & (if cfg.textProse: "|media" else: "")

proc cropRows*(img: RgbaImage; y0, h: int): RgbaImage =
  ## Rows `[y0, y0 + h)` of `img`.
  let a = max(0, min(y0, img.height))
  let b = max(a, min(y0 + h, img.height))
  let stride = img.width * 4
  initRgbaImage(img.width, b - a, img.pixels[a * stride ..< b * stride])

proc cropCols*(img: RgbaImage; x0, w: int): RgbaImage =
  ## Columns `[x0, x0 + w)` of `img`.
  let a = max(0, min(x0, img.width))
  let b = max(a, min(x0 + w, img.width))
  var px = newSeq[uint8]((b - a) * img.height * 4)
  for y in 0 ..< img.height:
    let src = (y * img.width + a) * 4
    let dst = y * (b - a) * 4
    for i in 0 ..< (b - a) * 4: px[dst + i] = img.pixels[src + i]
  initRgbaImage(b - a, img.height, px)

proc pixelVariance*(img: RgbaImage): float =
  ## The variance of the pixels' luminance: zero for a blank picture.
  let n = img.width * img.height
  if n == 0: return 0
  var s, s2 = 0.0
  for i in 0 ..< n:
    let l = 0.2126 * float(img.pixels[i * 4]) + 0.7152 * float(img.pixels[i * 4 + 1]) +
            0.0722 * float(img.pixels[i * 4 + 2])
    s += l
    s2 += l * l
  let m = s / float(n)
  s2 / float(n) - m * m

proc rgbHex(c: Rgb): string =
  "#" & toHex(int(c.r), 2).toLowerAscii & toHex(int(c.g), 2).toLowerAscii & toHex(int(c.b), 2).toLowerAscii

proc cellTierOf(t: GraphicsTier): ImageTier =
  case t
  of gtUnicodeOctant: itOctant
  of gtUnicodeSextant: itSextant
  else: itHalfBlock

var nextKittyId {.threadvar.}: uint32

proc newKittyId(): uint32 =
  inc nextKittyId
  KittyIdBase + (nextKittyId and 0xFFFF'u32)

proc drawsSomething(dl: RichDisplayList): bool =
  ## Whether the display list has anything to see: text, an image, a shape.
  for op in dl.ops:
    case op.kind
    of ropText:
      if op.text.strip.len > 0: return true
    of ropImage, ropPolyline, ropCircle, ropBorder, ropLine, ropRule: return true
    of ropRect, ropRoundedRect:
      if op.hasFill or op.hasStroke: return true
  false

func cellWork(tier: GraphicsTier): int =
  ## What `prepareCells` takes for a cell, whatever its size, in pixels drawn.
  case tier
  of gtUnicodeOctant: 5200
  of gtUnicodeSextant, gtHalfBlock: 1600
  else: 0

proc rasterizeFragment*(cfg: GraphicsConfig; html, css: string; cols: int;
                        refs: seq[(string, string)] = @[]; key = "";
                        budget: PageBudget = nil;
                        makeRoom: proc (bytes: int) = nil): PageGraphic =
  ## `html` drawn `cols` cells wide, with its file links (`refs`: element id,
  ## href) located in cells; nil when it draws nothing (no operations, or a
  ## zero height). What it takes comes out of `budget` (nil: one of its own). A
  ## failure of the renderer raises, and so does a page over its budget
  ## (`PageLimitError`): the caller shows it as text. `makeRoom` is told
  ## what the picture is about to take.
  if cfg.fonts.isNil or not cfg.fonts.hasTrueType:
    raise newException(ValueError, "no TrueType font to draw text with")
  var opts = defaultLayoutOptions(cfg.pixelWidth(cols), cfg.theme)
  if css.len > 0: opts.cssRules = parseLightweightCss(css)
  if budget != nil: opts.budget = budget
  let (pictures, work) = (opts.budget.pictures, opts.budget.work)
  opts.budget.leftOut = 0
  let res = layoutHtmlWithBoxes(html, opts, makeTtfMeasurer(cfg.fonts))
  # Also when what is left of it draws nothing.
  if res.cut: raise newException(PageLimitError, "the page is longer than the renderer takes")
  let dl = res.displayList
  if not drawsSomething(dl) or dl.height <= 0: return nil
  let rows = max(1, (dl.height + cfg.cellH - 1) div cfg.cellH)
  let height = rows * cfg.cellH
  # Before the pixels are drawn: turning them into characters takes longer.
  if height <= opts.budget.canvas div 4 div max(1, dl.width):
    opts.budget.draw(rows * cols * cellWork(cfg.tier))
  if makeRoom != nil and height <= opts.budget.canvas div 4 div max(1, dl.width):
    makeRoom(dl.width * height * 4)
  let img = rasterizeDisplayList(dl, cfg.fonts, scrollY = 0, viewHeight = height,
                                 budget = opts.budget)
  result = PageGraphic(key: key, img: img, cols: cols, rows: rows,
                       imageBytes: pictures - opts.budget.pictures, work: work - opts.budget.work,
                       leftOut: opts.budget.leftOut)
  for (id, href) in refs:
    let (found, box) = res.findBoxById(id)
    if not found or box.w <= 0: continue
    # The rows and columns of the picture the box covers; none when it lies
    # outside the picture.
    let r0 = clamp(toPx(floor(box.y / float32(cfg.cellH))), 0, rows)
    let r1 = clamp(toPx(ceil((box.y + box.h) / float32(cfg.cellH))), 0, rows)
    let c0 = clamp(toPx(floor(box.x / float32(cfg.cellW))), 0, cols)
    let c1 = clamp(toPx(ceil((box.x + box.w) / float32(cfg.cellW))), 0, cols)
    if c0 >= c1 or r0 >= r1: continue
    result.refs.add GraphicRef(row: r0, rows: r1 - r0, col0: c0, col1: c1, href: href)

proc prepareCells*(g: PageGraphic; cfg: GraphicsConfig) =
  ## What the tier needs before the picture is shown: the cell rows of the
  ## placeholder and Unicode tiers, the Kitty uploads.
  if g == nil: return
  g.lines.setLen(0)
  g.imageIds.setLen(0)
  g.uploads.setLen(0)
  case cfg.tier
  of gtKittyPlaceholder, gtKittyDirect:
    let cols = min(g.cols, maxPlaceholderCols())
    var r0 = 0
    while r0 < g.rows:
      let n = min(KittyChunkRows, g.rows - r0)
      let id = newKittyId()
      let chunk = cropRows(g.img, r0 * cfg.cellH, n * cfg.cellH)
      let png = encodePng(chunk.width, chunk.height, chunk.pixels)
      g.imageIds.add id
      g.uploads.add kittyUpload(png, id, cols, n, virtual = cfg.tier == gtKittyPlaceholder,
                                tmux = cfg.tmux)
      if cfg.tier == gtKittyPlaceholder:
        let st = TextStyle(fg: idColour(id))
        for r in 0 ..< n:
          var text = ""
          let rd = diacritic(r)
          for c in 0 ..< cols:
            text.add PlaceholderRune & rd & diacritic(c)
          g.lines.add @[Seg(text: text, style: st)]
      r0 += n
  of gtUnicodeOctant, gtUnicodeSextant, gtHalfBlock:
    let fit = CellFit(cols: g.cols, rows: g.rows, aspect: DefaultCellAspect,
                      sourceWidth: g.img.width, sourceHeight: g.img.height)
    let grid = renderCells(g.img, cellTierOf(cfg.tier), fit)
    for r in 0 ..< grid.rows:
      var line: Line = @[]
      for c in 0 ..< grid.cols:
        let cell = grid.cellAt(c, r)
        let st = TextStyle(fg: rgbHex(cell.fg), bg: rgbHex(cell.bg))
        if line.len > 0 and line[^1].style == st: line[^1].text.add cell.glyph
        else: line.add Seg(text: cell.glyph, style: st)
      g.lines.add line
  of gtSixelNative, gtITerm2Direct, gtAsciiFallback: discard

proc blankLine*(cols: int): Line = @[Seg(text: spaces(max(1, cols)))]

proc rowLine*(g: PageGraphic; row: int): Line =
  ## What the view draws on the picture's `row`.
  if row < g.lines.len: g.lines[row] else: blankLine(g.cols)

# ----------------------------------------------------------------------------
# Pixel overlays (Kitty placements, Sixel, iTerm2)
# ----------------------------------------------------------------------------

type
  GraphicSlice* = object
    ## Rows `[first, first + n)` of a picture shown from screen row `screenRow`.
    g*: PageGraphic
    first*, n*: int
    screenRow*, screenCol*: int

proc sliceKey*(s: seq[GraphicSlice]): string =
  for x in s: result.add x.g.key & "@" & $x.first & "+" & $x.n & ">" & $x.screenRow & "," & $x.screenCol & ";"

proc iterm2Multipart*(png: string; cols, rows: int): string =
  ## A PNG as iTerm2's multipart inline file (`MultipartFile`, `FilePart`
  ## each `ITerm2PartBytes` of base64, `FileEnd`), sized to `cols` x `rows`
  ## cells: each escape short enough for tmux to finish well inside its five
  ## seconds, the way iTerm2 documents for tmux.
  let b64 = base64.encode(png)
  result = "\x1b]1337;MultipartFile=inline=1;size=" & $png.len & ";width=" & $cols & ";height=" &
           $rows & ";preserveAspectRatio=0\x07"
  var pos = 0
  while pos < b64.len:
    let stop = min(pos + ITerm2PartBytes, b64.len)
    result.add "\x1b]1337;FilePart=" & b64[pos ..< stop] & "\x07"
    pos = stop
  result.add "\x1b]1337;FileEnd\x07"

proc sixelBands*(cfg: GraphicsConfig; s: GraphicSlice): string =
  ## Slice `s` as Sixel bands of whole rows, top to bottom, each a Sixel of
  ## at most `MaxEscapeBytes`: tmux decodes a Sixel only when the whole
  ## sequence arrived within five seconds and fits its `input-buffer-size`,
  ## and re-sends it to each client, a nested tmux applying the same limits
  ## again. A band is halved by rows while too long; a one-row band still
  ## too long is cut into column pieces, each placed at its own cell.
  proc piece(r0, c0, nc: int; res: var string) =
    let rows = cropRows(s.g.img, (s.first + r0) * cfg.cellH, cfg.cellH)
    let crop = cropCols(rows, c0 * cfg.cellW, nc * cfg.cellW)
    let em = emitSixelImage(crop, nc, 1, cfg.cellW, cfg.cellH, wrapForTmux = false)
    if em.bytes.len > MaxEscapeBytes and nc > 1:
      piece(r0, c0, nc div 2, res)
      piece(r0, c0 + nc div 2, nc - nc div 2, res)
    else:
      res.add "\x1b7\x1b[" & $(s.screenRow + r0 + 1) & ";" & $(s.screenCol + c0 + 1) & "H" &
              em.bytes & "\x1b8"
  proc band(r0, n: int; res: var string) =
    let crop = cropRows(s.g.img, (s.first + r0) * cfg.cellH, n * cfg.cellH)
    let em = emitSixelImage(crop, s.g.cols, n, cfg.cellW, cfg.cellH, wrapForTmux = false)
    if em.bytes.len > MaxEscapeBytes and n > 1:
      band(r0, n div 2, res)
      band(r0 + n div 2, n - n div 2, res)
    elif em.bytes.len > MaxEscapeBytes:
      piece(r0, 0, s.g.cols, res)
    else:
      res.add "\x1b7\x1b[" & $(s.screenRow + r0 + 1) & ";" & $(s.screenCol + 1) & "H" & em.bytes & "\x1b8"
  # Start from bands of about SixelBandPixels, halved while too long.
  let perRow = max(1, s.g.img.width * cfg.cellH)
  let rowsPer = max(1, SixelBandPixels div perRow)
  var r = 0
  while r < s.n:
    let n = min(rowsPer, s.n - r)
    band(r, n, result)
    r += n

proc overlayBytes*(cfg: GraphicsConfig; slices: seq[GraphicSlice]): string =
  ## The escapes that draw `slices` on a pixel tier, each at its cell with
  ## the cursor saved and restored around it.
  for s in slices:
    if s.n <= 0: continue
    let at = "\x1b7\x1b[" & $(s.screenRow + 1) & ";" & $(s.screenCol + 1) & "H"
    case cfg.tier
    of gtKittyDirect:
      var r = s.first
      var screen = s.screenRow
      while r < s.first + s.n:
        let chunk = r div KittyChunkRows
        let inChunk = r - chunk * KittyChunkRows
        let n = min(s.first + s.n - r, KittyChunkRows - inChunk)
        if chunk < s.g.imageIds.len:
          result.add "\x1b7\x1b[" & $(screen + 1) & ";" & $(s.screenCol + 1) & "H" &
                     kittyPlace(s.g.imageIds[chunk], inChunk * cfg.cellH, s.g.img.width, n * cfg.cellH,
                                s.g.cols, n, cfg.tmux) & "\x1b8"
        r += n
        screen += n
    of gtSixelNative:
      result.add sixelBands(cfg, s)
    of gtITerm2Direct:
      let crop = cropRows(s.g.img, s.first * cfg.cellH, s.n * cfg.cellH)
      let png = encodePng(crop.width, crop.height, crop.pixels)
      let esc = if cfg.tmux: tmuxPassthroughEach(iterm2Multipart(png, s.g.cols, s.n))
                else: iterm2Inline(png.toOpenArrayByte(0, png.high), s.g.cols, s.n)
      result.add at & esc & "\x1b8"
    else: discard

proc hasKittyGraphics*(s: string): bool = ApcPrefix in s
proc hasSixel*(s: string): bool = "\x1bPq" in s or "\x1bP0;1q" in s or "\x1bP0;0;0q" in s or
                                  "\x1bP9;1q" in s or ("\x1bP" in s and "q\"" in s)
proc hasITerm2*(s: string): bool = "\x1b]1337;File=" in s or "\x1b]1337;MultipartFile=" in s
proc hasPlaceholders*(s: string): bool = PlaceholderRune in s
proc hasGraphicsEscape*(s: string): bool = containsGraphicsEscape(s)
