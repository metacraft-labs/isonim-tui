# isonim-tui

Production terminal renderer for IsoNim. The follow-up to the demo-only
`isonim/src/isonim/renderers/terminal.nim` (now `terminal_demo.nim`),
this repo is the foundation of a full Textual-equivalent TUI runtime
landing across milestones M0-M27.

## What this library does (M0 surface)

`isonim-tui` provides:

- **Cell-grid primitives** (`Cell`, `Strip`, `ScreenBuffer`) — value
  types with cached display width and content hash for O(rows) diff on
  unchanged buffers. The compositor (M2/M8) consumes `diff` regions to
  emit minimal ANSI updates.
- **Production `TerminalRenderer`** that satisfies
  `checkRendererBackend[TerminalRenderer, TerminalNode]()`. Same
  RendererBackend surface as `MockRenderer`, the renamed demo
  `terminal_demo.TerminalRenderer`, and `WebRenderer` — so a
  renderer-agnostic component compiles unchanged across all four
  backends.
- **Value-typed events** (`TerminalEvent`, `KeyEvent`, `MouseEvent`) —
  shape parity with `isonim/src/isonim/web/dom_api.nim` so handler
  bodies stay portable.

Drivers (POSIX / Windows), compositor, layout, CSS engine, animation,
widgets — every later milestone builds on the M0 surface.

## Commands

```sh
just build           # repro build: the grammar archive + every suite, all points
just test            # repro test: every suite at orc release/debug/danger + HMR
just test-matrix     # the same matrix as `just test`, run directly with nim
just lint            # nim check + nixfmt --check
just format          # nimpretty + nixfmt
```

`just build` and `just test` run the Reprobuild graph in `repro.nim`, which
takes a RunQuota lease for each action. `repro.nim` models every suite of the
Justfile's `tests` list and refuses to evaluate when the two disagree, so a
new suite goes into both. A `tests/test_*.nim` file that cannot join that
list (the native-HMR suites need `-d:isonimHmr`) goes on a
`# tests-excluded: <path> — <recipe>; <why>` line above it instead, and the
recipe named there must run it; `tests/test_repo_requirements_justfile_recipes.nim`
fails on a file that is in neither. The recipes that still call `nim` and the C
toolchain directly (`grammars`, `_matrix` and the `test-*` matrix recipes,
`test-hmr`, `lint-nim`, the snapshot, real-terminal, sanitizer, valgrind and
Windows recipes) put the `{{rq}}` prefix from `runquota.just` in front of each
heavy command; it is empty where RunQuota is not installed.
`just test-runquota-bridge` checks that every one of them really takes a
lease.

Charter matrix recipes (CI runs each as a separate matrix cell):

```sh
just test-arc        # arc memory manager, all three modes
just test-orc        # orc memory manager, all three modes
just test-refc       # refc memory manager, all three modes
just test-asan       # AddressSanitizer (Linux/clang)
just test-ubsan      # UndefinedBehaviorSanitizer
just test-tsan       # ThreadSanitizer (local diagnostic, not a CI gate)
just test-lsan       # LeakSanitizer
just test-valgrind   # valgrind memcheck (local diagnostic, not a CI gate)
just test-all        # everything that runs on a Linux runner
```

Per repo-requirements §3 (build, test, lint, format with `fmt` alias,
bench, bench --quick, `t` short alias), `bump-version` and the
language-specific sub-recipes (`lint-nim`, `lint-nix`, `lint-markdown`,
`format-nim`, `format-nix`, `test-unit`, `test-integration`).

## Project structure

```text
src/
  isonim_tui.nim
  # public top-level - re-exports cells/events/renderer
  isonim_tui/cells.nim                 # Cell, Strip, ScreenBuffer + diff
  isonim_tui/events.nim
  # TerminalEvent, KeyEvent, MouseEvent (value types)
  isonim_tui/renderer.nim
  # TerminalRenderer (RendererBackend conformance)
tests/
  test_renderer_concept_conformance.nim
  # checkRendererBackend + cross-renderer counter
  test_threadvar_id_isolation.nim
  # 4 threads x 100 elements, no id collision
  test_strip_diff.nim                    # 1 / 5 / 2-disjoint diff regions
  test_screenbuffer_diff_empty.nim       # buf.diff(buf) == [] for any size
  test_repo_requirements_*.nim
  # flake / Justfile / .envrc / AGENTS.md / CI conformance
.github/workflows/ci.yml
  # lint, test, charter matrix, sanitizers, nix-build
flake.nix
  # nix devShell + checks (pre-commit via git-hooks.nix)
Justfile
  # build/test/lint/format + matrix + sanitizers
isonim_tui.nimble                        # single-source-of-truth version
```

## FastHTML Ask

`src/isonim_tui/fasthtml/` holds the FastHTML page support (`dom`,
`css`, `portable`, `forms`, `layout`) and, under `ask/`, the
`fasthtml-ask` app (`store` the on-disk protocol, `core` the shared state
and Undo Send window, `priority` session priority, boost and ranking,
`notify` the hook runner, `server` the web surface,
`tui` the terminal surface, `app` the loop). The CLI is
`tools/fasthtml_ask/fasthtml_ask.nim`; the user documentation is
`docs/fasthtml-ask.md`. `layout` is the only renderer the app calls: the
terminal view consumes its `Block`s, so a different FastHTML renderer
replaces that one module. In graphics mode (`--graphics`)
`layout.layoutPageHybrid` hands the content between controls to
`graphics.nim`, which draws it with the rich HTML renderer in `rich_html/`
(ported from Metacraft Labs' CodeTracer, MIT here; keep it generic) as
Kitty placeholders, Kitty placements, Sixel, iTerm2 or Unicode cells. The kit served to browsers is in
`src/isonim_tui/fasthtml/ask/kit/`; `feedback-client.js` implements the
same value typing as `forms.nim`, and `tests/fasthtml_fixtures/parity.html`
is checked against both. Keep everything here generic: the repository is
public.

Audio, video and SVG drawing are add-ons (FHA-AREQ24):
`fasthtml/capabilities.nim` is the boundary the core knows (handler types
and `FastHtmlCapabilities`, every handler `nil` by default), and
`fasthtml/addons/` holds `svg_resvg` (libresvg through `dlopen`), `audio`,
`video` and their shared `players` (exact-pid child processes) and
`media_probe`. No core module imports `addons/`; a client registers the
add-ons it wants (`tools/fasthtml_ask/fasthtml_ask.nim` registers all three,
`-d:fasthtmlNoSvg` / `NoAudio` / `NoVideo` leave one out).
`tests/test_fasthtml_minimal_no_addons.nim` proves a client without them
compiles none of it. `fasthtml/svg.nim` (core) is the safe SVG subset both
the validator and the SVG add-on enforce.

## Architectural decisions

- **Why isonim-tui doesn't reimplement signals.** The reactive core
  (`signals`, `computation`, `owner`, `effects`) lives in `isonim/`.
  `isonim-tui` consumes it as a sibling-repo dependency and is only
  responsible for the renderer + driver + widget tier. Forking the
  reactive core would force divergence across `isonim`, `isonim-tui`,
  `isonim-cocoa`, `isonim-gpui`, etc.
- **Why we use Yoga via FFI (M3).** Textual's CSS layout engine is a
  full Yoga-equivalent flexbox. We don't reimplement it; M3 binds Yoga
  through a thin C-FFI shim. Decision deferred from M0.
- **Where the no-mocks rule lives.** Charter-mandated: every test in
  this repo exercises the real renderer / cell types / driver. No
  fakes, no stubs. Synthetic input events at the OS boundary
  (`Pilot.press(...)`) and the `TestClock` are the only permitted
  fakes — both are real, isonim-canonical surfaces.
- **Cell primitives are value types only.** Charter §1: `Cell`,
  `Strip`, `ScreenBuffer`, every `Color`, and every event payload is a
  plain `object`. `ref object` is allowed in the renderer's element
  tree (mirrors `MockNode`) for ergonomic parity, not in the cell
  layer.
- **No raw `ptr` in the public API.** Use `openArray[T]`, `seq[byte]`,
  `string`, or typed handles.
- **Per-thread monotonic id counter.** The renderer's
  `nextTerminalNodeId` is a `{.threadvar.}`. The bug that motivated
  M0's demo-renderer rename was a plain `var` global there — when
  parallel test harnesses landed they would have aliased ids.
  `mock_dom.nim:40` had it right; we mirror that exactly.

## Coding conventions

- `--styleCheck:usages --styleCheck:error` is enforced — use `camelCase`
  identifiers. The Justfile bakes this into every nim invocation.
- Public types in `cells.nim` are value `object`s. `ref object` is
  forbidden in the cell-grid layer.
- Public APIs never expose raw `ptr`. Use `openArray[T]`, `seq[byte]`,
  `string`, or typed handles.
- `cast` is forbidden in the public API; use sparingly internally and
  justify each use in a comment.
- Every test is a real-stack integration test — no mocks. Tests
  exercise the real renderer / real cell types / (later) real ptys.

## Specs

The specifications and the milestone plan (M0 through M29, with its
memory-safety and testing-rigor charter) are maintained outside this
repository. What a contributor needs from them is stated here and in
the comments of the files concerned: the repo-level conformance rules
(flake, Justfile, .envrc, hooks, CI) are checked by the
`tests/test_repo_requirements_*.nim` tests, and the charter's test
matrix is the `charter-matrix` job in `.github/workflows/ci.yml`.

When user requests change the public API, update the spec in the same
change set.
