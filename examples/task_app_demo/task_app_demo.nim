## examples/task_app_demo/task_app_demo.nim — M27 demo: a smaller
## variant of the M22 task app.
##
## The full M22 task app lives at `isonim-examples/task_app/` (post
## EX-M2) with the complete Layer 1/2/3/4 split for the cross-platform
## story. This
## variant keeps the same core ViewModel pattern but in one file so
## it works as a standalone snapshot demo.
##
## DSL pilot (DM-M0): the renderer-tree construction lives inside
## `ui(r):` blocks. Structural divs use the `tdiv(class=...)` form,
## while M11+ widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks` (see `docs/dsl-pattern.md`).
##
## The ViewModel keeps its tasks in a signal. The view is built once: the
## rows follow the tasks through `indexEach` (one row per task, its text a
## dynamic DSL `text`), and the empty-list placeholder through `show`, so
## `addTask` and `toggleTask` repaint the list at the next flush. The task
## list is local state, as in the full task app's in-memory store, so
## there is no service to inject.

import std/strutils
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui
import isonim/dsl/components
import isonim/viewmodel
import isonim/core/[computation, signals]

export viewmodel, signals, computation

# ----------------------------------------------------------------------------
# ViewModel
# ----------------------------------------------------------------------------

type
  Task* = object
    id*: int
    name*: string
    completed*: bool

  TaskAppDemoVM* = ref object of ViewModel
    ## The task list's state. `tasks` is written only by the actions.
    tasks*: Signal[seq[Task]]
      ## Every task, in the order added.
    nextId*: int
      ## The id the next added task gets. Never shown, so not a signal.

proc newTaskAppDemoVM*(): TaskAppDemoVM =
  ## An empty task list, in its own reactive root (`withViewModel`).
  withViewModel proc(dispose: proc()): TaskAppDemoVM =
    TaskAppDemoVM(tasks: createSignal(newSeq[Task]()), nextId: 1,
                  disposeProc: dispose)

proc addTask*(vm: TaskAppDemoVM; name: string) =
  ## Append a task named `name` (trimmed). Blank names are ignored.
  let trimmed = name.strip()
  if trimmed.len == 0: return
  vm.tasks.val = vm.tasks.value & Task(id: vm.nextId, name: trimmed,
                                       completed: false)
  inc vm.nextId

proc toggleTask*(vm: TaskAppDemoVM; id: int) =
  ## Flip the `completed` flag of the task with id `id`, if there is one.
  var next = vm.tasks.value
  for i in 0 ..< next.len:
    if next[i].id == id:
      next[i].completed = not next[i].completed
      vm.tasks.val = next
      return

proc newDemoTaskAppVM*(): TaskAppDemoVM =
  ## The demo's opening state: three tasks, the first one done.
  result = newTaskAppDemoVM()
  result.addTask("Write docs")
  result.addTask("Ship M27")
  result.addTask("Celebrate")
  result.toggleTask(1)

# ----------------------------------------------------------------------------
# Composition
# ----------------------------------------------------------------------------

proc rowText(t: Task): string =
  ## A task's row: its check mark and its name.
  (if t.completed: "[x] " else: "[ ] ") & t.name

proc buildTaskAppDemoApp*(h: TerminalTestHarness; vm: TaskAppDemoVM):
                         TerminalNode =
  ## Header, the task list (or its placeholder when there are no tasks),
  ## and the footer. The list follows `vm.tasks`.
  let r = h.renderer
  let cols = h.cols

  let footerBindings = @[
    FooterBinding(key: "n", description: "New task"),
    FooterBinding(key: "x", description: "Toggle done"),
    FooterBinding(key: "q", description: "Quit")]

  let list = ui(r):
    tdiv(class = "task-list")
  # One row per task, matched by position: a toggled or renamed task
  # updates its row's text in place.
  indexEach(r, list, proc(): seq[Task] = vm.tasks.val,
    proc(item: proc(): Task; index: int): TerminalNode =
      ui(r):
        tdiv:
          text rowText(item()))
  # The placeholder while there are no tasks. The rows and the
  # placeholder are never shown together, so sharing the parent keeps
  # their order.
  show(r, list, proc(): bool = vm.tasks.val.len == 0,
    proc(): TerminalNode =
      r.createTextNode("(no tasks yet)"))

  result = ui(r):
    tdiv(class = "task-app-demo"):
      wHeader(r, "Tasks", "demo", cols)
      embedNode(list)
      wFooter(r, footerBindings, cols, true)

proc mountTaskAppDemo*(h: TerminalTestHarness;
                       vm: TaskAppDemoVM = newDemoTaskAppVM()):
                      TaskAppDemoVM =
  ## Mount the task list of `vm` (the demo's three tasks by default).
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    discard r
    buildTaskAppDemoApp(h, vm))
  vm

when isMainModule:
  let h = newTerminalTestHarness(40, 12)
  let vm = mountTaskAppDemo(h)
  echo "Task app demo: ", vm.tasks.val.len, " tasks."
  h.dispose()
