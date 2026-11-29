## test_task_app_demo_reactive
##
## The task app demo's list follows its ViewModel: an added task is painted
## as a new row below the others, a toggled task's row changes its check
## mark in place, and the "(no tasks yet)" placeholder is painted exactly
## while the list is empty.
##
## MOCK POLICY (workspace rule: every mock justified in the header). No
## mock: the example keeps its tasks as local state and has no service to
## replace. The list changes through the ViewModel's actions; the renderer,
## compositor and cell grid are the real headless stack, and nothing here
## sleeps (every update is synchronous on the action).

import std/[strutils, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/task_app_demo/task_app_demo

proc screenRows(h: TerminalTestHarness): seq[string] =
  ## The painted rows, one string per terminal row, without the padding
  ## to the terminal's width.
  for row in snapPlain.encodePlaintext(h.screenBuffer()).splitLines():
    result.add row.strip(leading = false)

proc rowOf(h: TerminalTestHarness; text: string): int =
  ## The screen row that reads exactly `text`, or -1.
  screenRows(h).find(text)

suite "task app demo: the list follows the ViewModel":

  test "an added task is painted below the others":
    let h = newTerminalTestHarness(40, 12)
    let vm = mountTaskAppDemo(h)
    h.flush()
    check rowOf(h, "[ ] Celebrate") == 3
    vm.addTask("Fourth task")
    h.flush()
    check rowOf(h, "[ ] Fourth task") == 4
    check rowOf(h, "[x] Write docs") == 1
    # The footer moves down below the new row.
    check screenRows(h)[5].startsWith("[n] New task")
    h.dispose()

  test "a toggled task changes its check mark in place":
    let h = newTerminalTestHarness(40, 12)
    let vm = mountTaskAppDemo(h)
    h.flush()
    check rowOf(h, "[ ] Ship M27") == 2
    vm.toggleTask(2)
    h.flush()
    check rowOf(h, "[x] Ship M27") == 2
    check rowOf(h, "[ ] Ship M27") == -1
    vm.toggleTask(1)
    h.flush()
    check rowOf(h, "[ ] Write docs") == 1
    h.dispose()

  test "the placeholder is painted only while the list is empty":
    let h = newTerminalTestHarness(40, 12)
    let vm = mountTaskAppDemo(h, newTaskAppDemoVM())
    h.flush()
    check rowOf(h, "(no tasks yet)") == 1
    vm.addTask("First")
    h.flush()
    check rowOf(h, "(no tasks yet)") == -1
    check rowOf(h, "[ ] First") == 1
    check screenRows(h)[2].startsWith("[n] New task")
    h.dispose()
