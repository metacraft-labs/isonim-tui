## test_log_viewer_reactive
##
## The log viewer example follows its log: lines that arrive after the
## screen is mounted are painted at the bottom of the log, in order, as the
## clock reaches each one, and the count of received lines follows. Once
## the ViewModel is disposed its stream is cancelled, and no later line
## reaches it or the screen.
##
## MOCK POLICY (workspace rule: every mock justified in the header). The
## log source is replaced by the example's own stand-in
## (`standInLogSource`), the seam the ViewModel is written against, so the
## test chooses the lines and when they arrive. Time is a
## `FakeAsyncContext` (nim_everywhere's fake clock, the one the stand-in's
## timers run on), so the test decides when each line arrives and nothing
## sleeps. Everything else is the real headless stack
## (`TerminalTestHarness`, renderer, compositor, cell grid).

import std/[strutils, unittest]

import nim_everywhere/fake_time

import isonim/core/owner

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/log_viewer/log_viewer

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

proc rowOf(h: TerminalTestHarness; needle: string): int =
  ## The screen row on which `needle` is painted, or -1.
  let rows = screenText(h).splitLines()
  for i, row in rows:
    if needle in row: return i
  -1

suite "log viewer: lines that arrive are painted":

  test "each arriving line is painted below the earlier ones":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let h = newTerminalTestHarness(80, 20)
    let vm = mountLogViewer(h, standInLogSource(
      @["INFO  first line"],
      arriving = @["WARN  second line", "ERROR third line"],
      intervalMs = 100))
    h.flush()
    check vm.cursor.val == 1
    check rowOf(h, "first line") >= 0
    check rowOf(h, "second line") < 0
    clock.advance(99)
    h.flush()
    check rowOf(h, "second line") < 0
    clock.advance(1)
    h.flush()
    check vm.cursor.val == 2
    check rowOf(h, "second line") == rowOf(h, "first line") + 1
    check rowOf(h, "third line") < 0
    clock.advance(100)
    h.flush()
    check vm.cursor.val == 3
    check vm.lines.val == @["INFO  first line", "WARN  second line",
                            "ERROR third line"]
    check rowOf(h, "third line") == rowOf(h, "second line") + 1
    check vm.lines.done
    h.dispose()

  test "a long log keeps its newest line on screen":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var first: seq[string]
    for i in 1 .. 30: first.add "INFO  line " & $i
    let h = newTerminalTestHarness(80, 20)
    discard mountLogViewer(h, standInLogSource(first,
      arriving = @["ERROR newest line"], intervalMs = 50))
    h.flush()
    check rowOf(h, "line 30") >= 0
    clock.advance(50)
    h.flush()
    # The log follows its end: the new line is painted on the row the
    # previous last line was on before, one row lower than "line 30" now.
    check rowOf(h, "newest line") >= 0
    check rowOf(h, "newest line") == rowOf(h, "line 30") + 1
    check rowOf(h, "line 1 ") < 0
    h.dispose()

  test "after dispose no arriving line is received or painted":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let h = newTerminalTestHarness(80, 20)
    let vm = mountLogViewer(h, standInLogSource(@["INFO  before"],
      arriving = @["ERROR after"], intervalMs = 100))
    h.flush()
    let before = screenText(h)
    vm.dispose()
    clock.advance(500)
    h.flush()
    check vm.cursor.val == 1
    check "after" notin screenText(h)
    check screenText(h) == before
    h.dispose()

  test "unmounting the screen's owner cancels the stream":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let h = newTerminalTestHarness(80, 20)
    var vm: LogViewerVM
    var unmount: proc()
    createRoot proc(dispose: proc()) =
      unmount = dispose
      vm = mountLogViewer(h, standInLogSource(@["INFO  before"],
        arriving = @["ERROR after"], intervalMs = 100))
    h.flush()
    check vm.cursor.val == 1
    let before = screenText(h)
    unmount()
    check vm.isDisposed
    clock.advance(500)
    h.flush()
    check vm.lines.val == @["INFO  before"]
    check "after" notin screenText(h)
    check screenText(h) == before
    h.dispose()
