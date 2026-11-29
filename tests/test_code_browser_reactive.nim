## test_code_browser_reactive
##
## The code browser example's text area follows its ViewModel's selection:
## `select` paints the newly selected file's contents in the right-hand
## pane, opened at its top, in place of the previous file's, and a file the
## service cannot read paints "(unreadable)". The left-hand tree is not
## affected.
##
## MOCK POLICY (workspace rule: every mock justified in the header). The
## file service is replaced by the example's own stand-in
## (`standInCodeFiles`), the seam the ViewModel is written against, so the
## test chooses the files and their contents; everything else is the real
## headless stack (`TerminalTestHarness`, renderer, compositor, cell grid).
## The selection changes through the ViewModel's action, not a key: in this
## layout the panes take no keys (see the example's `sideBySide`). Nothing
## here sleeps: the update is synchronous on the action.

import std/[os, strutils, unicode, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/code_browser/code_browser

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

proc screenRows(h: TerminalTestHarness): seq[string] =
  ## The painted rows, one string per terminal row.
  result = screenText(h).splitLines()
  if result.len > 0 and result[^1].len == 0:
    result.setLen(result.len - 1)

proc columnOf(row, needle: string): int =
  ## The terminal column (in runes: the code browser paints no wide
  ## glyphs) at which `needle` starts in `row`, or -1.
  let at = row.find(needle)
  if at < 0: -1 else: row[0 ..< at].runeLen

proc twoFiles(root: string): CodeFiles =
  standInCodeFiles(root, [
    (root / "first.nim", "proc standInFirst() = discard"),
    (root / "second.nim", "proc standInSecond() = discard\nlet second = 2\n" &
                          "echo second")])

suite "code browser: the text area follows the selection":

  test "select paints the newly selected file in the right-hand pane":
    let root = fixtureRoot()
    let h = newTerminalTestHarness(80, 20)
    let vm = mountCodeBrowser(h, twoFiles(root))
    h.flush()
    check columnOf(screenRows(h)[1], "proc standInFirst() = discard") == 41
    vm.select(root / "second.nim")
    h.flush()
    let rows = screenRows(h)
    check vm.selectedPath.val == root / "second.nim"
    # The second file from its first line, in the right-hand pane.
    check columnOf(rows[1], "proc standInSecond() = discard") == 41
    check columnOf(rows[2], "let second = 2") == 41
    check columnOf(rows[3], "echo second") == 41
    check "standInFirst" notin screenText(h)
    # The tree is still on the left, and every row still fits.
    check columnOf(rows[1], "fixtures/") in 1 ..< 40
    for row in rows:
      check row.runeLen == 80
    h.dispose()

  test "an unreadable selection paints (unreadable)":
    let root = fixtureRoot()
    let h = newTerminalTestHarness(80, 20)
    let vm = mountCodeBrowser(h, twoFiles(root))
    vm.select(root / "missing.nim")
    h.flush()
    check vm.content.val == "(unreadable)"
    check columnOf(screenRows(h)[1], "(unreadable)") == 41
    check "standInFirst" notin screenText(h)
    h.dispose()

  test "selecting back repaints the first file":
    let root = fixtureRoot()
    let h = newTerminalTestHarness(80, 20)
    let vm = mountCodeBrowser(h, twoFiles(root))
    vm.select(root / "second.nim")
    h.flush()
    check "standInSecond" in screenText(h)
    vm.select(root / "first.nim")
    h.flush()
    check columnOf(screenRows(h)[1], "proc standInFirst() = discard") == 41
    check "standInSecond" notin screenText(h)
    check "echo second" notin screenText(h)
    h.dispose()
