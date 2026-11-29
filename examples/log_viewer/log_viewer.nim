## examples/log_viewer/log_viewer.nim — M27 demo: RichLog tailing a
## bundled sample file.
##
## Demonstrates:
##   * `RichLog` (M21) with auto-follow enabled, appended to as lines
##     arrive
##   * Following a log through an injected source (`LogSource`): its
##     lines arrive as a stream, which the ViewModel folds into an async
##     value (`createAsyncStream`); `sampleLogSource` reads the bundled
##     file, `standInLogSource` serves tests with lines that arrive on the
##     clock
##   * Header / Footer chrome
##
## The sample log is bundled as `sample.log` so the demo binary works
## without external state.
##
## DM-M2: composition root uses the `ui(r):` DSL — see
## `docs/dsl-pattern.md`. Structural divs use `tdiv(class=...)`,
## widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks`. The RichLog needs the widget
## object (not just its node) to push lines, so it's built outside
## the `ui()` block via `newRichLog`, bound to the ViewModel's lines with
## `createRenderEffect`, and embedded in the tree.

import std/[options, os, strutils]
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui
import isonim/viewmodel
import isonim/core/[computation, signals]
import isonim/services/[async_value, streams]

export viewmodel, signals, computation, async_value, streams

# ----------------------------------------------------------------------------
# Fixture
# ----------------------------------------------------------------------------

proc samplePath*(): string =
  let here = currentSourcePath().parentDir
  here / "sample.log"

proc readSampleLines*(): seq[string] =
  if fileExists(samplePath()):
    result = readFile(samplePath()).splitLines()
    # Drop a trailing empty newline.
    if result.len > 0 and result[^1].len == 0:
      result.setLen(result.len - 1)
  else:
    result = @[
      "INFO  startup: log_viewer demo",
      "WARN  fixture missing — using inline fallback",
      "INFO  ok"]

# ----------------------------------------------------------------------------
# The log service. The ViewModel follows the log through this injected
# source, never from the disk itself, so a test (or a design tool) can hand
# it a stand-in with any lines it likes, arriving whenever it likes.
# ----------------------------------------------------------------------------

type
  LogSource* = object
    ## Where the log viewer's lines come from.
    follow*: proc(): ServiceStream[string] {.closure.}
      ## The log as a stream of lines, oldest first, without line
      ## terminators: the lines already in the log, then each line written
      ## to it afterwards. It finishes when the log will have no more
      ## lines; cancelling the subscription stops the source.

proc sampleLogSource*(): LogSource =
  ## The bundled `sample.log` (or the inline fallback when it is missing),
  ## read once: its lines, then the stream finishes.
  LogSource(follow: proc(): ServiceStream[string] =
    newServiceStream[string](proc(e: StreamEmitter[string]) =
      for line in readSampleLines():
        e.emit(line)
      e.finish()))

proc standInLogSource*(lines: seq[string]; arriving: seq[string] = @[];
                       intervalMs = 100): LogSource =
  ## A stand-in log: `lines` at once, then each of `arriving` `intervalMs`
  ## after the previous one, on the clock (`nim_everywhere`'s, so a test
  ## drives it with a `FakeAsyncContext`), then the stream finishes.
  ## Cancelling the subscription stops the lines still to arrive.
  let held = lines
  let later = arriving
  LogSource(follow: proc(): ServiceStream[string] =
    newServiceStream[string](proc(e: StreamEmitter[string]) =
      for line in held:
        e.emit(line)
      if later.len == 0:
        e.finish()
        return
      let tail = pacedStream(later, firstDelayMs = intervalMs,
                             intervalMs = intervalMs).subscribe(
        proc(line: string) = e.emit(line),
        proc() = e.finish(),
        proc(message: string) = e.fail(message))
      e.onCancel(proc() = tail.cancel())))

# ----------------------------------------------------------------------------
# ViewModel
# ----------------------------------------------------------------------------

type
  LogViewerVM* = ref object of ViewModel
    ## The log viewer's state: the lines that have arrived. Nothing but the
    ## source writes them.
    lines*: AsyncValue[seq[string]]
      ## Every line received so far, oldest first (`@[]` before the first).
    cursor*: Memo[int]
      ## How many lines have been received so far.

proc newLogViewerVM*(source: LogSource = sampleLogSource()): LogViewerVM =
  ## Follows `source` from construction until the ViewModel is disposed
  ## (which cancels the stream), in its own reactive root
  ## (`withViewModel`).
  withViewModel proc(dispose: proc()): LogViewerVM =
    let vm = LogViewerVM(disposeProc: dispose)
    # The log has no parameter: one question, the whole log.
    vm.lines = createAsyncStream(
      proc(): bool = true,
      proc(all: bool): ServiceStream[string] = source.follow(),
      placeholder = some(newSeq[string]()))
    vm.cursor = createMemo(proc(): int =
      vm.lines.withVal(proc(received: seq[string]): int = received.len))
    vm

# ----------------------------------------------------------------------------
# Composition
# ----------------------------------------------------------------------------

proc buildLogViewerApp*(h: TerminalTestHarness; vm: LogViewerVM):
                       TerminalNode =
  ## Header, the log, and the footer. The log is appended to as
  ## `vm.lines` grows; a log that starts again from fewer lines (a
  ## re-read) is cleared first.
  let r = h.renderer
  let cols = h.cols
  let bodyHeight = max(3, h.rows - 4)
  let footerBindings = @[
    FooterBinding(key: "q",  description: "Quit"),
    FooterBinding(key: "g",  description: "Top"),
    FooterBinding(key: "G",  description: "Bottom"),
    FooterBinding(key: "/",  description: "Search")]
  # The RichLog's `write` API needs the widget object (not just the
  # node), so it is built here rather than through a DSL wrapper — see
  # the RichLog comment in `src/isonim_tui/dsl/widget_blocks.nim`.
  let body = newRichLog(r, width = cols, viewportHeight = bodyHeight,
                        autoFollow = true, wrap = false, border = bsRound)
  var written = 0
  createRenderEffect proc() =
    written = vm.lines.withVal(proc(received: seq[string]): int =
      if received.len < written:
        body.clear()
        written = 0
      for i in written ..< received.len:
        body.write(received[i])
      received.len)

  result = ui(r):
    tdiv(class = "log-viewer"):
      wHeader(r, "Log Viewer", "tail of sample.log", cols)
      embedNode(body.node)
      wFooter(r, footerBindings, cols, true)

proc mountLogViewer*(h: TerminalTestHarness;
                     source: LogSource = sampleLogSource()): LogViewerVM =
  ## Mount the log viewer following `source`. The ViewModel and the view's
  ## bindings belong to the current owner: mounted under a reactive root,
  ## disposing that root (the unmount) disposes the ViewModel and cancels
  ## its stream. Mounted with no owner, the caller disposes the returned
  ## ViewModel to stop following the log.
  let vm = newLogViewerVM(source)
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    discard r
    buildLogViewerApp(h, vm))
  vm

when isMainModule:
  let h = newTerminalTestHarness(80, 20)
  let vm = mountLogViewer(h)
  echo "Log viewer mounted with ", vm.cursor.val, " lines."
  h.dispose()
