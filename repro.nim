## Complete TUI corpus: every suite in the ``Justfile``'s ``tests`` list is
## modelled, in each of the three profiles the former ``just test`` ran.
## Historical rollout notes below describe earlier, smaller subsets and their
## since-corrected exclusions; they are not current acceptance exceptions.
## All existing actions/flags/platform guards remain.
##
## **This graph is what ``just build`` and ``just test`` run** (they are
## ``repro build`` and ``repro test``, so every compile and every test run
## takes a RunQuota lease through the engine). It therefore carries every leg
## the direct recipes ran, and must keep doing so:
##
## * ``just test`` was ``test-orc`` + ``test-hmr``: ``_matrix orc release
##   on``, ``_matrix orc debug on`` and ``_matrix orc danger on`` over the
##   ``Justfile``'s ``tests`` list, then the two native-HMR suites
##   (``test_native_hmr_tui``, ``test_tui_reconciler_identity``) with
##   ``-d:isonimHmr`` at the release point. Every suite in ``tuiTestSpecs``
##   has a build/execute pair per profile (``matrixProfiles`` below): the
##   release pair keeps the binary ``build/test-bin/<stem>`` and its action
##   ids, debug and danger add ``_debug`` / ``_danger`` to both. The HMR
##   suites are ``hmrSuites``.
## * ``just build`` was ``grammars`` and then a release compile of every
##   suite. The graph's ``isonim-tui.grammars.*`` edges build the same
##   grammar archive, and every compile runs after them.
## * The style gate (``--styleCheck:usages --styleCheck:error``, the
##   ``Justfile``'s ``nim-flags``) is not a flag of the typed ``nim c``
##   calls, so it lives in ``config.nims``, which every compile in this graph
##   reads.
##
## Reprobuild project file for isonim-tui.
##
## **Typed-Cross-Project-Deps rollout — the IsoNim TERMINAL renderer, a
## multi-sibling Nim CONSUMER (SC-11 develop-mode from-source sibling
## consumption).** ``isonim-tui`` is the production Textual-equivalent TUI
## runtime + ``TerminalRenderer`` ``RendererBackend`` for IsoNim. Its
## ``src/isonim_tui`` + ``src/isonim_tui/**`` module tree consumes FOUR
## landed workspace Nim-library producers from source at build time:
##
##   * ``isonim`` — the isomorphic reactive UI framework. The umbrella
##     ``src/isonim_tui.nim`` transitively ``import``s
##     ``isonim/layout/yoga_bindings`` (via ``layout/terminal_layout``),
##     ``isonim/core/*``, ``isonim/renderers/*`` etc. Producer:
##     ``isonim/repro.nim`` → ``library isonim`` (exported path ``src``).
##   * ``nim-termctl`` — the byte-level xterm/Kitty input parser (M4). The
##     input adapter (``src/isonim_tui/input/``) + the POSIX driver consume
##     ``nim_termctl/*``. Producer: ``nim-termctl/repro.nim`` →
##     ``library nim_termctl`` (exported path ``src``).
##   * ``nim-pty`` — the pseudo-terminal library (M9). The
##     ``test_posix_driver_*`` real-pty tests and the PosixDriver case of
##     ``test_graphics_integration`` open real ptys via
##     ``nim_pty`` to drive the ``PosixDriver`` against simulated terminal
##     I/O. Producer: ``nim-pty/repro.nim`` → ``library nim_pty`` (exported
##     path ``src``).
##   * ``nim-everywhere`` — the cross-target platform seam isonim's reactive
##     core pulls in transitively (``isonim/core/platform`` →
##     ``import nim_everywhere/platform``). Producer:
##     ``nim-everywhere/repro.nim`` → ``library nim_everywhere``.
##
## The repo's ``config.nims`` / ``Justfile`` resolve these with hardcoded
## ``--path:../isonim/src --path:../nim-termctl/src --path:../nim-pty/src
## --path:../nim-everywhere/src`` literals. This recipe expresses each the
## reprobuild-native way instead: ``uses: "<sibling>"`` names each PRODUCER
## project by its workspace directory name; reprobuild builds each from
## source (its ``library`` edge) and threads its ``src/`` root onto this
## repo's ``nim c --path:`` via the SC-11 ``nimPathDirs`` aux channel
## (Cross-Repo-Source-Consumption.md §4.2a) — replacing the hardcoded path
## literals. Editing a sibling's ``src/`` invalidates + rebuilds this
## repo's affected test compiles. Mirrors the landed sibling consumer
## recipes ``isonim-freya/repro.nim`` + ``isonim-gpui/repro.nim`` (``uses:
## "isonim"`` + ``uses: "nim-everywhere"``), extended here with the two
## additional terminal-stack siblings (``nim-termctl`` + ``nim-pty``).
##
## All four siblings are in the rollout's AVAILABLE set (each ships a
## landed ``repro.nim`` with a ``library`` export), so this is proper SC-11
## develop-mode consumption — NOT a SKIP and NOT a hardcoded path.
##
## **Third-party deps (NOT ``uses:``).** isonim's SSR-adjacent reactive
## core transitively pulls in two status-im workspace source trees —
## ``../nim-faststreams`` (the isonim nimble ``requires "faststreams"`` dep)
## and ``../nim-stew`` — exactly as isonim's own build resolves them. These
## are THIRD-PARTY upstreams EXCLUDED from the rollout (no ``repro.nim``
## ``library`` export), so they are NOT ``uses:`` sibling-from-source edges:
## they are threaded via each edge's ``paths:`` slot the way the repo's own
## ``config.nims`` treats them (matching ``isonim-freya/repro.nim``). The
## tree-sitter RUNTIME (``-ltree-sitter``, baked into
## ``src/isonim_tui/syntax/treesitter_ffi.nim`` via ``{.passl.}``) is a
## SYSTEM library supplied by the nix dev shell (``flake.nix`` buildInputs);
## its grammar C sources (``codetracer/libs/tree-sitter-{nim,aiken}/src``)
## are ``{.compile.}``d directly by that FFI module. Neither is a reprobuild
## edge — both are provisioned by the ``nix develop`` environment the engine
## runs under (``defaultToolProvisioning "path"``).
##
## A Mode 1 / Mode 3 hybrid (a convention-driven package that also declares
## explicit edges) modelled on the
## canonical Nim-consumer recipes ``isonim-freya/repro.nim`` +
## ``isonim-gpui/repro.nim`` and the leaf ``nim-libvterm/repro.nim`` /
## ``nim-pty/repro.nim`` two-edge test template:
##
## * Declares the toolchain floor via ``uses:`` (``nim`` + ``gcc``) plus the
##   four sibling ``uses:`` edges. Mirrors the nimble file's
##   ``requires "nim >= 2.0.0"`` + ``requires "isonim"`` +
##   ``requires "nim_termctl"``.
## * Declares ``library isonim_tui`` — the importable ``src/`` tree (so a
##   downstream repo — e.g. ``isonim-examples`` — can consume this renderer
##   via ``uses: "isonim-tui"``; see the PASS-2 cycle-break note below). The
##   exported path is ``src`` (convention default). The importable umbrella
##   is ``src/isonim_tui.nim`` (consumers ``import isonim_tui``).
## * Emits, per HEADLESS-runnable test file in the ``Justfile`` ``tests``
##   list, a BUILD edge (``buildNimUnittest.build``) that compiles
##   ``build/test-bin/<stem>`` and an EXECUTE edge (``edge.testBinary.run``)
##   that runs it — the two-edge test template: compile once, run as a
##   separate edge, so a re-run needs no rebuild. BUILD
##   halves collect into ``test-builds``; EXECUTE halves into ``test`` so
##   ``repro build test`` / ``repro test`` materialise the runnable closure
##   (each execute edge transitively depends on its build edge).
##
## **Compile profile.** Each edge reproduces one point of the ``Justfile``'s
## ``_matrix`` — ``nim c … --mm:orc -d:<profile> --threads:on`` with
## ``nim-flags``. ``--mm:orc`` via ``mm:``; ``-d:release`` / ``-d:debug`` /
## ``-d:danger`` via ``defines:``; ``--threads:on`` via ``threadsOn`` (the
## wrapper default). ``paths = @["src", "tests",
## "../nim-faststreams", "../nim-stew"]`` supplies this repo's own two roots
## plus the two THIRD-PARTY status-im trees; the FOUR sibling ``src`` roots
## (isonim / nim-termctl / nim-pty / nim-everywhere) are threaded off the
## ``uses:`` ``nimPathDirs`` channel, not spelled here. The ``--styleCheck``
## gate comes from ``config.nims`` (see the top of this file).
##
## **Real-pty serialisation (M9).** The five ``test_posix_driver_*`` tests
## fork a child + open a real pty. Run in parallel with the whole corpus
## under a saturated host their child fork+exec timing degrades, so they are
## assigned a capacity-1 build pool (``isonim-tui.serial``) via
## ``pool = "isonim-tui.serial"`` on their EXECUTE edges — the reprobuild-
## native way to SERIALISE resource-contending tests WITHOUT touching any
## assertion (nothing skipped or weakened, only scheduled). They also need
## ``-lutil`` on Linux only (glibc splits ``openpty``/``forkpty`` into
## ``libutil``), threaded via ``extraPassL = @["-lutil"]`` on their BUILD
## edges. Both facts are per-spec flagged on the ``PosixDriverSpec`` fields.
## ``test_graphics_integration`` carries the same flag: its PosixDriver
## case opens a real pty with ``openpty`` and reads the master on a drain
## thread while waiting on focus events within a deadline, so it needs the
## same link flag and the same scheduling.
##
## **Windows-driver tests (M10).** The six ``test_windows_driver_*`` /
## ``test_widget_set_snapshot_windows`` files carry ``when defined(windows)``
## guards: on this Linux host they compile to a "skipped" ``unittest`` suite
## (a real compile — the Linux matrix catches Windows-side scaffolding
## regressions) and self-``skip()`` at RUNTIME, exiting 0. They are kept as
## unconditional edges (compiled + run WITHOUT ``-d:windows``); the guards
## make them exit 0 here. NOT dropped, NOT gated out. Verified: a direct
## ``nim c -r`` sweep of each yields ``[SKIPPED] … RC=0``.
##
## **Not modelled (correct omissions, NOT deferrals):** the
## ``tests/real_terminal/*`` suite is NOT in the default ``Justfile``
## ``tests`` list (it is its own ``test-real-terminal`` recipe, ~10x slower,
## needs TermAssert + a real pty/libvterm/X11 stack) → no edge. The charter
## matrix / sanitizer / valgrind recipes (``test-arc`` / ``test-asan`` / …)
## are alternate configurations of the SAME test list, not additional tests
## → the three orc points ``just test`` ran stand in for them.
##
## ==========================================================================
## PASS-2 — isonim-examples landed: 1 task_app test modelled, 3 still deferred
## ==========================================================================
##
## isonim-tui and ``isonim-examples`` are MUTUALLY RECURSIVE at the TEST
## level: isonim-tui's ``task_app`` tests import ``task_app/main_tui`` /
## ``task_app/main_web`` (which live in the ``isonim-examples`` sibling and
## themselves ``import isonim_tui``), while isonim-examples' tests import
## ``isonim_tui``. Neither can land fully first. The sanctioned resolution
## (identical to the earlier render-serve↔isonim cut in this campaign) was a
## documented TWO-PASS cycle-break:
##
##   * **PASS 1 (landed at ``4c0826e``):** landed ``library isonim_tui`` +
##     EVERY headless test in the ``Justfile`` ``tests`` list EXCEPT the four
##     that pull the ``isonim-examples`` ``task_app`` roots. The library src
##     compiles with only ``uses: isonim + nim-termctl + nim-pty +
##     nim-everywhere`` (it does NOT import isonim-examples), which UNBLOCKED
##     isonim-examples.
##   * **PASS 2 (THIS recipe):** isonim-examples has landed its ``repro.nim``
##     with a ``library isonim_examples`` export. Of the four previously
##     deferred edges, ONE is now modelled
##     (``test_task_app_shared_vm_byte_identical``, a RUNTIME file-reader that
##     passes green — ``[OK]`` / RC=0). The other THREE cannot be modelled
##     without a product rewrite: they call the SYNCHRONOUS demo API
##     (``newTaskAppVM()`` no-arg + ``rerender(vm)`` + ``vm.tasks.val``) that
##     the landed isonim-examples DELETED in its EX-M17 async-VM redesign, so
##     they fail to COMPILE against the current demo tree. They are DEFERRED
##     (not disabled, not weakened) with grounded reasons below.
##
## **Why ``paths:``, not a ``uses: "isonim-examples"`` edge.** isonim-examples
## declares its library with ``exportedPath: "."`` — the repo ROOT, since its
## demo modules live under ``task_app/`` and there is no ``src/`` directory.
## The SC-11 ``uses:`` develop-mode channel that carries the four
## library-sibling renderer deps CANNOT carry a repo-root-exported library
## here: the consumed producer's declared ``exportedPath`` does not survive
## into the resolved producer interface's Nim source-root splice (it arrives
## empty and defaults to the ``src`` convention), so a ``uses:`` edge resolves
## to a non-existent ``../isonim-examples/src`` and the cross-repo splice
## aborts with "nothing to splice onto PATH or the aux channels" — a hard
## build failure (root-caused: the DSL ``packageLiteral`` codegen omits the
## library ``exportedPath`` field). The reprobuild-native fallback — and
## exactly what this repo's own ``config.nims`` / ``Justfile`` already do
## (``--path:../isonim-examples``) — is to thread ``../isonim-examples`` onto
## the modelled task_app edge's ``paths:`` slot, the SAME mechanism the two
## THIRD-PARTY status-im trees (``../nim-faststreams`` / ``../nim-stew``) use.
## No producer sub-build of isonim-examples runs, which also sidesteps the
## build-level near-cycle (isonim-examples ``uses: "isonim-tui"``).
##
## The four PASS-2 tests, with per-test status (grep-verified: these are
## EXACTLY the ``Justfile`` ``tests`` entries that transitively reach
## ``../isonim-examples/task_app`` — no ``settings_app`` parity test imports
## a main root, and no other test references ``isonim-examples``):
##
##   1. ``test_task_app_shared_vm_byte_identical.nim`` — **MODELLED (green).**
##      RUNTIME: reads ``../../isonim-examples/task_app/{core,tui,web}/*.nim``
##      via ``fileExists`` / ``readFile`` to assert the shared Layer-3 VM /
##      Layer-2 view are byte-identical across targets. It does NOT
##      COMPILE-import ``task_app`` (no removed API), so it builds + runs to
##      exit 0 against the landed isonim-examples tree. Verified ``[OK]``.
##   2. ``test_task_app_tui_snapshot_five_states.nim`` — **DEFERRED (stale API).**
##      ``import task_app/main_tui`` then calls ``newTaskAppVM()`` +
##      ``rerender(vm)`` + ``vm.tasks.val`` — the pre-EX-M17 SYNCHRONOUS demo
##      API. isonim-examples removed it (``leaves.nim`` docstrings: "there is
##      no public ``rerender(vm)`` proc; VM mutations propagate via
##      ``createRenderEffect`` / ``forEachKeyed``"; the async VM now needs
##      ``newTaskAppVM(db)`` + ``drv.flush()``). Fails to compile:
##      ``undeclared identifier: 'rerender'`` (and the tui leaves also now
##      import ``isonim_render_serve/element_tree_attrs``). The canonical
##      updated equivalents already live in isonim-examples' OWN test suite
##      (``tests/test_web_target_compiles.nim`` etc., using the async driver).
##   3. ``test_task_app_pilot_drive_real_stack.nim`` — **DEFERRED (stale API).**
##      Same removed ``newTaskAppVM()`` / ``rerender`` / ``vm.tasks.val`` API.
##   4. ``test_task_app_web_target_compiles.nim`` — **DEFERRED (stale API).**
##      Same removed API (``rerender`` undeclared).
##
## Fixing tests 2-4 = rewriting each against isonim-examples' EX-M17 async
## driver contract (``FakeAsyncContext`` + ``AsyncDriver`` + ``drv.flush()``,
## whose test helper ``async_drive.nim`` lives in the read-only
## isonim-examples repo), effectively re-deriving tests the canonical repo
## already owns. That is a product change out of scope for this recipe — the
## three edges are re-modelled once these isonim-tui demo tests are refreshed
## to the effect-driven API. This is a documented deferral, NOT a weakening:
## no test is disabled in the repo and no assertion is touched.
##
## (A previously-flagged second red — ``test_textual_compat``'s
## ``m23_progress_gradient`` snapshot mismatch — was a genuine STALE golden:
## the port's ``barColor`` (``#99dd55``) is now correctly threaded through the
## ``ui()`` DSL wrapper and rendered, but the golden predated that. It is fixed
## by a committed golden refresh and IS modelled below.)
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + ``gcc`` (+ the
## ``tree-sitter`` system lib on the linker path) on the environment, so the
## weak-local PATH resolver is the right default. It is also required for the
## ``uses:`` declarations to resolve at all ("typed tool provisioning is
## required for uses declarations").

import std/[os, strutils]
import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge and the ``edge.testBinary.run(...)``
# UFCS dispatch for the EXECUTE edges. It re-exports ``repro_project_dsl`` so
# the import order is unimportant. Like the other consumer sibling recipes
# this file does NOT import ``ct_test_runner_install`` (engine-coupled,
# reprobuild-internal): the execute edges route through the engine's default
# direct-binary runner (run the binary, key on exit status), which is exactly
# the exit-0 verification this corpus needs — Nim ``unittest`` prints per-suite
# results and exits non-zero on failure.
import ct_test_nim_unittest
# ``ar`` is not among the automatically imported tool wrappers.
import repro_dsl_stdlib/packages/binutils
import repro_dsl_stdlib/operations/pinned_fetch

# Capacity-1 pool name that serialises the real-pty M9 tests (see the
# real-pty note in the module docstring).
const serialPool = "isonim-tui.serial"

type
  TuiTestSpec = object
    ## One entry per HEADLESS-runnable test file in the ``Justfile``
    ## ``tests`` list. ``stem`` is the ``tests/<stem>.nim`` source /
    ## ``build/test-bin/<stem>`` output basename. ``realPty`` marks the
    ## tests that open a real pty (the M9 ``test_posix_driver_*`` tests and
    ## ``test_graphics_integration``) and need ``-lutil`` + the serial pool.
    ## ``extraPaths`` carries additional ``nim c --path:`` roots — used only by
    ## the modelled PASS-2 M22 ``task_app`` byte-identity test to thread
    ## ``../isonim-examples`` (see the "Why ``paths:``" note in the module
    ## docstring); empty for every other entry.
    stem: string
    realPty: bool
    extraPaths: seq[string]
    runtimeInputs: seq[string]
    mutableGitState: bool
    compilerLocality: bool

proc spec(stem: string; realPty = false;
          extraPaths: seq[string] = @[];
          runtimeInputs: seq[string] = @[];
          mutableGitState = false;
          compilerLocality = false): TuiTestSpec =
  TuiTestSpec(stem: stem, realPty: realPty, extraPaths: extraPaths,
    runtimeInputs: runtimeInputs, mutableGitState: mutableGitState,
    compilerLocality: compilerLocality)

# The complete Justfile ``tests`` corpus: one entry per file. Keep it equal
# to that list: the ``static:`` check after it fails this recipe when a suite
# is in one and not in the other, because a suite missing here would silently
# lose all three of the runs ``just test`` gives it, and the repro CI legs
# would never build or run it.
const tuiTestSpecs: seq[TuiTestSpec] = @[
  # ---- M0 renderer / cell primitives ----
  spec("test_renderer_concept_conformance"),
  # Re-included (FUP-C): ``test_threadvar_id_isolation`` previously
  # INTERMITTENTLY SIGSEGV'd under the monitor shim's thread-local
  # interception. Root-caused to the shim's anonymous-mmap ownership table
  # being a process-global ``seq`` reallocated from multiple host threads
  # under ``--mm:orc`` (cross-thread free of a chunk owned by another
  # thread's region → corrupt free-list). Fixed in io-mon by making the
  # table a fixed-capacity POD array with no hot-path allocation; this
  # 4-thread {.threadvar.} stress test is now stable across ≥20 monitored
  # runs.
  spec("test_threadvar_id_isolation"),
  spec("test_strip_diff"),
  spec("test_screenbuffer_diff_empty"),
  spec("test_cell_value_semantics"),
  spec("test_screenbuffer_resize_and_mutation"),
  # ---- repo-requirements conformance ----
  spec("test_repo_requirements_envrc"),
  # Reads the committed symlink entry with ``git ls-files`` / ``cat-file``
  # (Nim's ``expandSymlink`` is a no-op on Windows).
  spec("test_repo_requirements_agents_md_symlinks", mutableGitState = true,
       runtimeInputs = @[".git"]),
  # Reads the Justfile and lists ``tests/`` when it runs: a suite file in
  # neither the ``tests`` list nor a ``# tests-excluded:`` line fails it, so
  # either one changing must re-run it rather than reuse a cached pass.
  spec("test_repo_requirements_justfile_recipes",
       runtimeInputs = @["Justfile", "tests"]),
  spec("test_repo_requirements_ci_yaml"),
  spec("test_repo_requirements_flake"),
  # Builds and runs a probe with the ``test-ubsan`` recipe's literal flags:
  # it reads the Justfile and the ignorelist and spawns ``nim`` and clang.
  spec("test_ubsan_fatal", compilerLocality = true,
       runtimeInputs = @["Justfile", "tests/ubsan-function.ignorelist"]),
  # ---- text / grapheme / width ----
  spec("test_grapheme_cluster_corpus"),
  spec("test_grapheme_width_emoji_zwj"),
  spec("test_sgr_minimal_transition"),
  spec("test_sgr_truecolor"),
  spec("test_sgr_underline_color"),
  spec("test_sgr_attribute_and_escape_codes"),
  spec("test_content_word_wrap_grapheme_aware"),
  spec("test_ambiguous_width_default_narrow"),
  spec("test_content_basics"),
  # ---- harness / pilot / introspection ----
  spec("test_headless_capture_static_real_stack"),
  spec("test_harness_isolation_parallel"),
  spec("test_pilot_press_full_chain"),
  spec("test_pilot_type_emits_per_character_events"),
  spec("test_pilot_waitfor_uses_virtual_clock"),
  spec("test_findbyid_and_dumptree"),
  spec("test_eventlog_records_in_order"),
  # ---- snapshot machinery ----
  spec("test_snapshot_six_formats_recorded"),
  spec("test_snapshot_html_report_on_failure"),
  spec("test_snapshot_record_mode"),
  spec("test_snapshot_stable_across_runs"),
  # ---- layout / yoga / grid ----
  spec("test_layout_cell_snap_integer_real_yoga"),
  spec("test_layout_cell_snap_distributes_error"),
  spec("test_layout_grid_three_columns_with_gap"),
  spec("test_css_grid_size_parses"),
  spec("test_css_grid_track_resolver"),
  spec("test_css_grid_placement"),
  spec("test_grid_column_span"),
  spec("test_grid_widget_render"),
  spec("test_grid_widget_auto_columns"),
  spec("test_grid_widget_auto_rows"),
  spec("test_container_horizontal_lays_out_left_to_right"),
  spec("test_dock_pinned_left"),
  spec("test_double_width_text_reserved_correctly"),
  spec("test_layout_reflow_delta"),
  spec("test_layout_engine_shared_with_cocoa"),
  # ---- input parsing ----
  spec("test_input_simple_keys_corpus"),
  spec("test_input_mouse_sgr_corpus"),
  spec("test_input_partial_sequence"),
  spec("test_input_bracketed_paste"),
  spec("test_input_kitty_protocol"),
  spec("test_input_in_band_resize"),
  spec("test_input_reissue_on_overlength"),
  spec("test_input_grapheme_cursor"),
  spec("test_input_password_mask"),
  spec("test_input_selection_keybindings"),
  spec("test_input_typing_and_cursor"),
  # ---- CSS engine ----
  spec("test_css_tokenize_real_textual_corpus"),
  spec("test_css_parse_real_textual_corpus"),
  spec("test_css_match_specificity_corpus"),
  spec("test_css_cascade_full_chain"),
  spec("test_css_pseudo_state_focus_repaints"),
  spec("test_css_styles_cache_invalidation"),
  spec("test_css_tailwind_compat"),
  spec("test_css_error_recovery"),
  spec("test_css_extended_properties"),
  # ---- color system ----
  spec("test_color_parse_corpus"),
  spec("test_color_blend_gamma_correct"),
  spec("test_colorsystem_luminosity_spread"),
  spec("test_textual_dark_byte_identical"),
  spec("test_runtime_theme_switch"),
  spec("test_at_dark_at_light_full_app"),
  spec("test_isonim_theme_token_compat"),
  # ---- animation ----
  spec("test_easing_byte_parity"),
  spec("test_animator_full_chain"),
  spec("test_animation_cancellation"),
  spec("test_animation_pilot_wait_for_animation"),
  spec("test_color_blend_in_animation"),
  # ---- compositor ----
  spec("test_compositor_idle_no_writes"),
  spec("test_compositor_single_cell_diff"),
  spec("test_compositor_overlay_layer"),
  spec("test_compositor_strip_cache_hit"),
  spec("test_compositor_ambiguous_width_policy"),
  spec("test_compositor_grapheme_continuation"),
  spec("test_segment_dedup"),
  # ---- M9 real-pty POSIX driver (serialised + -lutil) ----
  spec("test_posix_driver_real_pty", realPty = true),
  spec("test_posix_driver_resize_real", realPty = true),
  spec("test_posix_driver_mouse_real", realPty = true),
  spec("test_posix_driver_panic_restores_terminal", realPty = true),
  spec("test_posix_driver_sigterm_clean_exit", realPty = true),
  # ---- M10 Windows driver (self-skip on Linux via when defined(windows)) ----
  spec("test_windows_driver_keys_round_trip"),
  spec("test_windows_driver_resize"),
  spec("test_widget_set_snapshot_windows"),
  spec("test_windows_driver_ctrl_c_clean_exit"),
  spec("test_windows_driver_alt_screen"),
  spec("test_windows_driver_vt_input"),
  # The key-record decoder is pure Nim and runs on every host.
  spec("test_windows_key_decoder"),
  # ---- widgets ----
  spec("test_static_borders_real_cells"),
  spec("test_label_rich_text_wraps"),
  spec("test_container_scroll_keyboard"),
  spec("test_placeholder_widget"),
  spec("test_rule_widget"),
  spec("test_m11_widget_snapshot_coverage"),
  spec("test_button_activate_with_enter"),
  spec("test_focus_tab_order"),
  spec("test_event_propagation"),
  spec("test_switch_keyboard_toggle"),
  spec("test_radio_set_exclusive"),
  spec("test_m12_introspection_per_widget"),
  spec("test_m12_widget_snapshot_coverage"),
  spec("test_listview_keyboard_navigation"),
  spec("test_modal_focus_trap_real"),
  spec("test_modal_animation_frames"),
  spec("test_select_dropdown_keyboard"),
  spec("test_collapsible_animation"),
  spec("test_toast_autodismiss"),
  spec("test_image_widget_kitty"),
  spec("test_image_widget_protocol_fallback"),
  spec("test_image_widget_hot_reload"),
  # Opens a real pty for its PosixDriver case (serialised + -lutil).
  spec("test_graphics_integration", realPty = true),
  # ---- workers ----
  spec("test_worker_runs_to_completion"),
  spec("test_worker_cancellation"),
  spec("test_workers_isolated_per_harness"),
  # ---- command palette / fuzzy ----
  spec("test_fuzzy_matcher_corpus"),
  spec("test_palette_open_search_run"),
  # ---- datatable ----
  spec("test_datatable_virtualisation_perf"),
  # Imports the benchmark gate's decision procedure from outside ``src`` and
  # ``tests``; ``runtimeInputs`` also declares it on the BUILD edge.
  spec("test_check_thresholds_isolated",
       runtimeInputs = @["benchmarks/check_thresholds.nim"]),
  spec("test_datatable_sort_keyboard"),
  spec("test_datatable_selection"),
  spec("test_datatable_snapshot_coverage"),
  # ---- tree / directory tree ----
  spec("test_tree_expand_lazy"),
  spec("test_directory_tree_real_fs"),
  spec("test_tree_snapshot_coverage"),
  # ---- textarea ----
  spec("test_textarea_undo_redo"),
  spec("test_textarea_syntax_highlighting"),
  spec("test_textarea_word_wrap_grapheme_aware"),
  spec("test_textarea_treesitter_nim"),
  spec("test_textarea_render_with_highlight"),
  spec("test_textarea_unhighlighted_still_works"),
  # ---- markdown / richlog / log ----
  spec("test_markdown_renders_textual_readme"),
  spec("test_richlog_autofollow_real"),
  spec("test_log_basics"),
  spec("test_progress_bar_animates"),
  spec("test_sparkline_renders"),
  spec("test_header_footer_welcome"),
  # ---- M22 real task_app source/runtime boundaries ----
  spec("test_task_app_tui_snapshot_five_states",
       extraPaths = @["../isonim-examples", "../isonim-render-serve/src"],
       runtimeInputs = @["../isonim-examples/task_app", "../isonim-render-serve/src"]),
  spec("test_task_app_shared_vm_byte_identical",
       extraPaths = @["../isonim-examples"],
       runtimeInputs = @["../isonim-examples"]),
  spec("test_task_app_pilot_drive_real_stack",
       extraPaths = @["../isonim-examples", "../isonim-render-serve/src"],
       runtimeInputs = @["../isonim-examples/task_app", "../isonim-render-serve/src"]),
  spec("test_task_app_web_target_compiles",
       extraPaths = @["../isonim-examples", "../isonim-render-serve/src"],
       runtimeInputs = @["../isonim-examples/task_app", "../isonim-render-serve/src"]),
  # ---- Original strict committed Textual golden parity ----
  spec("test_textual_compat",
       runtimeInputs = @["tests/snapshots", "examples/ports"]),
  spec("test_textual_compat_batch2"),
  spec("test_textual_compat_batch3"),
  # ---- bench / record-replay / timeline / assertions ----
  spec("test_m24_bench_full"),
  spec("test_record_replay_byte_identical"),
  spec("test_recording_round_trip_serialisation"),
  spec("test_timeline_html_diffable"),
  spec("test_assertNoOverlap_catches_misalignment"),
  spec("test_assertSinglePassPaint"),
  # ---- web driver ----
  spec("test_web_driver_byte_parity"),
  spec("test_web_driver_packet_roundtrip"),
  spec("test_web_driver_caps_declaration"),
  # ---- demos ----
  spec("test_demos_compile_and_run"),
  # Nine additional original Justfile cases missing from the old143 graph.
  spec("test_caret_shape"),
  spec("test_compositor_tint_overlay"),
  spec("test_compositor_wide_glyph_ghost_cell"),
  spec("test_css_cascade_reaches_compositor"),
  spec("test_display_width_explicit_policy"),
  spec("test_width_zero_width_and_presentation"),
  spec("test_menu_keyboard"),
  spec("test_render_native_tui_reactive"),
  spec("test_tabs_wrap_option"),
  spec("test_nimcache_is_worktree_local", compilerLocality = true,
       runtimeInputs = @["src", "tests", "config.nims", "isonim_tui.nimble"]),
  # Reads the committed benchmark workflow and the publication verifier, and
  # runs the baseline check; no repository state.
  spec("test_m24_benchmark_publishing_contract",
       runtimeInputs = @[".github/workflows/benchmark.yml",
                         "tools/verify-benchmark-publication.mjs",
                         "scripts/bench-baseline-status.sh"]),
  # ---- the async primitive and the loading boundary ----
  spec("test_worker_stream"),
  spec("test_loading_boundary_conformance"),
  spec("test_loading_boundary_tui_screen"),
  # Reads the checkout's sources at run time (the retired-API gate).
  spec("test_no_legacy_isonim_apis",
       runtimeInputs = @["src", "tests", "examples", "benchmarks", "docs",
                         "tools", "scripts", "README.md", "AGENTS.md",
                         "CHANGELOG.md", "FEATURE_PARITY.md", "config.nims",
                         "isonim_tui.nimble", "repro.nim"]),
  # ---- example ViewModels over injected services ----
  spec("test_code_browser_file_service",
       runtimeInputs = @["examples/code_browser"]),
  spec("test_log_viewer_log_source",
       runtimeInputs = @["examples/log_viewer"]),
  # ---- example ViewModels whose screens follow their state ----
  spec("test_calculator_reactive"),
  spec("test_dictionary_reactive"),
  # The directory tree reads the bundled fixtures at run time.
  spec("test_code_browser_reactive",
       runtimeInputs = @["examples/code_browser"]),
  spec("test_log_viewer_reactive"),
  spec("test_task_app_demo_reactive"),
  # ---- FastHTML Ask (docs/fasthtml-ask.md) ----
  spec("test_fasthtml_dom"),
  spec("test_fasthtml_portable"),
  # Reads the browser parity fixture the browser test also submits.
  spec("test_fasthtml_form_values", runtimeInputs = @["tests/fasthtml_fixtures"]),
  spec("test_fasthtml_layout"),
  # The PNG decoder's bounds; writes one poster file under the temp dir.
  spec("test_fasthtml_png_limits"),
  # Spans, positions, chart values and pictures of a page; needs a TrueType
  # font, as the graphics suites do.
  spec("test_fasthtml_page_bounds"),
  # These three write state directories under the temp dir, run the notify
  # hook through /bin/sh and (the HTTP suite) serve on a loopback port.
  spec("test_fasthtml_ask_send_queue"),
  spec("test_fasthtml_ask_tui"),
  spec("test_fasthtml_ask_http"),
  # FHA-M4 / FHA-M5: referenced files (symlinks, HTTP, the terminal viewer),
  # messages with their hook, and questions edited in place.
  spec("test_fasthtml_ask_referenced_files"),
  spec("test_fasthtml_ask_comments_reload"),
  # FHA-M7: every click lands on the control drawn under it, at any scroll
  # offset and banner state; a whole form answered from the keyboard.
  spec("test_fasthtml_ask_tui_input"),
  # FHA-M8: the URL token kept across restarts, the url file, the port
  # handoff (binds a second loopback listener and closes it from a thread).
  spec("test_fasthtml_ask_handoff"),
  # FHA-M9: session priority, the asker's boost, priority-preferring Next /
  # Prev; rewrites session-priorities.json, runs the priority hook through
  # /bin/sh and serves on a loopback port.
  spec("test_fasthtml_ask_priority"),
  # FHA-M12: question URLs and tab-scoped Next / Prev / Send / Undo over a
  # loopback port; no Undo button; errors on every surface (an answers/
  # directory made read-only, a failing hook through /bin/sh); the author's
  # own form on a structured type.
  spec("test_fasthtml_ask_multitab"),
  spec("test_fasthtml_ask_no_undo_button"),
  spec("test_fasthtml_ask_errors"),
  spec("test_fasthtml_ask_author_form"),
  # FHA-M10: answers keep their values; an empty choice refused. Serves on a
  # loopback port.
  spec("test_fasthtml_ask_empty_choice"),
  # FHA-M11: the data-ah-choice marker refuses an empty choice on any type.
  # Serves on a loopback port.
  spec("test_fasthtml_ask_choice_marker"),
  # FHA-M6: page content drawn as pictures (the rich HTML renderer, a
  # TrueType font found on the machine or in FASTHTML_FONT_DIR), the form's
  # controls native between them; every graphics tier's bytes.
  spec("test_fasthtml_ask_tui_graphics"),
  # FHA-M14 (FHA-AREQ18): one comment field, whole card borders, file chips,
  # the status row, clicks inside cards at any scroll offset, digit choices,
  # media mode (a TrueType font, as above).
  spec("test_fasthtml_ask_tui_ux"),
  spec("test_fasthtml_ask_client"),
  spec("test_fasthtml_ask_sse_tick"),
  spec("test_fasthtml_ask_blocking_ui"),
  # FHA-M20 (FHA-AREQ25): the originating session in the JSON, the terminal
  # and a client pane. Serves on a loopback port.
  spec("test_fasthtml_ask_origin"),
  # FHA-M21 (FHA-AREQ26): any part of an id — the resolver, its route, the
  # terminal's Ctrl+K prompt and `client <id-or-partial>`. Serves on a
  # loopback port.
  spec("test_fasthtml_ask_id_jump"),
  # FHA-M22 (FHA-REQ27): question tags and the tag / session filter — the
  # JSON, scoped Next / Prev, the terminal's Ctrl+T and a client pane.
  # Serves on a loopback port.
  spec("test_fasthtml_ask_tags_and_search"),
  # FHA-M18 (FHA-AREQ24): a client built without add-ons shows media and SVG
  # as cards (it reads its own binary and its nimcache listing); the add-ons
  # draw SVG with libresvg (RESVG_LIB_PATH, the dev shell's), play through a
  # stub player script by pid and serve byte ranges on a loopback port.
  spec("test_fasthtml_minimal_no_addons"),
  spec("test_fasthtml_media_audio_svg"),
]

proc justfileTestStems(justfile: string): seq[string] =
  ## The stems of the ``tests := "..."`` list of the ``Justfile`` text.
  for line in justfile.splitLines:
    if line.startsWith("tests := \""):
      for word in line["tests := \"".len .. ^2].splitWhitespace:
        doAssert word.startsWith("tests/") and word.endsWith(".nim"),
          "unexpected entry in the Justfile's tests list: " & word
        result.add(word["tests/".len .. ^(".nim".len + 1)])
  doAssert result.len > 0, "the Justfile has no `tests := \"...\"` line"

static:
  # ``tuiTestSpecs`` and the ``Justfile``'s ``tests`` list name the same
  # suites, each once. ``just test`` runs this graph, so a suite that only
  # the ``Justfile`` lists would otherwise drop out of it unnoticed.
  let listed = justfileTestStems(staticRead("Justfile"))
  var modelled: seq[string] = @[]
  for s in tuiTestSpecs:
    doAssert s.stem notin modelled, "tuiTestSpecs names " & s.stem & " twice"
    modelled.add(s.stem)
  for stem in listed:
    doAssert stem in modelled, "the Justfile's tests list names " & stem &
      ", which tuiTestSpecs does not model"
  for stem in modelled:
    doAssert stem in listed, "tuiTestSpecs models " & stem &
      ", which is not in the Justfile's tests list"

# The three ``_matrix`` points the former ``just test`` (``test-orc``) ran
# over the ``Justfile``'s ``tests`` list: ``-d:<define>`` and the suffix of
# the binary and action ids. ``release`` keeps the ids and binaries this graph
# has always had.
const matrixProfiles = [
  (define: "release", suffix: ""),
  (define: "debug", suffix: "_debug"),
  (define: "danger", suffix: "_danger"),
]

# The suites the former ``just test`` ran in ``test-hmr``: not in the
# ``tests`` list because each requires ``-d:isonimHmr`` (without it
# ``isonim/native/hmr`` has no registry, and the file refuses to compile),
# at the release point.
const hmrSuites = ["test_native_hmr_tui", "test_tui_reconciler_identity"]

package isonim_tui:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  # Windows obtains the declared compilers from pinned store realizations,
  # rather than accepting an unrelated compiler from the runner's PATH.
  # POSIX keeps the toolchain supplied by the captured Nix development shell.
  defaultToolProvisioning(when defined(windows): "tarball" else: "path")

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs. ``nim``
    # compiles every test binary (the ``buildNimUnittest.build`` edges below,
    # matching the nimble file's ``requires "nim >= 2.0.0"``). Native Nim
    # selects Clang on Darwin and GCC elsewhere; declare that actual backend
    # so its identity and executable directory reach each compile action.
    # It also compiles isonim's vendored Yoga C++ sources, so availability
    # must survive the normal action-scoped tool selection.
    "nim >=2.0"
    when defined(macosx):
      "clang"
    else:
      "gcc >=12"
    # A test declared with ``mutableGitState`` runs ``git`` against the live
    # repository state, and its execute action records git's tool identity:
    # ``test_repo_requirements_agents_md_symlinks`` reads the committed
    # symlink entry with it.
    "git >=2"

    # The four landed sibling Nim-library producers this repo consumes from
    # source (SC-11 develop-mode). Naming each workspace project here makes
    # reprobuild build the sibling from source (its ``library`` edge) and
    # thread its ``src/`` root onto this repo's ``nim c --path:`` via the
    # ``nimPathDirs`` aux channel — replacing the ``config.nims`` /
    # ``Justfile`` hardcoded ``--path:../<repo>/src`` literals.
    "isonim"          # library isonim (reactive core + yoga + renderers)
    "nim-termctl"     # library nim_termctl (byte-level input parser, M4)
    "nim-pty"         # library nim_pty (real-pty driver tests, M9)
    "nim-everywhere"  # library nim_everywhere (isonim's platform seam)

    # The grammar archive producer (``isonim-tui.grammars.*`` below): the
    # compiler above builds the grammars' committed C sources and ``ar``
    # archives them. No grammar is generated, so neither the tree-sitter
    # CLI nor node is needed on any platform.
    "ar"

  # Siblings this repo needs at a locked revision but does not consume
  # through ``uses:``. CI's ``setup-dev-env`` step clones every name in
  # ``.github/sibling-repos`` at the revision ``repro.lock`` records, and it
  # refuses a name the lock does not pin. Each one below is recorded as a
  # plain lock entry; its own ``repro.nim`` is never compiled into this
  # recipe and its own dependencies are not added to this lock. A ``uses:``
  # edge would do more than that: it builds the sibling from source and
  # folds its whole dependency closure into this lock. Each name says why it
  # is pinned here rather than used.
  pinned:
    # The real-terminal suite (``just test-real-terminal`` and
    # ``just test-cross-emulator``, through ``tests/real_terminal/config.nims``).
    # No edge of this recipe models that suite (see "Not modelled" above),
    # so nothing in this recipe reads these three trees.
    "TermAssert"
    "TermAssertClient"
    "nim-libvterm"
    # The two status-im trees on every test compile's ``--path:``
    # (``basePaths`` below). They have no ``repro.nim``, so there is no
    # producer for a ``uses:`` edge to build. The compile actions read them
    # as plain source paths.
    "nim-faststreams"
    "nim-stew"
    # The ``task_app`` sources four test specs read through ``extraPaths``
    # and ``runtimeInputs``. A ``uses:`` edge is wrong here: isonim-examples
    # itself ``uses: "isonim-tui"``, and its library exports no ``src/``
    # root (see "Why ``paths:``" above).
    "isonim-examples"
    # The committed grammar C sources that the ``isonim-tui.grammars.*``
    # edges compile into the grammar archive. tree-sitter-aiken has no
    # ``repro.nim``, and tree-sitter-nim's exports no library, so neither
    # has a producer edge.
    "tree-sitter-aiken"
    "tree-sitter-nim"

  # Library declaration — the ``src/`` tree is importable when this package
  # is consumed via ``uses: "isonim-tui"`` (e.g. the isonim-examples
  # ``task_app`` composition roots in PASS 2). The umbrella is
  # ``src/isonim_tui.nim``; consumers may also import submodules under
  # ``src/isonim_tui/`` directly. The exported path is ``src`` (default).
  library isonim_tui

  build:
    # Serial pool for the M9 real-pty tests (capacity 1 — see docstring).
    discard buildPool(serialPool, 1)

    proc compileGrammarC(source, output: string; includeDirs: seq[string];
                         optimization: string; pic: bool; actionId: string;
                         after: seq[BuildActionDef] = @[]): BuildActionDef =
      ## One C compile of the grammar archive, through the C compiler this
      ## recipe's ``uses:`` declares for the platform: clang on macOS, gcc
      ## elsewhere (Windows included). Each typed compiler wrapper is in scope
      ## only on the platforms that declare it, so the choice is made here,
      ## once, rather than at every call site.
      when defined(macosx):
        clang(source = source, output = output, compileOnly = true, pic = pic,
          optimization = optimization, includeDirs = includeDirs,
          after = after, actionId = actionId)
      else:
        gcc(source = source, output = output, compileOnly = true, pic = pic,
          optimization = optimization, includeDirs = includeDirs,
          after = after, actionId = actionId)

    # ---- The tree-sitter grammar archive ---------------------------------
    #
    # ``src/isonim_tui/syntax/treesitter_ffi.nim`` links
    # ``build/grammars/libisonim_tui_grammars.a`` and then the tree-sitter
    # runtime. The archive holds the Nim grammar (tree-sitter-nim's
    # committed, generated ``src/parser.c`` -- ABI 15 -- and its
    # hand-written ``src/scanner.c``) and the Aiken grammar
    # (tree-sitter-aiken's committed ``src/parser.c``, ABI 14). Both grammar
    # repositories are siblings, declared in ``.github/sibling-repos`` and
    # pinned by ``repro.lock``; their files are read, never written.
    #
    # These are typed edges, not a script, so that a grammar change rebuilds
    # the archive, every compile that links it depends on it, and each
    # step's reads are monitored as its own. The ``grammars`` recipe in the
    # Justfile builds the same objects for the ``just`` path; keep the two
    # in step until that path is retired. ``-O0 -fPIC`` as there: the
    # generated tables have no hot loops of their own, and -O0 is the
    # fastest to compile.
    #
    # The RUNTIME (``-ltree-sitter``) for every test build here is built from
    # tree-sitter's own 0.25.10 source, pinned by sha256, into
    # ``build/tree-sitter-runtime/libtree-sitter.a`` (see ``tsRuntime*``
    # below), on every platform. A declared edge, rather than whatever
    # ``libtree-sitter`` a host or dev shell happens to have: the hermetic
    # action environment has none, and on Windows no package provides one.
    # It is the version the dev shell's library has, which is what the
    # ``just`` path links.
    const grammarDir = "build/grammars"
    const tsNimSrc = "../tree-sitter-nim/src"
    const tsAikenSrc = "../tree-sitter-aiken/src"
    let tsNimParser = compileGrammarC(
      source = tsNimSrc & "/parser.c",
      output = grammarDir & "/ts_nim_parser.o",
      includeDirs = @[tsNimSrc], optimization = "0", pic = true,
      actionId = "isonim-tui.grammars.compile_nim_parser")
    let tsNimScanner = compileGrammarC(
      source = tsNimSrc & "/scanner.c",
      output = grammarDir & "/ts_nim_scanner.o",
      includeDirs = @[tsNimSrc], optimization = "0", pic = true,
      actionId = "isonim-tui.grammars.compile_nim_scanner")
    let tsAikenParser = compileGrammarC(
      source = tsAikenSrc & "/parser.c",
      output = grammarDir & "/ts_aiken_parser.o",
      includeDirs = @[tsAikenSrc], optimization = "0", pic = true,
      actionId = "isonim-tui.grammars.compile_aiken_parser")
    let archiveObjects = @[tsNimParser, tsNimScanner, tsAikenParser]
    var archiveObjectPaths: seq[string]
    for o in archiveObjects: archiveObjectPaths.add o.outputs[0]
    let grammarArchive = ar(
      modifiers = "rcs",
      archive = grammarDir & "/libisonim_tui_grammars.a",
      objects = archiveObjectPaths,
      after = archiveObjects,
      actionId = "isonim-tui.grammars.archive")
    # The tree-sitter runtime from pinned source. Upstream builds it as the
    # single translation unit ``lib/src/lib.c`` with ``lib/include`` and
    # ``lib/src`` on the include path
    # (https://github.com/tree-sitter/tree-sitter/blob/v0.25.10/Makefile).
    # The tag archive is fetched and verified by a typed pinned-fetch edge
    # into ``build/tree-sitter-runtime/src``; nothing is taken from PATH or
    # from a system library directory.
    const tsRuntimeDir = "build/tree-sitter-runtime"
    const tsRuntimeSrc = tsRuntimeDir & "/src"
    const tsRuntimeInclude = tsRuntimeSrc & "/lib/include"
    let tsRuntimeFetch = emitPinnedFetchAction(activeProviderProjectRoot(),
      "isonim-tui", PinnedArchive(
        name: "tree-sitter-0.25.10",
        url: "https://github.com/tree-sitter/tree-sitter/archive/refs/tags/v0.25.10.tar.gz",
        sha256: "ad5040537537012b16ef6e1210a572b927c7cdc2b99d1ee88d44a7dcdc3ff44c",
        kind: pakTarball, stripComponents: 1),
      activeProviderProjectRoot() / tsRuntimeSrc)
    let tsRuntimeObj = compileGrammarC(
      source = tsRuntimeSrc & "/lib/src/lib.c",
      output = tsRuntimeDir & "/lib.o",
      includeDirs = @[tsRuntimeInclude, tsRuntimeSrc & "/lib/src"],
      optimization = "2", pic = true,
      after = @[tsRuntimeFetch],
      actionId = "isonim-tui.tree_sitter_runtime.compile")
    let tsRuntimeArchive = ar(
      modifiers = "rcs",
      archive = tsRuntimeDir & "/libtree-sitter.a",
      objects = @[tsRuntimeObj.outputs[0]],
      after = @[tsRuntimeObj],
      actionId = "isonim-tui.tree_sitter_runtime.archive")
    # Every test build compiles against the runtime's headers and links it:
    # ``treesitter_ffi.nim`` passes ``-ltree-sitter``, which the ``-L`` here
    # resolves to the archive above.
    let tsRuntimePassC = @["-I" & activeProviderProjectRoot() / tsRuntimeInclude]
    let tsRuntimePassL = @["-L" & activeProviderProjectRoot() / tsRuntimeDir]
    discard collect("grammars", @[grammarArchive, tsRuntimeArchive])

    # Two-edge test template (Package-Model.md §"The test template"): one
    # compile BUILD edge + one EXECUTE edge per test file. BUILD halves
    # collect into ``test-builds`` (compile verification); EXECUTE halves
    # into ``test`` so ``repro test`` / ``repro build test`` materialise the
    # runnable closure (each execute edge transitively depends on its build
    # edge).
    #
    # ``basePaths`` supplies this repo's own ``src`` + ``tests`` roots and the
    # two THIRD-PARTY status-im trees (``../nim-faststreams`` + ``../nim-stew``).
    # The FOUR sibling ``src`` roots (isonim / nim-termctl / nim-pty /
    # nim-everywhere) are threaded off the ``uses:`` ``nimPathDirs`` channel,
    # NOT listed here. The modelled PASS-2 M22 ``task_app`` byte-identity test
    # additionally gets ``../isonim-examples`` via ``s.extraPaths`` (the "Why
    # ``paths:``" note in the module docstring). Compile flags reproduce
    # ``just test`` → ``_matrix orc release on``: ``--mm:orc`` (``mm``),
    # ``-d:release`` (``defines``), ``--threads:on`` (``threadsOn`` default).
    const basePaths = @["src", "tests", "../nim-faststreams", "../nim-stew"]

    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    # Every suite at every ``matrixProfiles`` point, then the HMR suites at
    # the release point with ``-d:isonimHmr``.
    var testPoints: seq[tuple[spec: TuiTestSpec, define, suffix: string]] = @[]
    for profile in matrixProfiles:
      for s in tuiTestSpecs:
        testPoints.add((s, profile.define, profile.suffix))
    for stem in hmrSuites:
      testPoints.add((spec(stem), "release isonimHmr", ""))

    for point in testPoints:
      let s = point.spec
      let source = "tests/" & s.stem & ".nim"
      let binary = "build/test-bin/" & s.stem & point.suffix
      # ``-lutil`` on Linux only, for the real-pty tests: glibc splits
      # ``openpty``/``forkpty`` into ``libutil``, while macOS keeps them in
      # libSystem and Windows has neither (those tests skip there, and
      # mingw has no ``libutil`` to link). nim-pty's own recipe gates it
      # the same way. Other tests need no extra link flag.
      let extraPassL =
        when defined(linux):
          (if s.realPty: @["-lutil"] else: newSeq[string]())
        else:
          newSeq[string]()

      # The modelled PASS-2 ``task_app`` byte-identity test appends
      # ``../isonim-examples`` via ``s.extraPaths``; every other edge uses
      # ``basePaths`` unchanged (its cache key is untouched).
      let paths = basePaths & s.extraPaths

      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        defines = point.define.splitWhitespace,
        paths = paths,
        mm = "orc",
        extraPassC = tsRuntimePassC,
        extraPassL = extraPassL & tsRuntimePassL,
        actionId = "isonim-tui.test_build." & s.stem & point.suffix,
        cacheable = not s.compilerLocality,
        dependencyPolicy = (if s.compilerLocality: automaticMonitorPolicy()
                            else: defaultDependencyPolicy()),
        # ``src`` + the nimble file are declared inputs so the monitor tracks
        # the transitively imported ``src/isonim_tui/**`` module tree.
        extraInputs = @["src", "tests", "config.nims", "isonim_tui.nimble"] &
          (if s.mutableGitState: @[] else: s.runtimeInputs),
        # Every test links the grammar archive through
        # ``treesitter_ffi.nim``'s ``{.passl.}``.
        after = @[grammarArchive, tsRuntimeArchive])
      testBuildActions.add(edge.action)

      # ``registerImplicitName = false``: the BUILD edge already owns the
      # binary basename as the implicit target name; the explicit ``actionId``
      # is the execute edge's selector (two-edge shape). The real-pty tests
      # route through the capacity-1 serial pool in every profile.
      let executeId = "isonim-tui.test_execute." & s.stem & point.suffix
      let executeEdge =
        if s.realPty:
          edge.testBinary.run(
            actionId = executeId,
            pool = serialPool,
            extraInputs = s.runtimeInputs,
            registerImplicitName = false)
        else:
          edge.testBinary.run(
            actionId = executeId,
            extraInputs = s.runtimeInputs,
            cacheable = not (s.mutableGitState or s.compilerLocality),
            registerImplicitName = false)
      if s.mutableGitState:
        appendRegisteredActionToolIdentityRefs(executeEdge.id, @["git"])
      if s.compilerLocality:
        appendRegisteredActionToolIdentityRefs(executeEdge.id, @["nim"])
      testExecuteActions.add(executeEdge)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
