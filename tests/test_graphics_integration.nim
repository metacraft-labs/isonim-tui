## test_graphics_integration.nim — verifies IsoNim-TUI graphics integration:
##   * ImageWidget viewport slicing/cropping + content-hash caching
##   * Modal occlusion hide/restore contract
##   * Compositor DEC ?2026 synchronized output atomic framing
##   * PosixDriver DEC ?2026 sync flush & DEC ?1004 FocusOut animation throttle
##   * `--diagnose-graphics` diagnostic helper
##   * 7-tier `newImageWidgetForCaps` when compiled against upgraded nim-termctl
##
## The PosixDriver test runs on a real pty, and its master is read
## continuously while the driver runs (`PtyMasterDrain`), as a terminal
## emulator would: on macOS `stop()` restores termios with
## `tcsetattr(TCSAFLUSH)`, which waits until everything written to the
## slave has been read from the master, so a test that never read the
## master hung in `stop()`. A `PhaseWatchdog` fails the test, naming the
## phase, if any phase blocks. See `pty_test_support.nim`.

import std/[strutils, unittest]
import isonim_tui

when not defined(windows):
  import std/[os, posix, times]
  import nim_pty
  import ./pty_test_support

proc makeTwoBandRgba(w, h: int): seq[byte] =
  result = newSeq[byte](w * h * 4)
  for y in 0 ..< h:
    for x in 0 ..< w:
      let p = (y * w + x) * 4
      if y < h div 2:
        result[p] = 255'u8; result[p + 1] = 0'u8; result[p + 2] = 0'u8
      else:
        result[p] = 0'u8; result[p + 1] = 255'u8; result[p + 2] = 0'u8
      result[p + 3] = 255'u8

suite "IsoNim-TUI Graphics Integration":

  test "ImageWidget viewport slicing crops RGBA and hits content-hash cache":
    let h = newTerminalTestHarness(40, 10)
    setSupportOverride(ImageProtocols(kitty: false, iterm2: false, sixel: true))
    defer:
      clearSupportOverride()
      h.dispose()

    let src = Image(bytes: makeTwoBandRgba(16, 24), format: sfRgba,
                    width: 16, height: 24, preferredFormat: ifAuto)
    var img: ImageWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      img = newImageWidget(r, src, widthCells = 4, heightCells = 2)
      r.appendChild(root, img.node)
      root)

    check img.protocol == ipSixel
    check img.emittedBytes.contains("\"1;1;16;24")

    # Crop to bottom 50% (y=12, h=12)
    img.setViewportCrop(ImageViewportCrop(x: 0, y: 12, width: 16, height: 12))
    check img.emittedBytes.contains("\"1;1;16;12")
    let hitsBefore = img.cacheHits

    # Repeating identical crop hits the 0ms cache
    img.setViewportCrop(ImageViewportCrop(x: 0, y: 12, width: 16, height: 12))
    check img.cacheHits == hitsBefore + 1

    # Out-of-viewport crop (100% scrolled past) emits empty bytes
    img.setViewportCrop(ImageViewportCrop(x: 0, y: 40, width: 16, height: 12))
    check img.emittedBytes.len == 0

  test "Modal occlusion suspends cursor-anchored image and restores cleanly":
    let h = newTerminalTestHarness(40, 10)
    setSupportOverride(ImageProtocols(kitty: false, iterm2: false, sixel: true))
    defer:
      clearSupportOverride()
      h.dispose()

    let src = Image(bytes: makeTwoBandRgba(8, 12), format: sfRgba,
                    width: 8, height: 12, preferredFormat: ifAuto)
    var img: ImageWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      img = newImageWidget(r, src, widthCells = 2, heightCells = 1)
      r.appendChild(root, img.node)
      root)
    let before = img.emittedBytes
    check before.len > 0

    img.setOccluded(true)
    check img.emittedBytes.len == 0

    img.setOccluded(false)
    check img.emittedBytes == before

  test "Compositor wraps dirty frames in balanced DEC ?2026 when enabled":
    let h = newTerminalTestHarness(20, 4)
    defer: h.dispose()
    h.compositor.enableSyncOutput(true)
    var lbl: TerminalNode
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      lbl = r.createTextNode("Hello Sync")
      r.appendChild(root, lbl)
      root)

    let firstBytes = h.bytesEmitted()
    check firstBytes.contains("\x1b[?2026h")
    check firstBytes.endsWith("\x1b[?2026l")

    # Idle repaint emits zero bytes (no redundant ?2026 markers)
    h.clearBytesEmitted()
    h.flush()
    check h.bytesEmitted().len == 0

    # Dirty update wraps incremental diff in balanced ?2026 markers
    h.renderer.setTextContent(lbl, "Updated!")
    h.flush()
    let delta = h.bytesEmitted()
    check delta.startsWith("\x1b[?2026h")
    check delta.endsWith("\x1b[?2026l")

  test "--diagnose-graphics CLI helper handles flag and returns diagnostic report":
    let skipped = handleDiagnoseGraphicsFlag(@["--help"], runProbe = false)
    check not skipped.handled
    let handled = handleDiagnoseGraphicsFlag(@["--diagnose-graphics"], runProbe = false)
    check handled.handled
    check handled.output.contains("IsoNim-TUI Graphics Capabilities")

  when not defined(windows):
    test "PosixDriver DEC ?2026 sync flush & DEC ?1004 FocusOut animation throttle on real PTY":
      var wd = startPhaseWatchdog("test_graphics_integration",
                                  initDuration(seconds = 20), "openPty")
      defer: stopPhaseWatchdog(wd)

      # Allocate a real pty pair and read its master the way a terminal
      # emulator does for as long as the driver runs. The `defer`s run in
      # reverse order, so the drain is stopped only after `d.stop()` has
      # returned: on macOS `stop()` needs the master read to get past its
      # termios restore.
      var (master, slave) = openPty()
      var drain = startMasterDrain(master.fd)
      defer: stopMasterDrain(drain)

      wd.phase("newPosixDriver + start")
      let d = newPosixDriver(40, 10, inputFd = slave.fd, outputFd = slave.fd,
                             enableMouse = false, enablePaste = false,
                             enableAlt = false, enableFocus = true,
                             syncOutput = true)
      d.configureFocusThrottle(muxDepth = 1, cursorAnchored = true)
      d.start()
      # Idempotent; covers an early exit. The normal path stops below.
      defer: d.stop()

      wd.phase("sync-wrapped flush")
      check not d.shouldPauseAnimations()
      d.writeRaw("FRAME1")
      d.flushPending()
      check d.bytesEmitted.contains("\x1b[?2026hFRAME1\x1b[?2026l")
      # The frame must reach the terminal (the master), not only the
      # driver's mirror of what it wrote.
      check drain.waitForOutput("\x1b[?2026hFRAME1\x1b[?2026l",
                                initDuration(seconds = 5))

      # Deliver FocusOut (`\x1b[O`) over real PTY master
      wd.phase("FocusOut -> blur")
      let focusOut = "\x1b[O"
      discard posix.write(master.fd, unsafeAddr focusOut[0], focusOut.len)
      var sawBlur = false
      for _ in 0 ..< 40:
        for ev in d.readEvents():
          if ev.kind == ekBlur:
            sawBlur = true
        if sawBlur: break
        sleep(10)
      check sawBlur
      check not d.focused
      check d.shouldPauseAnimations()

      # Deliver FocusIn (`\x1b[I`) -> resumes smoothly!
      wd.phase("FocusIn -> focus")
      let focusIn = "\x1b[I"
      discard posix.write(master.fd, unsafeAddr focusIn[0], focusIn.len)
      var sawFocus = false
      for _ in 0 ..< 40:
        for ev in d.readEvents():
          if ev.kind == ekFocus:
            sawFocus = true
        if sawFocus: break
        sleep(10)
      check sawFocus
      check d.focused
      check not d.shouldPauseAnimations()

      wd.phase("stop")
      d.stop()

  when declared(TerminalCaps):
    test "Upgraded 7-tier TerminalCaps integration: KittyPlaceholder, SixelNative, Octant":
      let h = newTerminalTestHarness(40, 10)
      defer: h.dispose()
      let src = Image(bytes: makeTwoBandRgba(16, 16), format: sfRgba,
                      width: 16, height: 16, preferredFormat: ifAuto)

      # Tier 1: KittyPlaceholder emits U=1 + U+10EEEE and is exempt from modal occlusion
      var capsK = TerminalCaps(tier: gtKittyPlaceholder, isTty: true,
                               kittyPlaceholders: true, cellPxW: 8, cellPxH: 16)
      var wK: ImageWidget
      h.mount(proc(r: TerminalRenderer): TerminalNode =
        let root = r.createElement("div")
        wK = newImageWidgetForCaps(r, src, capsK, widthCells = 2, heightCells = 1)
        r.appendChild(root, wK.node)
        root)
      check wK.emittedBytes.contains("U=1")
      check wK.emittedBytes.contains("\xF4\x8E\xBB\xAE")
      let kBefore = wK.emittedBytes
      wK.setOccluded(true)
      check wK.emittedBytes == kBefore  # Tier 1 z=-1 exempt from suspension!

      # Tier 3: SixelNative emits P1=9 square-pixel header
      var capsS = TerminalCaps(tier: gtSixelNative, isTty: true,
                               sixelConfirmed: true, cellPxW: 8, cellPxH: 16,
                               sixelCellPxW: 8, sixelCellPxH: 16)
      var wS: ImageWidget
      h.mount(proc(r: TerminalRenderer): TerminalNode =
        let root = r.createElement("div")
        wS = newImageWidgetForCaps(r, src, capsS, widthCells = 2, heightCells = 1)
        r.appendChild(root, wS.node)
        root)
      check wS.emittedBytes.contains("\x1bP9;0q")

      # Tier 5: Unicode 16.0 Octants
      var capsO = TerminalCaps(tier: gtUnicodeOctant, isTty: true,
                               supportsOctants: true, trueColor: true,
                               cellPxW: 8, cellPxH: 16)
      var wO: ImageWidget
      h.mount(proc(r: TerminalRenderer): TerminalNode =
        let root = r.createElement("div")
        wO = newImageWidgetForCaps(r, src, capsO, widthCells = 2, heightCells = 1)
        r.appendChild(root, wO.node)
        root)
      check wO.emittedBytes.contains("\x1b[38;2;")
