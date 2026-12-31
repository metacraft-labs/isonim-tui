## fasthtml/addons/audio.nim — the audio add-on: `<audio>` played natively
## by clients without a browser engine.
##
## Opt in with `registerAudioAddon(caps)`. Probing reads the file's own
## headers (`media_probe.nim`: WAV and FLAC exactly, Ogg / Opus from the
## last page, MP3 estimated, M4A from `mvhd`). Playing starts the host's
## player without waiting for it: `$FASTHTML_AUDIO_PLAYER` (a command
## line; the file is appended), else `afplay` on macOS, else the first of
## `ffplay -nodisp -autoexit -loglevel quiet`, `pw-play`, `paplay`, `aplay`
## on PATH. Each player is the exact child process it was started as;
## Stop, a question switch and teardown signal that pid and no other
## (`players.nim`).

import ../capabilities
import ./players, ./media_probe

export media_probe.probeMedia, media_probe.parseWav

proc audioPlayerCommand*(): seq[string] =
  ## The player command (without the file), "" when there is none.
  result = commandFromEnv("FASTHTML_AUDIO_PLAYER", "FASTHTML_ASK_AUDIO_PLAYER")
  if result.len > 0: return
  when defined(macosx):
    result = @["afplay"]
  else:
    result = firstOnPath([@["ffplay", "-nodisp", "-autoexit", "-loglevel", "quiet"],
                          @["pw-play"], @["paplay"], @["aplay", "-q"]])

proc newAudioAddon*(): AudioAddon =
  let ps = newPlayerSet()
  AudioAddon(
    name: "audio",
    probe: proc (path: string): MediaInfo = probeMedia(path),
    play: proc (path: string): Playback =
      let cmd = audioPlayerCommand()
      if cmd.len == 0:
        return Playback(path: path, error: "no audio player found (set FASTHTML_AUDIO_PLAYER)")
      ps.start(cmd & @[path], path),
    stop: proc (pid: int): bool = ps.stop(pid),
    running: proc (pid: int): bool = ps.running(pid),
    open: proc (path: string): Playback =
      let cmd = hostOpener()
      if cmd.len == 0: return Playback(path: path, error: "no opener found (xdg-open)")
      ps.start(cmd & @[path], path),
    teardown: proc () = ps.stopAll())

proc registerAudioAddon*(caps: var FastHtmlCapabilities) =
  ## Play `<audio>` natively (probe, Play / Stop / Open).
  caps.audio = newAudioAddon()
