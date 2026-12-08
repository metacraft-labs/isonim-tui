## test_log_viewer_log_source
##
## The log viewer example's ViewModel gets its lines from its injected
## source (`LogSource`), not from the disk: with a stand-in source the
## painted log shows the stand-in's lines and the cursor says every line
## was streamed; the default source is the bundled `sample.log`, as before.
##
## MOCK POLICY (workspace rule: every mock justified in the header). The
## log source is replaced by the example's own stand-in
## (`standInLogSource`), the seam the ViewModel is written against, so the
## test chooses the lines; everything else is the real headless stack
## (`TerminalTestHarness`, renderer, compositor, cell grid).

import std/[strutils, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/log_viewer/log_viewer

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

suite "log viewer: the ViewModel reads through its log source":

  test "a stand-in's lines are painted and streamed":
    let lines = @["INFO  stand-in first line", "ERROR stand-in second line"]
    let h = newTerminalTestHarness(80, 20)
    let vm = mountLogViewer(h, standInLogSource(lines))
    h.flush()
    check vm.lines.val == lines
    check vm.cursor.val == 2
    let screen = screenText(h)
    check "stand-in first line" in screen
    check "stand-in second line" in screen
    h.dispose()

  test "an empty source shows an empty log":
    let vm = newLogViewerVM(standInLogSource(@[]))
    check vm.lines.val.len == 0
    check vm.cursor.val == 0

  test "the default source is the bundled sample":
    let vm = newLogViewerVM()
    check vm.lines.val == readSampleLines()
    check vm.lines.val.len > 0
