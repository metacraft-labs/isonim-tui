## examples/calculator/calculator.nim — M27 demo: a touch-grid
## calculator with full keyboard.
##
## Demonstrates:
##   * `Static` for the display strip
##   * `Button` rows for a 4x5 keypad
##   * A reactive ViewModel for the arithmetic state (renderer-agnostic):
##     its state is in signals, written only by its actions, and the
##     display follows the `display` signal
##   * `TerminalTestHarness` mounting via `buildCalculatorApp`
##
## The arithmetic surface is intentionally minimal — integer arithmetic
## with `+ - * /` plus `=` and `c` (clear). Decimal points and
## negative-number entry are out of scope; the goal is a snapshot-
## stable demo, not a Replacement Calculator.
##
## DM-M1: composition root uses the `ui(r):` DSL — see
## `docs/dsl-pattern.md`. Structural divs use `tdiv(class=...)`,
## widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks`. The view is built once; the display is
## bound to the ViewModel with `createRenderEffect`, so an action repaints
## it at the next flush.
##
## The calculator has no service: arithmetic is the whole of its logic, so
## there is nothing to inject and no stand-in.

import std/strutils
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui
import isonim/viewmodel
import isonim/core/[batch, computation, signals]

export viewmodel, signals

# ----------------------------------------------------------------------------
# ViewModel
# ----------------------------------------------------------------------------

type
  Op* = enum opNone, opAdd, opSub, opMul, opDiv

  CalculatorVM* = ref object of ViewModel
    ## The calculator's state. Every field is written only by the actions
    ## below; a View reads `display` with `val`, which subscribes it.
    display*: Signal[string]
      ## The number being typed, or the last result.
    accumulator*: Signal[int]
      ## The left operand of the pending operation.
    operation*: Signal[Op]
      ## The operation `equals` (or the next operator) applies.
    fresh*: Signal[bool]
      ## True when the next digit starts a new number in `display`.

proc newCalculatorVM*(): CalculatorVM =
  ## A calculator showing `0`, in its own reactive root (`withViewModel`).
  withViewModel proc(dispose: proc()): CalculatorVM =
    CalculatorVM(display: createSignal("0"), accumulator: createSignal(0),
                 operation: createSignal(opNone), fresh: createSignal(true),
                 disposeProc: dispose)

proc digit*(vm: CalculatorVM; d: int) =
  ## Type the digit `d`: it starts a new number after an operator or a
  ## result, and is appended otherwise (a lone `0` is replaced).
  batch proc() =
    if vm.fresh.value:
      vm.display.val = $d
      vm.fresh.val = false
    elif vm.display.value == "0":
      vm.display.val = $d
    else:
      vm.display.val = vm.display.value & $d

proc applyPending(vm: CalculatorVM; rhs: int): int =
  ## The pending operation applied to the accumulator and `rhs`. Division
  ## by zero gives 0 rather than raising: the demo has no error display.
  let lhs = vm.accumulator.value
  case vm.operation.value
  of opNone, opAdd: lhs + rhs
  of opSub:         lhs - rhs
  of opMul:         lhs * rhs
  of opDiv:
    if rhs == 0: 0
    else: lhs div rhs

proc typedNumber(vm: CalculatorVM): int =
  ## The number in the display (0 when it does not parse).
  try: parseInt(vm.display.value) except ValueError: 0

proc setOp*(vm: CalculatorVM; op: Op) =
  ## Start `op`: the pending operation, if any, is applied first, and the
  ## display shows the running result.
  let rhs = vm.typedNumber()
  batch proc() =
    if vm.operation.value == opNone:
      vm.accumulator.val = rhs
    else:
      vm.accumulator.val = vm.applyPending(rhs)
    vm.operation.val = op
    vm.fresh.val = true
    vm.display.val = $vm.accumulator.value

proc equals*(vm: CalculatorVM) =
  ## Apply the pending operation and show the result. Without one, nothing
  ## changes.
  if vm.operation.value == opNone: return
  let rhs = vm.typedNumber()
  batch proc() =
    vm.accumulator.val = vm.applyPending(rhs)
    vm.operation.val = opNone
    vm.display.val = $vm.accumulator.value
    vm.fresh.val = true

proc clear*(vm: CalculatorVM) =
  ## Back to the initial state: `0`, no pending operation.
  batch proc() =
    vm.display.val = "0"
    vm.accumulator.val = 0
    vm.operation.val = opNone
    vm.fresh.val = true

# ----------------------------------------------------------------------------
# Per-key handler factory
# ----------------------------------------------------------------------------

proc makeKeyHandler(label: string; vm: CalculatorVM): proc() =
  ## Build the click handler for one keypad button. Defined out of
  ## line so each iteration of the keypad-row `for` loop captures its
  ## own `label` value rather than aliasing the loop variable.
  result = proc() =
    case label
    of "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
      vm.digit(parseInt(label))
    of "+": vm.setOp(opAdd)
    of "-": vm.setOp(opSub)
    of "*": vm.setOp(opMul)
    of "/": vm.setOp(opDiv)
    of "=": vm.equals()
    of "C": vm.clear()
    else: discard

# ----------------------------------------------------------------------------
# Composition root
# ----------------------------------------------------------------------------

proc buildCalculatorApp*(h: TerminalTestHarness; vm: CalculatorVM):
                        TerminalNode =
  ## The display above the keypad. The display is a `Static` whose content
  ## follows `vm.display`; the keypad never changes.
  let r = h.renderer
  let dispWidth = h.cols - 4
  const keypadRows = [
    ["7", "8", "9", "/"],
    ["4", "5", "6", "*"],
    ["1", "2", "3", "-"],
    ["0", "C", "=", "+"]]
  let display = newStatic(r, align(vm.display.value, dispWidth, ' '),
                          width = dispWidth, height = 1, border = bsRound)
  createRenderEffect proc() =
    display.setContent(align(vm.display.val, dispWidth, ' '))

  result = ui(r):
    tdiv(class = "calculator"):
      embedNode(display.node)
      for row in keypadRows:
        tdiv(class = "keypad-row"):
          for label in row:
            wButton(r, label, 6, makeKeyHandler(label, vm))

proc mountCalculator*(h: TerminalTestHarness): CalculatorVM =
  let vm = newCalculatorVM()
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    discard r
    buildCalculatorApp(h, vm))
  vm

# ----------------------------------------------------------------------------
# Standalone entry point
# ----------------------------------------------------------------------------

when isMainModule:
  let h = newTerminalTestHarness(40, 18)
  let vm = mountCalculator(h)
  echo "Calculator mounted (", h.cols, "x", h.rows, ")."
  echo "Display: ", vm.display.value
  echo encodePlaintext(h.driver.buffer)
  h.dispose()
