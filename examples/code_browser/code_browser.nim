## examples/code_browser/code_browser.nim — M27 demo: DirectoryTree
## paired with TextArea showing file contents.
##
## Demonstrates:
##   * `DirectoryTree` (M18) reading a real on-disk path
##   * a ViewModel that reads files through an injected service
##     (`CodeFiles`: `diskCodeFiles` for the real disk, `standInCodeFiles`
##     for tests)
##   * `TextArea` (M19) displaying plain text (no syntax highlighting —
##     M19's tree-sitter integration was deferred; plain text is the
##     contract).
##
## The example bundles a small fixture directory (`fixtures/`) so the
## binary works without network or external state. The selection
## handler isn't wired into the textarea here — keeping the bundle
## simple matters more for the snapshot test.
##
## DM-M2: composition root uses the `ui(r):` DSL — see
## `docs/dsl-pattern.md`. Structural divs use `tdiv(class=...)`,
## widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks`.

import std/os
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui

# ----------------------------------------------------------------------------
# Fixture path resolution. The example dir contains a bundled `fixtures/`
# tree we point the DirectoryTree at; falling back to the example dir
# itself if the fixture isn't present.
# ----------------------------------------------------------------------------

proc fixtureRoot*(): string =
  let here = currentSourcePath().parentDir
  let fx = here / "fixtures"
  if dirExists(fx): fx else: here

# ----------------------------------------------------------------------------
# The file service. The ViewModel reads the directory and the file it shows
# through this injected service, never from the disk itself, so a test (or
# a design tool) can hand it a stand-in with any files it likes.
# ----------------------------------------------------------------------------

type
  CodeFiles* = object
    ## What the code browser needs from a file system.
    root*: string
      ## The directory the browser shows.
    listFiles*: proc(dir: string): seq[string] {.closure.}
      ## The files (not directories) directly in `dir`, in listing order.
    readText*: proc(path: string): string {.closure.}
      ## The contents of `path`; raises `IOError` when it cannot be read.

proc diskCodeFiles*(root = fixtureRoot()): CodeFiles =
  ## The real file system, rooted at `root` (the bundled fixtures by
  ## default).
  proc listOnDisk(dir: string): seq[string] =
    for kind, path in walkDir(dir):
      if kind == pcFile: result.add path
  CodeFiles(
    root: root,
    listFiles: listOnDisk,
    readText: proc(path: string): string = readFile(path))

proc standInCodeFiles*(root: string;
                       files: openArray[(string, string)]): CodeFiles =
  ## A stand-in file system holding `files` (path, contents) under `root`,
  ## in the order given. Reading a path it does not hold raises `IOError`,
  ## as the disk does for an unreadable file.
  var paths: seq[string]
  var contents: seq[string]
  for (path, text) in files:
    paths.add path
    contents.add text
  proc listHeld(dir: string): seq[string] =
    if dir == root: paths else: @[]
  proc readHeld(path: string): string =
    let i = paths.find(path)
    if i < 0: raise newException(IOError, "cannot read " & path)
    contents[i]
  CodeFiles(root: root, listFiles: listHeld, readText: readHeld)

# ----------------------------------------------------------------------------
# ViewModel — minimal state: the tree root, and the current selection's
# content.
# ----------------------------------------------------------------------------

type
  CodeBrowserVM* = ref object
    treeRoot*: string
    selectedPath*: string
    content*: string

proc newCodeBrowserVM*(files: CodeFiles = diskCodeFiles()): CodeBrowserVM =
  ## Shows the first file of `files.root`, read through `files`.
  var initial = ""
  var initialPath = ""
  for path in files.listFiles(files.root):
    initialPath = path
    try:
      initial = files.readText(path)
    except IOError:
      initial = "(unreadable)"
    break
  CodeBrowserVM(treeRoot: files.root, selectedPath: initialPath,
                content: initial)

# ----------------------------------------------------------------------------
# Composition
# ----------------------------------------------------------------------------

proc buildCodeBrowserApp*(h: TerminalTestHarness; vm: CodeBrowserVM):
                         TerminalNode =
  let r = h.renderer
  let halfWidth = max(20, h.cols div 2 - 1)
  let viewport = h.rows - 2
  let textWidth = h.cols - halfWidth - 2
  let treePath = vm.treeRoot
  let textBody = vm.content

  result = ui(r):
    tdiv(class = "code-browser"):
      wDirectoryTree(r, treePath, halfWidth, viewport, bsRound)
      wTextArea(r, textBody, textWidth, viewport, bsRound, true)

proc mountCodeBrowser*(h: TerminalTestHarness;
                       files: CodeFiles = diskCodeFiles()): CodeBrowserVM =
  let vm = newCodeBrowserVM(files)
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    discard r
    buildCodeBrowserApp(h, vm))
  vm

when isMainModule:
  let h = newTerminalTestHarness(80, 20)
  let vm = mountCodeBrowser(h)
  echo "Code browser mounted, fixture = ", fixtureRoot()
  echo "Selected: ", vm.selectedPath
  echo "Content length: ", vm.content.len
  h.dispose()
