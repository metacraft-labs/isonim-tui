## Fixtures for the FHA-AREQ24 suites: real media files, written byte by
## byte — a PCM WAV of a sine tone, an MP4 box tree (`ftyp`, `moov` with
## `mvhd` and a video `tkhd`), a PNG poster — and a page with `<audio>`,
## `<video>`, an inline SVG chart and an `<img>` of an `.svg` file.

import std/[os, math, json, strutils]
import isonim_tui/fasthtml/rich_html/png

proc le16(v: int): string = $chr(v and 0xff) & $chr((v shr 8) and 0xff)
proc le32(v: int): string = le16(v and 0xffff) & le16((v shr 16) and 0xffff)
proc be32(v: int): string =
  $chr((v shr 24) and 0xff) & $chr((v shr 16) and 0xff) & $chr((v shr 8) and 0xff) & $chr(v and 0xff)

proc tinyWav*(secs = 0.5; rate = 8000; freq = 440.0): string =
  ## A mono 16-bit PCM WAV of a sine tone, `secs` long.
  let n = int(secs * float(rate))
  var data = newStringOfCap(n * 2)
  for i in 0 ..< n:
    let v = int(round(sin(2 * PI * freq * float(i) / float(rate)) * 12000))
    data.add le16(v and 0xffff)
  result = "RIFF" & le32(36 + data.len) & "WAVE" &
           "fmt " & le32(16) & le16(1) & le16(1) & le32(rate) & le32(rate * 2) & le16(2) & le16(16) &
           "data" & le32(data.len) & data

proc box(kind, body: string): string = be32(8 + body.len) & kind & body

proc tinyMp4*(secs = 2.5; width = 320; height = 180): string =
  ## An MP4 box tree a probe reads: `ftyp`, then `moov` with `mvhd`
  ## (timescale 1000) and one video track's `tkhd` (16.16 width / height).
  var mvhd = "\0\0\0\0" & be32(0) & be32(0) & be32(1000) & be32(int(secs * 1000))
  mvhd.add be32(0x00010000) & "\x01\x00" & repeat('\0', 10)
  mvhd.add repeat('\0', 36) & repeat('\0', 24) & be32(2)
  var tkhd = "\0\0\0\x03" & be32(0) & be32(0) & be32(1) & be32(0) & be32(int(secs * 1000))
  tkhd.add repeat('\0', 8) & "\0\0\0\0" & "\0\0\0\0" & repeat('\0', 36)
  tkhd.add be32(width shl 16) & be32(height shl 16)
  box("ftyp", "isom" & be32(512) & "isomiso2mp41") &
    box("moov", box("mvhd", mvhd) & box("trak", box("tkhd", tkhd)))

proc posterPng*(w = 64; h = 36): string =
  ## A PNG poster: left half pure blue, right half pure yellow.
  var px = newSeq[uint8](w * h * 4)
  for y in 0 ..< h:
    for x in 0 ..< w:
      let i = (y * w + x) * 4
      if x < w div 2: (px[i] = 0; px[i+1] = 0; px[i+2] = 255)
      else: (px[i] = 255; px[i+1] = 255; px[i+2] = 0)
      px[i+3] = 255
  encodePng(w, h, px)

const
  ChartSvg* = """<svg xmlns="http://www.w3.org/2000/svg" width="240" height="120" viewBox="0 0 240 120" role="img" aria-label="Error budget">
<title>Error budget</title>
<rect x="0" y="0" width="240" height="120" fill="#ffffff"/>
<rect x="20" y="40" width="40" height="70" fill="#ff0000"/>
<path d="M 80 110 L 120 30 L 160 110 Z" fill="#00ff00"/>
<circle cx="200" cy="70" r="28" fill="#0000ff"/>
<text x="10" y="22" font-size="16" fill="#000000">budget</text>
</svg>"""

  ## The page: a WAV, an MP4 with a PNG poster, the inline chart, and an
  ## `<img>` of `chart.svg` (the same drawing as a file).
  MediaPage* = """<!doctype html>
<html><head><meta charset="utf-8"><title>Release review</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body>
<h1>Release review</h1>
<p>Listen to the alert, watch the demo, look at the budget.</p>
<audio controls preload="metadata" title="Greeting"><source src="greeting.wav" type="audio/wav"></audio>
<video controls width="320" height="180" poster="poster.png" playsinline muted><source src="demo.mp4" type="video/mp4"></video>
""" & ChartSvg & """
<p><img src="chart.svg" alt="Budget file"></p>
<form class="ah-stack">
  <label><input type="radio" name="ship" value="yes"> Ship</label>
  <label><input type="radio" name="ship" value="no"> Hold</label>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""

proc writeMediaFiles*(dir: string) =
  ## The page's files, into a question directory.
  writeFile(dir / "greeting.wav", tinyWav())
  writeFile(dir / "demo.mp4", tinyMp4())
  writeFile(dir / "poster.png", posterPng())
  writeFile(dir / "chart.svg", ChartSvg)

proc addMediaQuestion*(stateDir, id, title: string; html = MediaPage): string =
  ## `queue/<id>/` with the media page and its files.
  result = stateDir / "queue" / id
  createDir(result)
  writeFile(result / "request.json", $(%*{"id": id, "title": title, "type": "custom_form",
    "created_at": "2026-12-18T09:00:00Z", "asker": "host-a:window-1", "manager": "manager-x",
    "ah_session_id": "session-123", "html_entry": "index.html"}))
  writeFile(result / "index.html", html)
  writeMediaFiles(result)
