## test_calculator_reactive
##
## The calculator example's display follows its ViewModel: clicking the
## keypad's buttons runs the ViewModel's actions, and the painted display
## shows what they computed, without the view being built again.
##
## MOCK POLICY (workspace rule: every mock justified in the header). No
## mock: the example has no service to replace. Clicks are synthetic input
## at the harness boundary (`Pilot.click`), the one permitted fake; the
## renderer, compositor and cell grid are the real headless stack, and
## nothing here sleeps (the harness's virtual clock is never needed: every
## update is synchronous on the click).

import std/[strutils, tables, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/calculator/calculator

proc screenRows(h: TerminalTestHarness): seq[string] =
  ## The painted rows, one string per terminal row.
  result = snapPlain.encodePlaintext(h.screenBuffer()).splitLines()

proc displayRow(h: TerminalTestHarness): string =
  ## The display's body row: the first row inside its frame, with the
  ## frame's vertical edges and the right-aligned number between them.
  screenRows(h)[1]

proc keyButton(h: TerminalTestHarness; label: string): TerminalNode =
  ## The keypad button labelled `label`. Each button paints its label
  ## between spaces on its middle row; the frame holds no letters or
  ## digits, so the label alone identifies the button.
  let found = findAll(h.root, proc(n: TerminalNode): bool =
    n.kind != tnkText and n.attributes.getOrDefault("data-widget") ==
      "button" and (" " & label & " ") in textContent(n))
  doAssert found.len == 1, "expected one button labelled " & label &
    ", found " & $found.len
  found[0]

suite "calculator: the display follows the ViewModel":

  test "clicking 2 + 3 = paints 5 in the display":
    let h = newTerminalTestHarness(40, 18)
    discard mountCalculator(h)
    h.flush()
    check displayRow(h).endsWith("0│")
    let p = newPilot(h)
    p.click(keyButton(h, "2"))
    check displayRow(h).endsWith("2│")
    p.click(keyButton(h, "+"))
    p.click(keyButton(h, "3"))
    check displayRow(h).endsWith("3│")
    p.click(keyButton(h, "="))
    check displayRow(h).endsWith("5│")
    check not displayRow(h).endsWith("35│")
    h.dispose()

  test "C clears the display back to 0":
    let h = newTerminalTestHarness(40, 18)
    discard mountCalculator(h)
    let p = newPilot(h)
    p.click(keyButton(h, "7"))
    p.click(keyButton(h, "8"))
    check displayRow(h).endsWith("78│")
    p.click(keyButton(h, "C"))
    check displayRow(h).endsWith("0│")
    check not displayRow(h).endsWith("78│")
    h.dispose()

  test "a ViewModel action outside the view repaints at the next flush":
    let h = newTerminalTestHarness(40, 18)
    let vm = mountCalculator(h)
    vm.digit(4)
    vm.setOp(opMul)
    vm.digit(6)
    vm.equals()
    h.flush()
    check displayRow(h).endsWith("24│")
    h.dispose()
