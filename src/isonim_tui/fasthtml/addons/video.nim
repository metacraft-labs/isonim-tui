## fasthtml/addons/video.nim — the video add-on: `<video>` for clients
## without a browser engine — its format and length, its poster as a
## picture, and playback in an external player.
##
## Opt in with `registerVideoAddon(caps)` — after the SVG add-on when an
## SVG poster should be drawn (the poster uses the rasterizer registered at
## that moment). Playing starts `$FASTHTML_VIDEO_PLAYER` (a command
## line; the file is appended), else the first of `mpv`, `ffplay -autoexit
## -loglevel quiet`, `vlc` on PATH, else the host's opener (`open` on
## macOS, `xdg-open`). Players are exact child processes, stopped by pid
## (`players.nim`).

import std/[os, strutils, options]
import ../capabilities
import ../rich_html/png
import ./players, ./media_probe

proc videoPlayerCommand*(): seq[string] =
  result = commandFromEnv("FASTHTML_VIDEO_PLAYER", "FASTHTML_ASK_VIDEO_PLAYER")
  if result.len > 0: return
  result = firstOnPath([@["mpv", "--really-quiet"], @["ffplay", "-autoexit", "-loglevel", "quiet"],
                        @["vlc", "--play-and-exit"]])
  if result.len == 0: result = hostOpener()

proc posterImage*(path: string; maxW, maxH: int; svg: SvgRasterizer = nil): SvgRaster =
  ## The poster at `path`: a PNG, or an SVG through `svg`.
  if not fileExists(path): return svgError("no poster file: " & extractFilename(path))
  let lower = path.toLowerAscii
  try:
    if lower.endsWith(".svg"):
      if svg == nil: return svgError("svg add-on not enabled")
      return svg(readFile(path), maxW, maxH)
    if getFileSize(path) > 16_000_000: return svgError("poster larger than 16 MB")
    let d = decodePng(readFile(path))
    var bytes = newSeq[byte](d.rgba.len)
    for i, b in d.rgba: bytes[i] = byte(b)
    SvgRaster(image: some(initRgbaImage(d.width, d.height, bytes)))
  except CatchableError as e:
    svgError("poster unreadable: " & e.msg)

proc newVideoAddon*(svg: SvgRasterizer = nil): VideoAddon =
  let ps = newPlayerSet()
  VideoAddon(
    name: "video",
    probe: proc (path: string): MediaInfo = probeMedia(path),
    poster: proc (path: string; maxW, maxH: int): SvgRaster = posterImage(path, maxW, maxH, svg),
    play: proc (path: string): Playback =
      let cmd = videoPlayerCommand()
      if cmd.len == 0:
        return Playback(path: path, error: "no video player found (set FASTHTML_VIDEO_PLAYER)")
      ps.start(cmd & @[path], path),
    stop: proc (pid: int): bool = ps.stop(pid),
    running: proc (pid: int): bool = ps.running(pid),
    teardown: proc () = ps.stopAll())

proc registerVideoAddon*(caps: var FastHtmlCapabilities) =
  ## `<video>` natively: metadata, poster, Play in an external player.
  caps.video = newVideoAddon(caps.svg)
