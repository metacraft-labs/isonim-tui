## test_worker_stream
##
## A worker's result reaches a ViewModel through the async primitive:
## `toServiceStream` (the worker as a stream) and `createWorkerValue` (the
## async value of its result), from `isonim_tui/worker/worker_stream`.
##
## What is checked: loading until the worker finishes, then the result;
## the old result kept (`pending`) while a newer question's worker runs; a
## replaced question's worker cancelled, so its result is never shown; a
## failure shown as `failed` with the worker's message, and recovered from
## by a new question; a cancel by the manager shown as `failed` with
## `"cancelled"`; the worker in progress cancelled when the value's owner
## is disposed; a worker that finished before it was subscribed answering
## at once.
##
## MOCK POLICY (workspace rule: every mock justified in the header). No
## mocks: the real `TerminalTestHarness`, its real `WorkerManager` and
## `TestClock` (virtual time: the test advances it, nothing sleeps), and the
## real reactive core and async value from isonim.

import std/[options, unittest]

import isonim_tui
import isonim_tui/worker/worker_stream
import isonim/core/[owner, signals]

proc answerAfter(ms: float64; value: int): proc(w: Worker[int]) {.closure.} =
  ## A worker body that completes with `value` after `ms` of virtual time.
  result = proc(w: Worker[int]) {.closure.} =
    w.scheduleStep(ms, proc(w: Worker[int]) =
      if w.checkCancelled: return
      w.complete(value))

proc failAfter(ms: float64; message: string): proc(w: Worker[int]) {.closure.} =
  ## A worker body that fails with `message` after `ms` of virtual time.
  result = proc(w: Worker[int]) {.closure.} =
    w.scheduleStep(ms, proc(w: Worker[int]) =
      if w.checkCancelled: return
      w.fail(message))

proc newHarness(): TerminalTestHarness =
  result = newTerminalTestHarness(20, 3)
  result.mount(proc(r: TerminalRenderer): TerminalNode = r.createElement("div"))

suite "a worker's result through the async primitive":

  test "loading until the worker finishes, then its result":
    let h = newHarness()
    var spawned: seq[Worker[int]]
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): string = "answer",
        proc(question: string): Worker[int] =
          let w = h.workerManager.spawn[:int](body = answerAfter(100, 42),
                                             name = question)
          spawned.add w
          w)
    check spawned.len == 1
    check spawned[0].state == wsRunning
    check value.status == AsyncStatus.loading
    check value.loading
    h.advance(50)
    check value.status == AsyncStatus.loading
    h.advance(60)
    check value.status == AsyncStatus.ready
    check value.val == 42
    check value.done
    check value.error == ""
    disposeRoot()
    h.dispose()

  test "a new question keeps the old result shown while its worker runs":
    let h = newHarness()
    let question = createSignal(1)
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): int = question.val,
        proc(q: int): Worker[int] =
          h.workerManager.spawn[:int](body = answerAfter(100, q * 10)))
    h.advance(100)
    check value.val == 10
    question.val = 2
    check value.status == AsyncStatus.pending
    check value.val == 10
    h.advance(100)
    check value.status == AsyncStatus.ready
    check value.val == 20
    disposeRoot()
    h.dispose()

  test "a replaced question's worker is cancelled and its result never shown":
    let h = newHarness()
    let question = createSignal(1)
    var spawned: seq[Worker[int]]
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): int = question.val,
        proc(q: int): Worker[int] =
          # The first question's worker is the slower one, so a value that
          # did not stop it would see its answer arrive last.
          let ms = if q == 1: 150.0 else: 100.0
          let w = h.workerManager.spawn[:int](body = answerAfter(ms, q * 10))
          spawned.add w
          w)
    h.advance(50)
    question.val = 2
    check spawned.len == 2
    check spawned[0].state == wsCancelled
    check spawned[1].state == wsRunning
    check value.status == AsyncStatus.loading
    h.advance(200)
    check spawned[0].res == 0
    check value.status == AsyncStatus.ready
    check value.val == 20
    disposeRoot()
    h.dispose()

  test "a failure shows failed with the worker's message; a new question recovers":
    let h = newHarness()
    let question = createSignal("bad")
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): string = question.val,
        proc(q: string): Worker[int] =
          let body = if q == "bad": failAfter(30, "disk unreadable")
                     else: answerAfter(30, 7)
          h.workerManager.spawn[:int](body = body))
    h.advance(30)
    check value.status == AsyncStatus.failed
    check value.error == "disk unreadable"
    question.val = "good"
    h.advance(30)
    check value.status == AsyncStatus.ready
    check value.val == 7
    check value.error == ""
    disposeRoot()
    h.dispose()

  test "a cancel by the manager fails the value with cancelled":
    let h = newHarness()
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): string = "scan",
        proc(q: string): Worker[int] =
          h.workerManager.spawn[:int](body = answerAfter(100, 1), group = q))
    h.advance(10)
    discard h.workerManager.cancelGroup("scan")
    check value.status == AsyncStatus.failed
    check value.error == CancelledMessage
    h.advance(200)
    check value.status == AsyncStatus.failed
    check value.val == 0
    disposeRoot()
    h.dispose()

  test "disposing the value's owner cancels the worker in progress":
    let h = newHarness()
    var spawned: seq[Worker[int]]
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): string = "long",
        proc(q: string): Worker[int] =
          let w = h.workerManager.spawn[:int](body = answerAfter(100, 5))
          spawned.add w
          w)
    h.advance(10)
    check spawned[0].state == wsRunning
    disposeRoot()
    check spawned[0].state == wsCancelled
    h.advance(200)
    check spawned[0].res == 0
    h.dispose()

  test "a placeholder shows, flagged provisional, before the first result":
    let h = newHarness()
    var value: AsyncValue[int]
    var disposeRoot: proc()
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      value = createWorkerValue(
        proc(): string = "count",
        proc(q: string): Worker[int] =
          h.workerManager.spawn[:int](body = answerAfter(20, 3)),
        placeholder = some(-1))
    check value.val == -1
    check value.provisional
    check value.status == AsyncStatus.loading
    h.advance(20)
    check value.val == 3
    check not value.provisional
    disposeRoot()
    h.dispose()

suite "a worker as a service stream":

  test "a pending worker is started by the subscription":
    let h = newHarness()
    let w = newWorker[int](body = answerAfter(10, 9), clock = h.clock)
    check w.state == wsPending
    var chunks: seq[int]
    var done = 0
    discard w.toServiceStream().subscribe(
      proc(c: int) = chunks.add(c),
      proc() = inc done)
    check w.state == wsRunning
    h.advance(10)
    check chunks == @[9]
    check done == 1
    h.dispose()

  test "a worker that finished before the subscription answers at once":
    let h = newHarness()
    let ok = newWorker[int](body = proc(w: Worker[int]) = w.complete(4),
                            clock = h.clock)
    ok.start()
    check ok.state == wsCompleted
    var chunks: seq[int]
    var done = 0
    discard ok.toServiceStream().subscribe(
      proc(c: int) = chunks.add(c),
      proc() = inc done)
    check chunks == @[4]
    check done == 1

    let bad = newWorker[int](body = proc(w: Worker[int]) = w.fail("boom"),
                             clock = h.clock)
    bad.start()
    var errors: seq[string]
    discard bad.toServiceStream().subscribe(
      proc(c: int) = chunks.add(c),
      nil,
      proc(m: string) = errors.add(m))
    check errors == @["boom"]
    check chunks == @[4]
    h.dispose()

  test "cancelling the subscription cancels the worker":
    let h = newHarness()
    let w = h.workerManager.spawn[:int](body = answerAfter(50, 1))
    var chunks: seq[int]
    var errors: seq[string]
    let sub = w.toServiceStream().subscribe(
      proc(c: int) = chunks.add(c),
      nil,
      proc(m: string) = errors.add(m))
    sub.cancel()
    check w.state == wsCancelled
    h.advance(100)
    check chunks.len == 0
    check errors.len == 0
    h.dispose()

  test "the stream chains onto the worker's existing state hook":
    let h = newHarness()
    var seen: seq[WorkerState]
    let w = h.workerManager.spawn[:int](body = answerAfter(10, 2),
      onStateChange = proc(s: WorkerState) = seen.add(s))
    var chunks: seq[int]
    discard w.toServiceStream().subscribe(proc(c: int) = chunks.add(c))
    h.advance(10)
    check seen == @[wsPending, wsRunning, wsCompleted]
    check chunks == @[2]
    h.dispose()
