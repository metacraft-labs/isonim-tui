## fasthtml/capabilities.nim — the add-on boundary of the FastHTML runtime.
##
## Audio playback, video playback and SVG rasterization are add-ons: a
## client app opts in to each by importing its module under
## `fasthtml/addons/` and calling its `register…Addon(caps)`. This module
## is what the core runtime knows of them — handler types and the
## `FastHtmlCapabilities` record that carries them, each handler `nil`
## until registered — and nothing else: it imports no add-on, links no
## library and starts no process, so a client that registers none compiles
## none of that code (`tests/test_fasthtml_minimal_no_addons.nim`).
##
## With a handler `nil` the core still parses and validates `<audio>`,
## `<video>` and `<svg>` and shows a fallback card in their place
## (`audioFallbackText`, `videoFallbackText`, `svgFallbackText`).

import std/options
import ./rich_html/raster

export raster.RgbaImage, raster.initRgbaImage, raster.pixelAt, raster.alphaAt, options

type
  SvgRaster* = object
    ## One rasterization: `image` is straight-alpha RGBA8888, or none with
    ## the reason in `error`.
    image*: Option[RgbaImage]
    error*: string

  SvgRasterizer* = proc (svg: string; maxW, maxH: int): SvgRaster {.closure.}
    ## SVG source text → a picture at most `maxW` × `maxH` pixels, keeping
    ## its aspect ratio. Refuses (`error`) what FastHTML forbids in SVG.

  MediaKind* = enum
    mkAudio = "audio"
    mkVideo = "video"

  MediaInfo* = object
    ## What a probe of a media file found. Unknown numbers are 0 (or < 0
    ## for the duration).
    format*: string          ## "wav", "mp3", "ogg", "opus", "flac", "m4a", "mp4", "webm", … ("" unknown)
    durationSecs*: float     ## < 0 when unknown
    sampleRate*: int
    channels*: int
    bitsPerSample*: int
    width*, height*: int     ## video frame size, when known
    error*: string           ## the file could not be read

  Playback* = object
    ## A player started for one file: the exact child process it runs as.
    pid*: int                ## 0 when nothing was started
    path*: string
    command*: string         ## what was run (for messages and tests)
    error*: string           ## why nothing was started

  AudioAddon* = ref object
    ## Native audio for clients without a browser engine.
    name*: string
    probe*: proc (path: string): MediaInfo {.closure.}
    play*: proc (path: string): Playback {.closure.}
      ## Start the player on `path` without waiting for it.
    stop*: proc (pid: int): bool {.closure.}
      ## Stop the player started as `pid` (that process only); false when
      ## it was not one of this add-on's players or had already ended.
    running*: proc (pid: int): bool {.closure.}
      ## The player `pid` is still playing (reaps it once it has ended).
    open*: proc (path: string): Playback {.closure.}
      ## Hand `path` to the host's opener.
    teardown*: proc () {.closure.}
      ## Stop every player this add-on started.

  VideoAddon* = ref object
    ## Video for clients without a browser engine: metadata, the poster,
    ## and playback in an external player.
    name*: string
    probe*: proc (path: string): MediaInfo {.closure.}
    poster*: proc (path: string; maxW, maxH: int): SvgRaster {.closure.}
      ## The poster image at `path` (PNG, or SVG through the SVG add-on
      ## when one is registered) as a picture.
    play*: proc (path: string): Playback {.closure.}
    stop*: proc (pid: int): bool {.closure.}
    running*: proc (pid: int): bool {.closure.}
    teardown*: proc () {.closure.}

  FastHtmlCapabilities* = object
    ## The add-ons a client registered. Every handler defaults to `nil`.
    svg*: SvgRasterizer
    audio*: AudioAddon
    video*: VideoAddon

  MediaRef* = object
    ## An `<audio>` or `<video>` element of a page, as the surfaces need it.
    kind*: MediaKind
    src*: string             ## the first source (the element's `src`, else its first `<source src>`)
    sources*: seq[string]    ## every source, in order
    mime*: string            ## the `type` of the chosen `<source>`, when given
    poster*: string          ## `<video poster>`
    label*: string           ## `title`, else the source's file name, else the kind
    controls*, autoplay*, loop*, muted*: bool
    width*, height*: int

const
  MaxSvgBytes* = 1024 * 1024        ## FastHTML Standard §5: larger SVG is refused
  MaxSvgPixels* = 2048              ## each side of a rasterized SVG is clamped to this
  MaxPageDrawnBytes* = 256 * 1024 * 1024
    ## The pixels the add-ons may draw for one page, as its pictures may have.
  MinDrawnBytes* = 256 * 1024
    ## What one drawing counts at least: a page has a thousand of them.
  OverPageLimit* = "left out, over the page's limit"
    ## The `error` of a picture an add-on is not asked for any more.

proc hasSvg*(c: FastHtmlCapabilities): bool {.inline.} = c.svg != nil
proc hasAudio*(c: FastHtmlCapabilities): bool {.inline.} = c.audio != nil
proc hasVideo*(c: FastHtmlCapabilities): bool {.inline.} = c.video != nil

proc enabledAddons*(c: FastHtmlCapabilities): seq[string] =
  ## The registered add-ons by name ("svg", "audio", "video").
  if c.svg != nil: result.add "svg"
  if c.audio != nil: result.add "audio"
  if c.video != nil: result.add "video"

proc audioFallbackText*(label: string): string =
  "[Audio: " & label & " — audio add-on not enabled]"

proc videoFallbackText*(label: string): string =
  "[Video: " & label & " — open in WebUI]"

proc svgFallbackText*(label: string): string =
  "[SVG: " & label & " — svg add-on not enabled]"

proc svgError*(msg: string): SvgRaster = SvgRaster(image: none(RgbaImage), error: msg)

proc forOnePage*(c: FastHtmlCapabilities; bytes = MaxPageDrawnBytes): FastHtmlCapabilities =
  ## `c` for building one page: its SVG pictures and video posters share
  ## `bytes`. What one takes is known once it is drawn, so the first that does
  ## not fit is drawn as well and no other after it; both give `OverPageLimit`.
  result = c
  var left = bytes
  proc counted(draw: proc (): SvgRaster): SvgRaster =
    if left < 0: return svgError(OverPageLimit)
    result = draw()
    left -= max(MinDrawnBytes, if result.image.isSome: result.image.get.pixels.len else: 0)
    if left < 0: result = svgError(OverPageLimit)
  if c.svg != nil:
    result.svg = proc (svg: string; maxW, maxH: int): SvgRaster =
      counted(proc (): SvgRaster = c.svg(svg, maxW, maxH))
  if c.video != nil and c.video.poster != nil:
    result.video = VideoAddon()
    result.video[] = c.video[]
    result.video.poster = proc (path: string; maxW, maxH: int): SvgRaster =
      counted(proc (): SvgRaster = c.video.poster(path, maxW, maxH))

proc formatDuration*(secs: float): string =
  ## `m:ss.t` (`h:mm:ss` from an hour); "" when unknown.
  if secs < 0: return ""
  let tenths = int(secs * 10 + 0.5)
  let s = tenths div 10
  if s >= 3600:
    let h = s div 3600
    let m = (s mod 3600) div 60
    return $h & ":" & (if m < 10: "0" else: "") & $m & ":" &
           (if s mod 60 < 10: "0" else: "") & $(s mod 60)
  $(s div 60) & ":" & (if s mod 60 < 10: "0" else: "") & $(s mod 60) & "." & $(tenths mod 10)

proc describe*(info: MediaInfo): string =
  ## "WAV · 0:01.5 · 8000 Hz mono", the parts that are known.
  var parts: seq[string] = @[]
  if info.format.len > 0:
    var f = info.format
    for i in 0 ..< f.len:
      if f[i] in {'a'..'z'}: f[i] = chr(ord(f[i]) - 32)
    parts.add f
  let d = formatDuration(info.durationSecs)
  if d.len > 0: parts.add d
  if info.sampleRate > 0:
    parts.add $info.sampleRate & " Hz" &
      (if info.channels == 1: " mono" elif info.channels == 2: " stereo"
       elif info.channels > 2: " " & $info.channels & " ch" else: "")
  if info.width > 0 and info.height > 0: parts.add $info.width & "×" & $info.height
  for i, p in parts:
    if i > 0: result.add " · "
    result.add p
