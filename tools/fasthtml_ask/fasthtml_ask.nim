## fasthtml-ask — answer queued FastHTML questions in a terminal and a
## browser from one process.
##
##   fasthtml-ask [serve] [--dir DIR] [--host ADDR] [--port N]
##                [--public-host NAME] [--no-token] [--ephemeral-token]
##                [--reconnect-hint TEXT] [--undo-window-secs S]
##                [--on-answer-cmd CMD] [--on-answer-timeout-secs S]
##                [--on-comment-cmd CMD] [--on-priority-cmd CMD] [--no-tui]
##                [--graphics auto|kitty|kitty-direct|sixel|iterm2|unicode|off]
##   fasthtml-ask client --question ID [--url URL | --dir DIR] [--graphics MODE]
##   fasthtml-ask validate [--json] FILE-OR-DIR
##
## See the module documentation of `isonim_tui/fasthtml/ask/app` and
## `docs/fasthtml-ask.md` for the on-disk protocol.
##
## The SVG, audio and video add-ons (FHA-AREQ24) are compiled in unless
## built with `-d:fasthtmlNoSvg`, `-d:fasthtmlNoAudio` or
## `-d:fasthtmlNoVideo`; without one, its elements show their fallback card.

import std/[os, parseopt, strutils, json]
import isonim_tui/fasthtml/portable
import isonim_tui/fasthtml/ask/app
from isonim_tui/fasthtml/ask/store import isValidId
import isonim_tui/fasthtml/graphics
import isonim_tui/fasthtml/capabilities
when not defined(fasthtmlNoSvg): import isonim_tui/fasthtml/addons/svg_resvg
when not defined(fasthtmlNoAudio): import isonim_tui/fasthtml/addons/audio
when not defined(fasthtmlNoVideo): import isonim_tui/fasthtml/addons/video

proc addonCapabilities(): FastHtmlCapabilities =
  ## The add-ons this build carries (SVG first: a video poster may be an SVG).
  when not defined(fasthtmlNoSvg): registerSvgResvgAddon(result)
  when not defined(fasthtmlNoAudio): registerAudioAddon(result)
  when not defined(fasthtmlNoVideo): registerVideoAddon(result)

const Usage = """
Usage:
  fasthtml-ask [serve] [options]      run the terminal and web surfaces
  fasthtml-ask client --question ID [--url URL | --dir DIR] [--graphics MODE]
                                      one question in this terminal, beside
                                      the running app (answered or not)
  fasthtml-ask validate [--json] PATH check a page or directory against the
                                      portable FastHTML subset

Options for serve:
  --dir DIR                 state directory (default $FASTHTML_ASK_DIR, else
                            $XDG_STATE_HOME/fasthtml-ask)
  --host ADDR               address to bind (default 127.0.0.1, this machine
                            only); any other address is served over plain
                            HTTP, with a warning
  --port N                  port (default 0: any free port)
  --public-host NAME        host name printed in the URL
  --no-token                no URL token (loopback --host only)
  --ephemeral-token         a fresh URL token for this launch only (by default
                            the token is kept in DIR/.web-token, so the URL
                            stays the same across restarts)
  --reconnect-hint TEXT     what the browser's disconnect banner tells the
                            operator to check (default: open the URL the app
                            prints)
  --undo-window-secs S      how long a sent answer can be undone (default 15)
  --on-answer-cmd CMD       run `CMD <id>` after an answer is written
  --on-answer-timeout-secs S  kill the command after S seconds (default 60)
  --on-comment-cmd CMD      run `CMD <id> <comment-id>` after a message is sent
                            without answering (same timeout)
  --on-priority-cmd CMD     run `CMD <priority>` after the operator sets a
                            session's priority (urgent, high, normal, low;
                            the question, session and asker are in the
                            FASTHTML_ASK_* environment; same timeout)
  --no-tui                  run without a terminal surface (prints the URL)
  --graphics MODE           draw page content as pictures in the terminal:
                            auto (default: a pixel protocol the terminal is
                            known to speak, else text), kitty (Unicode
                            placeholders, works in tmux), kitty-direct,
                            sixel, iterm2, unicode (octants), sextant,
                            halfblock, or off (text). Form controls stay
                            interactive text widgets. Default
                            $FASTHTML_ASK_GRAPHICS, else auto.

Media and SVG (add-ons built into this binary unless it was built with
-d:fasthtmlNoSvg / -d:fasthtmlNoAudio / -d:fasthtmlNoVideo):
  <svg> and .svg images     drawn with libresvg, loaded at the first one from
                            $RESVG_LIB_PATH, else libresvg.so / .dylib
  <audio>                   Play / Stop / Open in the terminal; the player is
                            $FASTHTML_ASK_AUDIO_PLAYER (the file appended), else
                            afplay, ffplay, pw-play, paplay or aplay
  <video>                   its poster, length and Play / Stop; the player is
                            $FASTHTML_ASK_VIDEO_PLAYER, else mpv, ffplay, vlc or
                            the host's opener
"""

const ClientUsage = """
Usage: fasthtml-ask client --question ID [--among IDS] [--url URL | --dir DIR]
                           [--graphics MODE]

Shows one question in this terminal, locked to it, beside the running app:
answer it (Send, the undo window and Cancel send, messages, priority, its
referenced files with Ctrl+F) when it is pending; when it is already
answered, the recorded answer and the question read-only; when it was
withdrawn or does not exist, says so. Nothing moves in the app's terminal or
in any browser tab. q (outside a text field) or Ctrl+Q closes it; the app
keeps running.

  --question ID   the question: its id (q-...), its URL, or any part of its id
                  that only it has (e.g. 2230a1); when several questions
                  match, they are listed on stderr and the exit status is 2
  --among IDS     the questions to go through, in this order (separated by
                  commas or blanks): Ctrl+N and Ctrl+P move to the next and
                  previous open one, Send moves on at once, and the pane
                  closes after the last. The neighbours are loaded ahead
  --dir DIR       the app's state directory: its `url` file names the app,
                  and it is read directly (read-only) while the app is away
                  (default $FASTHTML_ASK_DIR, else $XDG_STATE_HOME/fasthtml-ask)
  --url URL       the app's URL with its token (default: DIR/url)
  --graphics MODE as for serve (default $FASTHTML_ASK_GRAPHICS, else auto)
"""

proc fail(msg: string; code = 2) =
  stderr.writeLine "fasthtml-ask: " & msg
  quit(code)

proc parseFloatOpt(name, v: string): float =
  try: result = parseFloat(v)
  except ValueError: fail("--" & name & " needs a number, got " & v)
  if result < 0: fail("--" & name & " must not be negative")

proc validateMain(args: seq[string]) =
  var asJson = false
  var path = ""
  for a in args:
    if a == "--json": asJson = true
    elif a.startsWith("-"): fail("unknown option " & a)
    elif path.len == 0: path = a
    else: fail("validate takes one path")
  if path.len == 0: fail("validate needs a file or directory")
  var report: PortableReport
  try:
    report = validatePath(path)
  except CatchableError as e:
    fail(e.msg)
  if asJson:
    echo $report.toJson
    quit(0)
  for v in report.violations:
    echo v.file & ":" & $v.line & ": " & v.kind & ": " & v.name
  if report.portable:
    echo "portable"
    quit(0)
  quit(1)

proc serveMain(args: seq[string]) =
  var opts = defaultOptions()
  opts.caps = addonCapabilities()
  var p = initOptParser(args, longNoVal = @["no-token", "ephemeral-token", "no-tui", "help"])
  for kind, key, val in p.getopt():
    case kind
    of cmdLongOption, cmdShortOption:
      case key
      of "dir": opts.dir = val
      of "host": opts.host = val
      of "port":
        try: opts.port = parseInt(val)
        except ValueError: fail("--port needs a number")
        if opts.port < 0 or opts.port > 65535: fail("--port must be 0..65535")
      of "public-host": opts.publicHost = val
      of "no-token": opts.noToken = true
      of "ephemeral-token": opts.ephemeralToken = true
      of "reconnect-hint": opts.reconnectHint = val
      of "undo-window-secs": opts.undoWindowSecs = parseFloatOpt(key, val)
      of "on-answer-cmd": opts.onAnswerCmd = val
      of "on-comment-cmd": opts.onCommentCmd = val
      of "on-priority-cmd": opts.onPriorityCmd = val
      of "on-answer-timeout-secs": opts.onAnswerTimeoutSecs = parseFloatOpt(key, val)
      of "no-tui": opts.noTui = true
      of "graphics":
        let (ok, mode) = parseGraphicsMode(val)
        if not ok: fail("--graphics must be one of " & graphicsModeNames() & ", got " & val)
        opts.graphics = mode
      of "help", "h":
        stdout.write Usage
        quit(0)
      else: fail("unknown option --" & key & "\n" & Usage)
    of cmdArgument:
      fail("unexpected argument " & key & "\n" & Usage)
    of cmdEnd: discard
  if opts.dir.len == 0: fail("--dir is empty")
  try:
    runApp(opts)
  except AppError as e:
    fail(e.msg)
  except OSError as e:
    fail("could not start: " & e.msg, 1)

proc clientMain(args: seq[string]) =
  let d = defaultOptions()
  var opts = ClientOptions(dir: d.dir, graphics: d.graphics, caps: addonCapabilities())
  var p = initOptParser(args, longNoVal = @["help"])
  for kind, key, val in p.getopt():
    case kind
    of cmdLongOption, cmdShortOption:
      case key
      of "question", "q", "id": opts.id = val
      of "among":
        for id in val.split({',', ' ', '\n', '\t'}):
          if id.len == 0: continue
          if not isValidId(id): fail("--among takes question ids, got " & id)
          opts.among.add id
      of "dir": opts.dir = val
      of "url": opts.url = val
      of "graphics":
        let (ok, mode) = parseGraphicsMode(val)
        if not ok: fail("--graphics must be one of " & graphicsModeNames() & ", got " & val)
        opts.graphics = mode
      of "help", "h":
        stdout.write ClientUsage
        quit(0)
      else: fail("unknown option --" & key & "\n" & ClientUsage)
    of cmdArgument:
      if opts.id.len == 0: opts.id = key
      else: fail("unexpected argument " & key & "\n" & ClientUsage)
    of cmdEnd: discard
  if opts.id.len == 0: fail("client needs --question <id>\n" & ClientUsage)
  if opts.dir.len == 0 and opts.url.len == 0: fail("--dir is empty")
  try:
    runClientPane(opts)
  except AppError as e:
    fail(e.msg)

when isMainModule:
  var args = commandLineParams()
  if args.len > 0 and args[0] == "client":
    clientMain(args[1 .. ^1])
  elif args.len > 0 and args[0] == "validate":
    validateMain(args[1 .. ^1])
  elif args.len > 0 and args[0] == "serve":
    serveMain(args[1 .. ^1])
  elif args.len > 0 and args[0] in ["--help", "-h", "help"]:
    stdout.write Usage
  else:
    serveMain(args)
