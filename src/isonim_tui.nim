## isonim-tui — production terminal renderer for IsoNim.
##
## Public top-level module. Re-exports the cell-grid primitives, the
## event types, the renderer backend, and (with M2) the headless
## driver / compositor / TerminalTestHarness / pilot / introspection
## API and the six snapshot encoders.

# The drivers read input on a dedicated thread and pass events to the
# application over a `system.Channel`, so the library needs threads by
# design. Fail here, with a message that says so, instead of in the
# middle of `system.Channel` or `createThread`.
when not compileOption("threads"):
  {.error: "isonim-tui requires --threads:on".}

import isonim_tui/cells
import isonim_tui/events
import isonim_tui/renderer
import isonim_tui/event_dispatch
import isonim_tui/text/width
import isonim_tui/text/ansi
import isonim_tui/text/content

# M2 surface
import isonim_tui/drivers/driver
import isonim_tui/drivers/headless_driver
import isonim_tui/compositor
import isonim_tui/overlay
import isonim_tui/caret
import isonim_tui/testing/introspection
import isonim_tui/testing/harness
import isonim_tui/testing/pilot
import isonim_tui/testing/snapshot/plaintext as snapPlain
import isonim_tui/testing/snapshot/ansi as snapAnsi
import isonim_tui/testing/snapshot/cellmap as snapCellmap
import isonim_tui/testing/snapshot/svg as snapSvg
import isonim_tui/testing/snapshot/annotated_svg as snapAnnotatedSvg
import isonim_tui/testing/snapshot/treedump as snapTreedump
import isonim_tui/testing/snapshot/runner as snapRunner
import isonim_tui/testing/snapshot/timeline as snapTimeline

# M25 surface — recording / replay / time-travel / assertions
import isonim_tui/testing/recording_types as recordingTypes
import isonim_tui/testing/recorder as recorderMod
import isonim_tui/testing/replayer as replayerMod
import isonim_tui/testing/assertions as assertionsMod

# M3 surface — layout
import isonim_tui/layout/terminal_layout
import isonim_tui/layout/vertical
import isonim_tui/layout/horizontal
import isonim_tui/layout/grid
import isonim_tui/layout/stream
import isonim_tui/layout/dock
import isonim_tui/layout/arrange

# M4 surface — input parser (adapter over nim-termctl's L3 byte parser)
import isonim_tui/input/parser as inputParser
import isonim_tui/input/keymap as inputKeymap

# M5 surface — TCSS engine (tokenize, parse, match, cascade, cache)
import isonim_tui/css/css as cssEngine

# M6 surface — theming (Color, ColorSystem, Theme, runtime switching)
import isonim_tui/theme as themeEngine

# M5/M6 delivery surface — the style engine that materialises cascade
# output into the inline style table the compositor paints from. Without
# it the whole TCSS engine above is computable but unreachable: nothing
# on a painting path ever called it.
import isonim_tui/style_engine as styleEngineMod

# M7 surface — animation engine (easing curves, animator, scalar/colour blends)
import isonim_tui/animation/easing as animEasing
import isonim_tui/animation/animator as animAnimator
import isonim_tui/animation/scalar as animScalar

# M9 surface — production POSIX driver. Imported behind
# `when not defined(windows)` because the implementation consumes the
# POSIX half of nim-termctl (raw mode, alt-screen, SIGWINCH self-pipe).
# The Windows analogue lands as M10's `windows_driver.nim`.
#
# Both drivers below read input on a thread of their own and hand events
# to the caller through a `Channel`, so they exist only in a
# `--threads:on` build. A `--threads:off` build of the umbrella leaves
# them out, so that code which uses the rest of the library (a renderer,
# the test harness) still compiles; importing either driver directly
# without threads stops with a message saying so.
when not defined(windows) and compileOption("threads"):
  import isonim_tui/drivers/posix_driver as posixDriverMod
  # M26 surface — packet driver for the optional serve-as-browser path.
  # Same `Driver` concept; emits `D`/`M`/`P` packets over stdio so a
  # host websocket server can bridge to a browser-side xterm.js.
  import isonim_tui/drivers/web_driver as webDriverMod

# M10 surface — production Windows driver. Imported behind
# `when defined(windows)` because the implementation reaches into the
# Win32 Console API (ReadConsoleInputW, SetConsoleCtrlHandler) and the
# Windows half of nim-termctl. The POSIX analogue is M9's
# `posix_driver.nim`.
when defined(windows):
  import isonim_tui/drivers/windows_driver as windowsDriverMod

# M11 surface — Tier-1a widget set (Static, Label, Container,
# Placeholder, Rule). The widget tree is built through the same
# renderer / compositor / cells pipeline so widgets compose cleanly
# with the M5/M6 cascade and the M8 layered compositor.
#
# M12 extends the same module with the Tier-1b interactive widgets
# (Button, Switch, Checkbox, RadioButton, RadioSet) plus the focus
# manager at `isonim_tui/focus/manager`.
import isonim_tui/widgets as tier1Widgets
import isonim_tui/focus/manager as focusManagerMod

# M15 surface — workers (background tasks, cooperative cancellation,
# per-harness manager, `{.work.}` decorator).
import isonim_tui/worker/worker as workerMod
import isonim_tui/worker/manager as workerManagerMod
import isonim_tui/worker/decorator as workerDecoratorMod

# M16 surface — command palette (fuzzy matcher + Provider system).
import isonim_tui/command/fuzzy as fuzzyMod
import isonim_tui/command/palette as paletteMod

# M19 follow-up surface — tree-sitter syntax highlighting for the
# TextArea widget. The FFI module ports the codetracer pattern; the
# highlighter walks the parse tree and projects spans onto per-line
# cluster-indexed `Highlight` runs that the existing rendering path
# consumes unchanged.
import isonim_tui/syntax/treesitter_ffi as tsFfi
import isonim_tui/syntax/highlighter as tsHighlighter

# NH-M1 surface — the reactive root entry point (`renderTui`). Lives in its
# own module so consumers that only need the mount seam can import
# `isonim_tui/reactive_root` without dragging in the tree-sitter grammar
# archive this aggregate module links.
import isonim_tui/reactive_root as reactiveRootMod

export cells, events, renderer, event_dispatch
export width, ansi, content
export driver, headless_driver, compositor, overlay, caret
export introspection, harness, pilot
export snapPlain, snapAnsi, snapCellmap, snapSvg, snapAnnotatedSvg
export snapTreedump, snapRunner, snapTimeline
export recordingTypes, recorderMod, replayerMod, assertionsMod
export terminal_layout, vertical, horizontal, grid, stream, dock, arrange
export inputParser, inputKeymap
export cssEngine
export themeEngine
export styleEngineMod
export animEasing, animAnimator, animScalar
when not defined(windows) and compileOption("threads"):
  export posixDriverMod
  export webDriverMod
when defined(windows):
  export windowsDriverMod
export tier1Widgets
export focusManagerMod
export workerMod, workerManagerMod, workerDecoratorMod
export fuzzyMod, paletteMod
export tsFfi, tsHighlighter
export reactiveRootMod
