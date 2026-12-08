## test_code_browser_file_service
##
## The code browser example's ViewModel reads through its injected file
## service (`CodeFiles`), not from the disk: with a stand-in service the
## mounted text area holds the stand-in's contents, the selection is the
## stand-in's first file, an unreadable file shows "(unreadable)", and an
## empty directory selects nothing. The default service is the disk, rooted
## at the bundled fixtures, as before.
##
## MOCK POLICY (workspace rule: every mock justified in the header). The
## file service is replaced by the example's own stand-in
## (`standInCodeFiles`), the seam the ViewModel is written against, so the
## test chooses the files; everything else is the real headless stack
## (`TerminalTestHarness`, renderer, compositor, cell grid). The
## `DirectoryTree` widget reads the directory named by the ViewModel's
## `treeRoot` itself, so the stand-in's root is the real fixture directory.
##
## The text area is read from the painted screen: at 80x20 the tree and the
## text area sit side by side, the tree in the left half and the text area
## in the right half, so the selected file's contents are on screen.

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

suite "code browser: the ViewModel reads through its file service":

  test "a stand-in's first file is selected and painted":
    let root = fixtureRoot()
    let files = standInCodeFiles(root, [
      (root / "first.nim", "proc standInFirst() = discard"),
      (root / "second.nim", "proc standInSecond() = discard")])
    let h = newTerminalTestHarness(80, 20)
    let vm = mountCodeBrowser(h, files)
    h.flush()
    check vm.treeRoot == root
    check vm.selectedPath.val == root / "first.nim"
    check vm.content.val == "proc standInFirst() = discard"
    let shown = textContent(h.root)
    check "standInFirst" in shown
    check "standInSecond" notin shown
    check "fixtures/" in screenText(h)
    h.dispose()

  test "the tree and the text area share the screen side by side":
    let root = fixtureRoot()
    let files = standInCodeFiles(root, [
      (root / "first.nim", "proc standInFirst() = discard"),
      (root / "second.nim", "proc standInSecond() = discard")])
    let h = newTerminalTestHarness(80, 20)
    discard mountCodeBrowser(h, files)
    h.flush()
    let rows = screenRows(h)
    require rows.len == 20
    # Both panes are framed over the whole screen: the tree's top-left
    # corner at column 0, the text area's at column 40.
    require rows[0].runeLen == 80
    check $rows[0].toRunes[0] == "╭"
    check $rows[0].toRunes[39] == "╮"
    check $rows[0].toRunes[40] == "╭"
    check $rows[0].toRunes[79] == "╮"
    check rows[^1].runeLen == 80
    # The tree's root on the first body row, at the left; the selected
    # file's contents on the same row, inside the right-hand pane.
    check columnOf(rows[1], "fixtures/") in 1 ..< 40
    check columnOf(rows[1], "proc standInFirst() = discard") == 41
    check "standInSecond" notin screenText(h)
    # No row is wider than the terminal.
    for row in rows:
      check row.runeLen <= 80
    h.dispose()

  test "an unreadable file shows (unreadable)":
    let root = "/nonexistent-root"
    var files = standInCodeFiles(root, [(root / "a.txt", "text")])
    files.readText = proc(path: string): string =
      raise newException(IOError, "permission denied")
    let vm = newCodeBrowserVM(files)
    check vm.selectedPath.val == root / "a.txt"
    check vm.content.val == "(unreadable)"

  test "an empty directory selects nothing":
    let vm = newCodeBrowserVM(standInCodeFiles("/empty", []))
    check vm.treeRoot == "/empty"
    check vm.selectedPath.val == ""
    check vm.content.val == ""

  test "the default service is the disk at the bundled fixtures":
    let vm = newCodeBrowserVM()
    check vm.treeRoot == fixtureRoot()
    check vm.selectedPath.val.len > 0
    check vm.selectedPath.val.parentDir == fixtureRoot()
    check vm.content.val == readFile(vm.selectedPath.val)
