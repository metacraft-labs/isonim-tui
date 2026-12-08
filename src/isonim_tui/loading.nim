## isonim_tui/loading.nim
##
## The loading boundary for `TerminalRenderer`: the renderer's `Loading`
## component, a thin wrapper over `isonim/core/loading`, which holds the
## logic every renderer shares (see its module documentation): the fallback
## while a read under the boundary waits for a value, the content once it
## has one, the content kept while a new question for it is in flight, and a
## failure passed on to the enclosing error boundary.
##
## Imported on its own (it is not re-exported by `isonim_tui`), so an app
## that does not use a loading boundary does not carry it.
##
## .. code-block:: nim
##   import isonim_tui, isonim_tui/loading
##
##   # `vm.files` is an `AsyncValue[seq[string]]`; `read` waits while it
##   # has no answer, so the boundary shows "Loading…" until it has one.
##   Loading(r, panel,
##     proc(): TerminalNode =
##       let list = r.createElement("div")
##       createRenderEffect proc() =
##         r.setTextContent(list, vm.files.read().join("\n"))
##       list,
##     proc(): TerminalNode =
##       let note = r.createElement("span")
##       r.setTextContent(note, "Loading…")
##       note)
##
## The nodes land in the renderer's tree; the compositor paints whatever
## the tree holds at the next flush, so a screen shows the fallback or the
## content as the boundary last placed it. Not yet a stable API.

import isonim/core/loading
import ./renderer

export loading

proc Loading*(r: TerminalRenderer; parent: TerminalNode;
              body: proc(): TerminalNode;
              fallback: proc(): TerminalNode) =
  ## A loading boundary appended to `parent`: shows `fallback` while a read
  ## under `body` waits for a value (an async value's `read` while it is
  ## loading), and `body`'s content otherwise; a new question for an answer
  ## already shown keeps the content. A failure read under it goes to the
  ## enclosing error boundary. Call it under an owner; it ends with it. Not
  ## yet a stable API.
  loadingBoundary(body, fallback, placeIn(r, parent))
