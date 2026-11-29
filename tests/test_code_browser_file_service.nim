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
## The text area is read from the mounted tree (`textContent`), not from the
## painted screen: at 80x20 the example stacks the tree above the text area
## and the tree fills the screen, so the text area is laid out below it
## (its golden snapshot, `tests/snapshots/examples/code_browser`, shows only
## the tree).

import std/[os, strutils, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/code_browser/code_browser

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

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
    check vm.selectedPath == root / "first.nim"
    check vm.content == "proc standInFirst() = discard"
    let shown = textContent(h.root)
    check "standInFirst" in shown
    check "standInSecond" notin shown
    check "fixtures/" in screenText(h)
    h.dispose()

  test "an unreadable file shows (unreadable)":
    let root = "/nonexistent-root"
    var files = standInCodeFiles(root, [(root / "a.txt", "text")])
    files.readText = proc(path: string): string =
      raise newException(IOError, "permission denied")
    let vm = newCodeBrowserVM(files)
    check vm.selectedPath == root / "a.txt"
    check vm.content == "(unreadable)"

  test "an empty directory selects nothing":
    let vm = newCodeBrowserVM(standInCodeFiles("/empty", []))
    check vm.treeRoot == "/empty"
    check vm.selectedPath == ""
    check vm.content == ""

  test "the default service is the disk at the bundled fixtures":
    let vm = newCodeBrowserVM()
    check vm.treeRoot == fixtureRoot()
    check vm.selectedPath.len > 0
    check vm.selectedPath.parentDir == fixtureRoot()
    check vm.content == readFile(vm.selectedPath)
