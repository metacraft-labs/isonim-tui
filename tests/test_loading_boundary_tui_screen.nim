## test_loading_boundary_tui_screen
##
## The TUI `Loading` boundary on the painted screen: a panel whose content
## reads a worker's result (`createWorkerValue`) shows the fallback text
## until the worker finishes, then the result; asking again keeps the old
## result on screen until the new one arrives, with no fallback in between;
## a failing worker reaches the enclosing error boundary, whose text is
## painted instead of the fallback; and the boundary's place among its
## siblings is kept (a header above it and a footer below it stay where
## they are).
##
## MOCK POLICY: no mocks. `TerminalTestHarness` is isonim-tui's real
## headless stack (real `TerminalRenderer`, compositor, `HeadlessDriver`,
## `ScreenBuffer`, `WorkerManager` and `TestClock`). The assertions read the
## PAINTED CELL GRID through `encodePlaintext(h.screenBuffer())`, not the
## element tree. Time is the harness's virtual clock: the test advances it,
## nothing sleeps.

import std/[strutils, unittest]

import isonim_tui
import isonim_tui/loading
import isonim_tui/worker/worker_stream
import isonim_tui/testing/snapshot/plaintext as snapPlain
import isonim/core/[owner, signals, computation]
import isonim/dsl/components

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

proc label(r: TerminalRenderer; text: string): TerminalNode =
  result = r.createElement("span")
  r.setTextContent(result, text)

proc answerAfter(ms: float64; value: int): proc(w: Worker[int]) {.closure.} =
  result = proc(w: Worker[int]) {.closure.} =
    w.scheduleStep(ms, proc(w: Worker[int]) =
      if w.checkCancelled: return
      w.complete(value))

proc failAfter(ms: float64; message: string): proc(w: Worker[int]) {.closure.} =
  result = proc(w: Worker[int]) {.closure.} =
    w.scheduleStep(ms, proc(w: Worker[int]) =
      if w.checkCancelled: return
      w.fail(message))

proc sizePanel(r: TerminalRenderer; value: AsyncValue[int];
               fallbacks: ref int): TerminalNode =
  ## Header, the boundary, footer: the content is the result, read with
  ## `read` so the boundary sees the wait.
  result = r.createElement("div")
  r.appendChild(result, label(r, "== sizes =="))
  let slot = r.createElement("div")
  r.appendChild(result, slot)
  Loading(r, slot,
    proc(): TerminalNode =
      let line = r.createElement("span")
      createRenderEffect proc() =
        r.setTextContent(line, "size: " & $value.read)
      line,
    proc(): TerminalNode =
      inc fallbacks[]
      label(r, "Loading..."))
  r.appendChild(result, label(r, "-- end --"))

suite "the TUI loading boundary on screen":

  test "fallback until the result, then the result; a re-ask keeps it":
    let h = newTerminalTestHarness(30, 5)
    let question = createSignal(1)
    let fallbacks = new int
    var value: AsyncValue[int]
    var disposeRoot: proc()
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      var root: TerminalNode
      createRoot proc(dispose: proc()) =
        disposeRoot = dispose
        value = createWorkerValue(
          proc(): int = question.val,
          proc(q: int): Worker[int] =
            h.workerManager.spawn[:int](body = answerAfter(100, q * 100)))
        root = sizePanel(r, value, fallbacks)
      root)
    var screen = screenText(h)
    check "Loading..." in screen
    check "size:" notin screen
    check "== sizes ==" in screen
    check "-- end --" in screen
    check screen.find("== sizes ==") < screen.find("Loading...")
    check screen.find("Loading...") < screen.find("-- end --")
    check fallbacks[] == 1

    h.advance(60)
    check "Loading..." in screenText(h)

    h.advance(40)
    screen = screenText(h)
    check "size: 100" in screen
    check "Loading..." notin screen
    check screen.find("== sizes ==") < screen.find("size: 100")
    check screen.find("size: 100") < screen.find("-- end --")

    # Ask again: the old result stays painted while the new worker runs.
    question.val = 2
    h.flush()
    check value.status == AsyncStatus.pending
    screen = screenText(h)
    check "size: 100" in screen
    check "Loading..." notin screen
    h.advance(100)
    screen = screenText(h)
    check "size: 200" in screen
    check "Loading..." notin screen
    check fallbacks[] == 1

    disposeRoot()
    h.dispose()

  test "a failing worker paints the error boundary, not the fallback":
    let h = newTerminalTestHarness(40, 5)
    let question = createSignal("bad")
    let fallbacks = new int
    var errors = 0
    var disposeRoot: proc()
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      createRoot proc(dispose: proc()) =
        disposeRoot = dispose
        let value = createWorkerValue(
          proc(): string = question.val,
          proc(q: string): Worker[int] =
            let body = if q == "bad": failAfter(50, "disk unreadable")
                       else: answerAfter(50, 7)
            h.workerManager.spawn[:int](body = body))
        errorBoundary(r, root,
          proc(): TerminalNode = sizePanel(r, value, fallbacks),
          proc(err: ref CatchableError): TerminalNode =
            inc errors
            label(r, "error: " & err.msg))
      root)
    check "Loading..." in screenText(h)
    h.advance(50)
    var screen = screenText(h)
    check "error: disk unreadable" in screen
    check "Loading..." notin screen
    check errors == 1
    check fallbacks[] == 1

    # A new question recovers: the boundary shows its content again.
    question.val = "good"
    h.advance(50)
    screen = screenText(h)
    check "size: 7" in screen
    check "error:" notin screen
    check errors == 1

    disposeRoot()
    h.dispose()

  test "after disposal nothing reaches the screen":
    let h = newTerminalTestHarness(30, 5)
    let fallbacks = new int
    var disposeRoot: proc()
    var spawned: seq[Worker[int]]
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      var root: TerminalNode
      createRoot proc(dispose: proc()) =
        disposeRoot = dispose
        let value = createWorkerValue(
          proc(): string = "x",
          proc(q: string): Worker[int] =
            let w = h.workerManager.spawn[:int](body = answerAfter(100, 5))
            spawned.add w
            w)
        root = sizePanel(r, value, fallbacks)
      root)
    check "Loading..." in screenText(h)
    disposeRoot()
    check spawned[0].state == wsCancelled
    h.advance(200)
    let screen = screenText(h)
    check "size: 5" notin screen
    check "Loading..." in screen
    h.dispose()
