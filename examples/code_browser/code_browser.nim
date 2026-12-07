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
## binary works without network or external state. The ViewModel holds
## the selection in a signal and derives the text it shows with a memo;
## the text area follows it, so `select` repaints the right-hand pane.
## The tree's own cursor is not wired to `select` (see `sideBySide`: the
## panes take no keys in this layout).
##
## Layout: the tree on the left and the text area on the right, side by
## side in a horizontal `Container`, as in Textual's `code_browser.py`.
##
## DM-M2: composition root uses the `ui(r):` DSL — see
## `docs/dsl-pattern.md`. Structural divs use `tdiv(class=...)`,
## widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks`.

import std/[algorithm, os]
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui
import isonim/viewmodel
import isonim/core/[batch, computation, signals]

export viewmodel, signals, computation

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
      ## The browser shows the first of them on startup.
    readText*: proc(path: string): string {.closure.}
      ## The contents of `path`; raises `IOError` when it cannot be read.

proc diskCodeFiles*(root = fixtureRoot()): CodeFiles =
  ## The real file system, rooted at `root` (the bundled fixtures by
  ## default). It lists a directory's files sorted by name, as the
  ## `DirectoryTree` shows them.
  proc listOnDisk(dir: string): seq[string] =
    # `walkDir` yields entries in the file system's own directory order,
    # which differs between file systems and between checkouts of the
    # same tree (btrfs: creation order, tmpfs: newest first, ext4: hash
    # order), so the file shown on startup would depend on the host.
    # Sorting makes it the tree's first file everywhere.
    for kind, path in walkDir(dir):
      if kind == pcFile: result.add path
    result.sort()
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
# ViewModel — the tree root, the selected file, and the selected file's
# content.
# ----------------------------------------------------------------------------

type
  CodeBrowserVM* = ref object of ViewModel
    ## The code browser's state. `selectedPath` is written only by
    ## `select` (and the constructor); `content` is derived from it.
    files: CodeFiles
    treeRoot*: string
      ## The directory the tree shows (the file service's root).
    selectedPath*: Signal[string]
      ## The file shown in the text area; empty when there is none.
    content*: Memo[string]
      ## The selected file's contents, read through the file service;
      ## "(unreadable)" when it cannot be read, empty when nothing is
      ## selected.

proc readShown(files: CodeFiles; path: string): string =
  ## What the text area shows for `path` (see `content`).
  if path.len == 0: return ""
  try:
    files.readText(path)
  except IOError:
    "(unreadable)"

proc newCodeBrowserVM*(files: CodeFiles = diskCodeFiles()): CodeBrowserVM =
  ## Shows the first file of `files.root`, read through `files`, in its own
  ## reactive root (`withViewModel`).
  var initialPath = ""
  for path in files.listFiles(files.root):
    initialPath = path
    break
  withViewModel proc(dispose: proc()): CodeBrowserVM =
    let vm = CodeBrowserVM(files: files, treeRoot: files.root,
                           selectedPath: createSignal(initialPath),
                           disposeProc: dispose)
    vm.content = createMemo(proc(): string =
      readShown(vm.files, vm.selectedPath.val))
    vm

proc select*(vm: CodeBrowserVM; path: string) =
  ## Show `path` (read through the file service) in the text area.
  vm.selectedPath.val = path

# ----------------------------------------------------------------------------
# Composition
# ----------------------------------------------------------------------------

proc sideBySide(r: TerminalRenderer; cols, rows: int;
                left, right: TerminalNode; leftCols: int): ContainerWidget =
  ## A borderless horizontal `Container` `cols` x `rows` holding `left` in
  ## its first `leftCols` columns and `right` in the rest. The compositor
  ## lays the children of a plain `div` out top to bottom, so two panes
  ## only share rows inside a horizontal container. The container paints
  ## copies of the panes' rows, taken when it renders (on append, and on
  ## `renderTree` after a pane changed), and the panes' own nodes are not
  ## mounted under it, so they take no focus or keys; this example handles
  ## no input.
  r.setAttribute(left, "data-cell-width", $leftCols)
  r.setAttribute(right, "data-cell-width", $(cols - leftCols))
  result = newContainer(r, width = cols, viewportHeight = rows,
                        layout = clHorizontal)
  result.appendAll([left, right])

proc buildCodeBrowserApp*(h: TerminalTestHarness; vm: CodeBrowserVM):
                         TerminalNode =
  ## The tree in the left half of the screen and the text area in the
  ## right half, both framed and as tall as the screen. A pane's width
  ## and height passed to its widget are the inner ones: the round
  ## border adds one cell on every side. The text area follows
  ## `vm.content`; after it changes, the container takes a fresh copy of
  ## the panes' rows.
  let r = h.renderer
  let treeCols = h.cols div 2
  let textCols = h.cols - treeCols
  let viewport = max(1, h.rows - 2)
  let tree = wDirectoryTree(r, vm.treeRoot, max(1, treeCols - 2), viewport,
                            bsRound)
  let viewer = newTextArea(r,
                           text = untrack(proc(): string = vm.content.val),
                           width = max(1, textCols - 2),
                           viewportHeight = viewport, border = bsRound,
                           readOnly = true)
  let panes = sideBySide(r, h.cols, h.rows, tree, viewer.node, treeCols)
  createRenderEffect proc() =
    let shown = vm.content.val
    if viewer.text != shown:
      viewer.setText(shown)
      # `setText` leaves the cursor at the end; a newly shown file opens
      # at its top, as the first one does.
      viewer.moveCursorTo(Caret(line: 0, column: 0))
      panes.renderTree()

  result = ui(r):
    tdiv(class = "code-browser"):
      embedNode(panes.node)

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
  echo "Selected: ", vm.selectedPath.val
  echo "Content length: ", vm.content.val.len
  h.dispose()
