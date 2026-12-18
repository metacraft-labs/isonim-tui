## fasthtml/addons/media_probe.nim — format and duration from a media
## file's own headers (shared by the audio and video add-ons). Reads at
## most the first and last 4 MiB of a file; never decodes audio or video.
##
## - WAV (RIFF `fmt ` + `data`): format, rate, channels, bits, exact duration.
## - FLAC (`STREAMINFO`): rate, channels, bits, exact duration.
## - Ogg (Vorbis / Opus): rate, channels, duration from the last page's
##   granule position.
## - MP3 (MPEG audio, optional ID3v2): rate, channels; duration estimated
##   from the first frame's bitrate.
## - MP4 / M4A / MOV (`ftyp`, `mvhd`): duration; WebM / Matroska: format.

import std/[os, strutils]
import ../capabilities

const ProbeWindow = 4 * 1024 * 1024

proc u16le(s: string; i: int): int = ord(s[i]) or (ord(s[i+1]) shl 8)
proc u32le(s: string; i: int): int64 =
  int64(ord(s[i])) or (int64(ord(s[i+1])) shl 8) or (int64(ord(s[i+2])) shl 16) or
    (int64(ord(s[i+3])) shl 24)
proc u32be(s: string; i: int): int64 =
  (int64(ord(s[i])) shl 24) or (int64(ord(s[i+1])) shl 16) or (int64(ord(s[i+2])) shl 8) or
    int64(ord(s[i+3]))
proc u64be(s: string; i: int): int64 = (u32be(s, i) shl 32) or u32be(s, i + 4)
proc u64le(s: string; i: int): int64 = u32le(s, i) or (u32le(s, i + 4) shl 32)

proc readHead(path: string; n: int): string =
  var f = open(path, fmRead)
  defer: f.close()
  result = newString(n)
  let got = if n > 0: f.readBuffer(addr result[0], n) else: 0
  result.setLen(got)

proc readTail(path: string; n: int): string =
  var f = open(path, fmRead)
  defer: f.close()
  let size = f.getFileSize
  let start = max(0'i64, size - n)
  f.setFilePos(start)
  result = newString(int(size - start))
  if result.len > 0:
    result.setLen(f.readBuffer(addr result[0], result.len))

proc parseWav*(head: string; fileSize: int64): MediaInfo =
  ## A RIFF/WAVE header. `head` holds at least the chunks before `data`.
  result.format = "wav"
  result.durationSecs = -1
  if head.len < 12 or head[0 .. 3] != "RIFF" or head[8 .. 11] != "WAVE":
    result.error = "not a RIFF/WAVE file"
    return
  var i = 12
  var byteRate = 0'i64
  while i + 8 <= head.len:
    let id = head[i ..< i + 4]
    let size = u32le(head, i + 4)
    let body = i + 8
    if id == "fmt " and body + 16 <= head.len:
      result.channels = u16le(head, body + 2)
      result.sampleRate = int(u32le(head, body + 4))
      byteRate = u32le(head, body + 8)
      result.bitsPerSample = u16le(head, body + 14)
    elif id == "data":
      var dataSize = size
      if dataSize == 0xFFFFFFFF'i64 or body + dataSize > fileSize: dataSize = fileSize - body
      if byteRate > 0: result.durationSecs = float(dataSize) / float(byteRate)
      return
    i = body + int(size) + int(size and 1)
  if byteRate == 0: result.error = "WAV without a fmt chunk"

proc parseFlac(head: string): MediaInfo =
  result.format = "flac"
  result.durationSecs = -1
  # "fLaC", then the STREAMINFO block (header 4 bytes, body 34).
  if head.len < 8 + 18: return
  let b = 8
  let rate = (ord(head[b + 10]) shl 12) or (ord(head[b + 11]) shl 4) or (ord(head[b + 12]) shr 4)
  result.sampleRate = rate
  result.channels = ((ord(head[b + 12]) shr 1) and 7) + 1
  result.bitsPerSample = (((ord(head[b + 12]) and 1) shl 4) or (ord(head[b + 13]) shr 4)) + 1
  let total = (int64(ord(head[b + 13]) and 0x0f) shl 32) or u32be(head, b + 14)
  if rate > 0 and total > 0: result.durationSecs = float(total) / float(rate)

proc parseOgg(path, head: string): MediaInfo =
  result.durationSecs = -1
  var rate = 0
  var preSkip = 0
  let opus = head.find("OpusHead")
  let vorbis = head.find("\x01vorbis")
  if opus >= 0 and opus + 12 <= head.len:
    result.format = "opus"
    result.channels = ord(head[opus + 9])
    preSkip = u16le(head, opus + 10)
    rate = 48000
    result.sampleRate = int(u32le(head, opus + 12))
  elif vorbis >= 0 and vorbis + 16 <= head.len:
    result.format = "ogg"
    result.channels = ord(head[vorbis + 11])
    rate = int(u32le(head, vorbis + 12))
    result.sampleRate = rate
  else:
    result.format = "ogg"
    return
  let tail = readTail(path, 65536)
  let last = tail.rfind("OggS")
  if last >= 0 and last + 14 <= tail.len and rate > 0:
    let granule = u64le(tail, last + 6)
    if granule > 0: result.durationSecs = float(granule - preSkip) / float(rate)

const
  Mp3Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
  Mp3Rates = [44100, 48000, 32000, 0]

proc parseMp3(head: string; fileSize: int64): MediaInfo =
  result.format = "mp3"
  result.durationSecs = -1
  var i = 0
  if head.len >= 10 and head.startsWith("ID3"):
    let tagSize = (ord(head[6]) shl 21) or (ord(head[7]) shl 14) or (ord(head[8]) shl 7) or ord(head[9])
    i = 10 + tagSize
  let start = i
  while i + 4 <= head.len:
    if ord(head[i]) == 0xFF and (ord(head[i + 1]) and 0xE0) == 0xE0:
      let version = (ord(head[i + 1]) shr 3) and 3       # 3 = MPEG-1
      let layer = (ord(head[i + 1]) shr 1) and 3         # 1 = Layer III
      let br = Mp3Bitrates[(ord(head[i + 2]) shr 4) and 15]
      let rate = Mp3Rates[(ord(head[i + 2]) shr 2) and 3]
      if version == 3 and layer == 1 and br > 0 and rate > 0:
        result.sampleRate = rate
        result.channels = if ((ord(head[i + 3]) shr 6) and 3) == 3: 1 else: 2
        result.durationSecs = float(fileSize - start) * 8 / float(br * 1000)
        return
    inc i
    if i - start > 65536: return

proc parseMp4(path, head: string; fileSize: int64): MediaInfo =
  let brand = if head.len >= 12: head[8 .. 11] else: ""
  result.format =
    if brand.startsWith("M4A") or brand.startsWith("M4B"): "m4a"
    elif brand.startsWith("qt"): "mov"
    else: "mp4"
  result.durationSecs = -1
  var hay = head
  if fileSize > head.len: hay.add readTail(path, ProbeWindow)
  let m = hay.find("mvhd")
  if m < 0 or m + 32 > hay.len: return
  let v = ord(hay[m + 4])
  let (scale, dur) =
    if v == 1: (u32be(hay, m + 4 + 4 + 16), u64be(hay, m + 4 + 4 + 20))
    else: (u32be(hay, m + 4 + 4 + 8), u32be(hay, m + 4 + 4 + 12))
  if scale > 0 and dur > 0: result.durationSecs = float(dur) / float(scale)
  # The first video track's size (`tkhd` width / height, 16.16 fixed).
  var t = hay.find("tkhd")
  while t >= 0 and t + 4 + 84 <= hay.len:
    let tv = ord(hay[t + 4])
    let off = t + 4 + (if tv == 1: 88 else: 76)
    if off + 8 <= hay.len:
      let w = int(u32be(hay, off) shr 16)
      let h = int(u32be(hay, off + 4) shr 16)
      if w > 0 and h > 0:
        result.width = w
        result.height = h
        return
    t = hay.find("tkhd", t + 4)

proc probeMedia*(path: string): MediaInfo =
  ## What the file's headers say; `error` when it cannot be read.
  result.durationSecs = -1
  if not fileExists(path):
    result.error = "no such file: " & extractFilename(path)
    return
  var head, fileSizeErr = ""
  var size = 0'i64
  try:
    size = getFileSize(path)
    head = readHead(path, int(min(size, ProbeWindow.int64)))
  except IOError, OSError:
    fileSizeErr = getCurrentExceptionMsg()
  if fileSizeErr.len > 0:
    result.error = fileSizeErr
    return
  let ext = splitFile(path).ext.toLowerAscii.strip(chars = {'.'})
  if head.startsWith("RIFF") and head.len >= 12 and head[8 .. 11] == "WAVE": return parseWav(head, size)
  if head.startsWith("fLaC"): return parseFlac(head)
  if head.startsWith("OggS"): return parseOgg(path, head)
  if head.len >= 8 and head[4 .. 7] == "ftyp": return parseMp4(path, head, size)
  if head.startsWith("\x1A\x45\xDF\xA3"):
    result.format = if ext == "mkv": "mkv" else: "webm"
    return
  if head.startsWith("ID3") or (head.len >= 2 and ord(head[0]) == 0xFF and (ord(head[1]) and 0xE0) == 0xE0):
    return parseMp3(head, size)
  result.format = ext
