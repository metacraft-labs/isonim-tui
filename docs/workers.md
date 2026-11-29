# Workers — background tasks

The M15 worker subsystem provides cooperative background tasks without
forcing apps to manage their own thread pool. Implementation lives at
`src/isonim_tui/worker/`; the top-level module re-exports
`workerMod`, `workerManagerMod`, and `workerDecoratorMod`.

## WorkerManager

Each `TerminalTestHarness` (and each runtime app) owns one
`WorkerManager`. The manager maintains a per-harness set of `Worker`
handles, schedules their `step()` calls on the harness clock, and
shuts them down on dispose.

```nim
type WorkerManager* = ref object
  clock*: TestClock
  workers: seq[Worker]
```

## Worker lifecycle

A `Worker` has five states:

```text
wsPending → wsRunning → (wsCompleted | wsCancelled | wsFailed)
```

The state-transition contract is exhaustively tested by
`tests/test_worker_runs_to_completion.nim`,
`tests/test_worker_cancellation.nim`, and
`tests/test_workers_isolated_per_harness.nim`.

## Cooperative cancellation

Cancellation is cooperative — workers must call
`worker.checkCancelled()` periodically. The manager flips the cancel
flag; the next `checkCancelled` raises `WorkerCancelled` and the
worker transitions to `wsCancelled`.

```nim
proc longJob(w: Worker) =
  for i in 0 ..< 1000:
    w.checkCancelled()
    w.scheduleStep(10)  # cooperative yield
    doWorkChunk(i)
  w.complete()
```

## Spawn

Hand a worker function to the manager:

```nim
let handle = h.workerManager.spawn(name = "scan", fn = longJob)
# … later
h.workerManager.cancelGroup("scan")
```

The handle exposes progress and state.

## A worker's result in a ViewModel

`isonim_tui/worker/worker_stream` connects workers to IsoNim's async
values, so a ViewModel shows a worker's result the way it shows any
service answer:

```nim
import isonim_tui/worker/worker_stream

# The size of the selected directory, computed by a worker.
vm.size = createWorkerValue(
  proc(): string = vm.selected.val,
  proc(dir: string): Worker[int] =
    manager.spawn[:int](body = sizeOf(dir), name = "size"))
```

The value is `loading` until the worker finishes, then shows its result;
while the worker for a new question runs, the old result stays shown
(`pending`). The worker of a question that is no longer asked is
cancelled, so its result never reaches the screen. A worker that fails
makes the value `failed` with its message, and one cancelled by its
manager fails it with `"cancelled"`. Disposing the value's owner cancels
the worker in progress. `toServiceStream(worker)` is the lower-level
piece: the worker as a stream whose one chunk is its result.

A View can read the value under a `Loading` boundary
(`isonim_tui/loading`), which shows a fallback until the result arrives.

## `{.work.}` decorator

The `worker/decorator.nim` macro turns a regular proc into a
worker-aware one — autoinjecting the `Worker` parameter and the
state-machine boilerplate. Convenience layer; not required for
correctness.

## Test isolation

`tests/test_workers_isolated_per_harness.nim` proves two parallel
harnesses see distinct worker sets. This is the foundation for the
M2 `tests/test_harness_isolation_parallel.nim` guarantee that snapshot
tests can run in `--parallel` mode without cross-talk.
