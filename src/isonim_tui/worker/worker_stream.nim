## isonim_tui/worker/worker_stream.nim
##
## A worker's result as a service stream, and as an async value a
## ViewModel reads.
##
## A `Worker[T]` (`./worker`) is a cooperative unit of work on the
## harness's clock that ends `wsCompleted` with a result, `wsErrored` with
## a message, or `wsCancelled`. A ViewModel that shows that result needs
## what IsoNim's async values give any service answer: `loading` until the
## worker finishes, the result when it does, `failed` with the message when
## it fails, the old result kept (`pending`) while a worker for a new
## question runs, and the worker of a question that is no longer asked
## stopped, so no stale result is ever shown. This module provides that,
## with no state of its own:
##
## - `toServiceStream(w)` is the worker as a stream (the shape of
##   `isonim/services/streams`): subscribing starts the worker if it has
##   not started; its result is the stream's one chunk, then the stream
##   finishes; an error or a cancellation fails the stream (with the
##   worker's message, or `"cancelled"`); cancelling the subscription
##   cancels the worker. A stream is the right shape here, rather than a
##   future, because its cancel reaches the producer: a replaced question
##   stops its worker instead of letting it run to its end.
## - `createWorkerValue(input, spawn)` is the async value of the result
##   (`createAsyncStream` from `isonim/services/async_value`): each new
##   question `input` yields gets a worker from `spawn(question)`, and the
##   value shows that worker's result.
##
## .. code-block:: nim
##   import isonim_tui, isonim_tui/worker/worker_stream
##
##   # In a ViewModel: the size of the selected directory, computed by a
##   # worker on the harness's (or the app's) worker manager.
##   vm.size = createWorkerValue(
##     proc(): string = vm.selected.val,
##     proc(dir: string): Worker[int] =
##       manager.spawn[:int](body = sizeOf(dir), name = "size"))
##   # The View reads vm.size.val, .loading, .pending, .error, or `read`s
##   # it under a `Loading` boundary (`isonim_tui/loading`).
##
## The worker runs on its own clock (the harness's `TestClock` in tests),
## and its terminal transition is delivered to the value synchronously, so
## advancing that clock is all a test does to make a result arrive.
##
## Imported on its own (`isonim_tui` does not re-export it), so an app
## that does not use it does not carry the async primitive. Not yet a
## stable API.

import std/options

import isonim/services/[streams, async_value]
import ./worker

export streams, async_value

const CancelledMessage* = "cancelled"
  ## The failure a stream (and the value over it) reports for a worker
  ## that was cancelled by someone other than the stream's subscriber (its
  ## manager's `cancelAll`, `cancelGroup` or `shutdown`, say).

proc deliverTerminal[T](w: Worker[T]; e: StreamEmitter[T]) =
  ## Ends the stream from the worker's terminal state; nothing while the
  ## worker is still pending or running.
  case w.state
  of wsCompleted:
    e.emit(w.res)
    e.finish()
  of wsErrored:
    e.fail(w.error)
  of wsCancelled:
    e.fail(CancelledMessage)
  of wsPending, wsRunning:
    discard

proc toServiceStream*[T](w: Worker[T]): ServiceStream[T] =
  ## The worker `w` as a stream of its result (see the module
  ## documentation). Subscribing starts `w` if it is still pending; a
  ## worker that has already finished answers at once. Each subscription
  ## observes the same worker, so cancelling any of them cancels it: give
  ## each subscriber a worker of its own. Not yet a stable API.
  newServiceStream[T](proc(e: StreamEmitter[T]) =
    # The worker's state-change hook is the only notification it gives;
    # chain onto whatever was installed before, as other observers (the
    # manager's caller, a progress view) may be there.
    let previous = w.onStateChange
    w.onStateChange = proc(s: WorkerState) {.closure.} =
      if previous != nil: previous(s)
      deliverTerminal(w, e)
    e.onCancel(proc() = w.cancel())
    if w.state == wsPending:
      w.start()
    deliverTerminal(w, e))

proc createWorkerValue*[S, T](input: proc(): S;
                              spawn: proc(question: S): Worker[T];
                              placeholder = none(T)): AsyncValue[T] =
  ## The async value of a worker's result: for each new question `input`
  ## yields (compared with `==`; an `Option` that is `none` asks nothing),
  ## `spawn(question)` makes the worker, which is started if `spawn` did not
  ## start it. The value is `loading` until the first result, then shows
  ## the latest result (`pending` while a newer question's worker runs);
  ## a worker that fails, or is cancelled by its manager, makes the value
  ## `failed` with its message (`CancelledMessage` for a cancel). A new
  ## question, a `refresh` or the value's end (its owner disposed)
  ## cancels the worker in progress, whose result is then never shown.
  ## `placeholder` is shown, flagged `provisional`, before the first
  ## result. Not yet a stable API.
  createAsyncStream[S, T, T](input,
    proc(question: S): ServiceStream[T] = spawn(question).toServiceStream(),
    proc(question: S): T = default(T),
    proc(acc: var T; chunk: T) = acc = chunk,
    placeholder = placeholder)
