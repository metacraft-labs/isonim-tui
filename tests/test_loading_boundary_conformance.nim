## The loading boundary's conformance suite
## (`isonim/testing/loading_boundary_conformance`) run against
## `TerminalRenderer` and its `Loading` (`isonim_tui/loading`). It checks
## the boundary by what it puts in the renderer's own tree: fallback while a
## value has no answer, content once it has, content kept for a re-ask,
## failures passed to the error boundary, nesting, a read in the body
## itself, and nothing written after disposal.
##
## MOCK POLICY (workspace rule: every mock justified in the header). No
## mocks: the renderer, its `Loading`, the async value, the reactive core
## and the boundaries are the real ones. The suite's service is a stream
## answered by timers on the nim-everywhere clock, driven by
## `FakeAsyncContext` (installed by the suite), so the test chooses when
## each value answers.
##
## Server rendering and hydration do not apply: this renderer neither
## renders on a server nor hydrates.

import isonim/testing/loading_boundary_conformance
import isonim_tui/renderer
import isonim_tui/loading

loadingBoundaryConformance("TUI", TerminalRenderer(), Loading,
  proc(node: TerminalNode): string = textContent(node))
