## Justfile - isonim-tui.
##
## Recipe taxonomy mirrors the L1-L3 sibling repos
## (nim-pty / nim-libvterm / nim-termctl):
##
##   * Top-level aggregates: `build`, `test`, `lint`, `format` / `fmt`.
##   * `build` and `test` are `repro build` and `repro test`: the Reprobuild
##     graph in `repro.nim`, which takes a RunQuota lease for every action.
##     `test` runs the three orc points (release, debug, danger) of every
##     suite in `tests` plus the native-HMR suites, as `test-matrix` does
##     directly. The full charter matrix lives under `test-all` and the
##     per-axis recipes (`test-arc`, `test-asan`, etc.) — those are what CI
##     invokes per matrix cell.
##   * The style gate (`--styleCheck:usages --styleCheck:error`) is in
##     `config.nims`, so the graph behind `build` and `test` applies it to
##     every compile; `nim-flags` repeats it on each direct `nim` invocation.
##   * Every heavy command a recipe runs directly (`nim`, a test binary, the
##     C compiler, `ar`, `valgrind`) is prefixed with `{{rq}}`, the RunQuota
##     bridge, so it takes a lease from the host's shared budget; the prefix
##     is empty where RunQuota is not installed.
##     `just test-runquota-bridge` checks that each of them does.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

# `{{rq}}`: the RunQuota bridge (see runquota.just).
import 'runquota.just'

alias t := test
alias fmt := format

# Path lookups - mirrors what `config.nims` exports (kept here so a
# developer running `just <recipe>` outside direnv still resolves
# sibling-repo sources).
# `--path:../isonim-render-serve/src` is required, not optional:
# `isonim-examples/task_app/tui/leaves.nim` -- which
# `tests/test_task_app_tui_snapshot_five_states.nim` pulls in through
# `task_app/main_tui` -- does `import isonim_render_serve/element_tree_attrs`.
# The module has existed since isonim-render-serve@d59bbe5; the path entry was
# simply never added here or in `config.nims`, and CI never noticed because it
# compiled nothing at all.
src-paths := "--path:src --path:tests --path:../isonim/src --path:../isonim-examples --path:../isonim-render-serve/src --path:../nim-termctl/src --path:../nim-pty/src --path:../nim-faststreams --path:../nim-stew --path:../nim-everywhere/src"

# Extra paths needed for the M29 real-terminal suite (TermAssert lives
# in sibling repos that aren't on the default isonim-tui path list).
real-terminal-paths := src-paths + " --path:../nim-libvterm/src --path:../TermAssert/src --path:../TermAssertClient/src"

# M29 real-terminal scenario tests. Each spawns a small app under
# TermAssert (real pty + libvterm) and drives a scripted scenario.
real-terminal-tests := "tests/real_terminal/test_real_static.nim tests/real_terminal/test_real_tier1.nim tests/real_terminal/test_real_tier2.nim tests/real_terminal/test_real_tier3.nim tests/real_terminal/test_real_special_cases.nim tests/real_terminal/test_real_cross_emulator.nim tests/real_terminal/test_real_fasthtml_ask.nim tests/real_terminal/test_real_fasthtml_ask_tmux.nim tests/real_terminal/test_real_fasthtml_ask_client.nim"

# M10 — WindowsDriver tests. These are guarded with `when defined(windows)`:
# on Linux they compile to a "skipped" suite (still a real compile so the
# Linux matrix catches Windows-side scaffolding regressions); on the
# `windows-latest` lane (`test-windows` recipe) the guards drop and the
# real Win32-API assertions execute.
windows-driver-tests := "tests/test_windows_driver_keys_round_trip.nim tests/test_windows_driver_resize.nim tests/test_windows_driver_ctrl_c_clean_exit.nim tests/test_windows_driver_alt_screen.nim tests/test_windows_driver_vt_input.nim tests/test_windows_key_decoder.nim tests/test_widget_set_snapshot_windows.nim"

# Style checks - applied to every nim invocation in this file.
#
# `--parallelBuild` is bounded explicitly. Nim's default (0) means "one C
# compiler per CPU", and on Linux Nim counts CPUs with
# sysconf(_SC_NPROCESSORS_ONLN), which reports every thread of the HOST and
# ignores the cpuset a container is pinned to. A CI runner container is
# capped at a few CPUs and tens of GiB on a host with many more threads, so
# each `nim c` started one cc1plus per host thread for isonim's vendored
# Yoga C++ and the runner was OOM-killed (exit 137). just's `num_cpus()`
# reads the process's CPU affinity, so it is the container's own count.
# Under `{{rq}}` RunQuota's nim adapter lowers this to the granted width when
# the grant is smaller; it never raises it.
nim-flags := "--styleCheck:usages --styleCheck:error --parallelBuild:" + num_cpus()

# The ordered list of test files. Adding a new test_*.nim here gates it
# on CI. `repro.nim`'s `tuiTestSpecs` must model the same suites (its recipe
# refuses to evaluate otherwise): `just test` runs them through that graph.
#
# A tests/test_*.nim file must appear in `tests` or in a `# tests-excluded:`
# line below. Each exclusion is the path plus a comment naming the recipe
# that runs it and why it cannot join `tests`; that recipe's body must name
# the path. tests/test_repo_requirements_justfile_recipes.nim reads these
# lines and fails on a stray file, a missing one or an exclusion no recipe
# runs.
# tests-excluded: tests/test_native_hmr_tui.nim — test-hmr; needs -d:isonimHmr (no registry without it, and the file refuses to compile)
# tests-excluded: tests/test_tui_reconciler_identity.nim — test-hmr; same -d:isonimHmr requirement (NH-M3 reconciler identity)
# tests-excluded: tests/test_real_agent_tui_hmr_cycle.nim — test-real-agent-hmr; opt-in, builds the real Reprobuild HCR agent outside this checkout
tests := "tests/test_renderer_concept_conformance.nim tests/test_threadvar_id_isolation.nim tests/test_strip_diff.nim tests/test_screenbuffer_diff_empty.nim tests/test_cell_value_semantics.nim tests/test_screenbuffer_resize_and_mutation.nim tests/test_repo_requirements_envrc.nim tests/test_repo_requirements_agents_md_symlinks.nim tests/test_repo_requirements_justfile_recipes.nim tests/test_repo_requirements_ci_yaml.nim tests/test_repo_requirements_flake.nim tests/test_ubsan_fatal.nim tests/test_grapheme_cluster_corpus.nim tests/test_grapheme_width_emoji_zwj.nim tests/test_sgr_minimal_transition.nim tests/test_sgr_truecolor.nim tests/test_sgr_underline_color.nim tests/test_sgr_attribute_and_escape_codes.nim tests/test_content_word_wrap_grapheme_aware.nim tests/test_ambiguous_width_default_narrow.nim tests/test_display_width_explicit_policy.nim tests/test_width_zero_width_and_presentation.nim tests/test_content_basics.nim tests/test_headless_capture_static_real_stack.nim tests/test_harness_isolation_parallel.nim tests/test_pilot_press_full_chain.nim tests/test_pilot_type_emits_per_character_events.nim tests/test_pilot_waitfor_uses_virtual_clock.nim tests/test_findbyid_and_dumptree.nim tests/test_eventlog_records_in_order.nim tests/test_snapshot_six_formats_recorded.nim tests/test_snapshot_html_report_on_failure.nim tests/test_snapshot_record_mode.nim tests/test_snapshot_stable_across_runs.nim tests/test_layout_cell_snap_integer_real_yoga.nim tests/test_layout_cell_snap_distributes_error.nim tests/test_layout_grid_three_columns_with_gap.nim tests/test_css_grid_size_parses.nim tests/test_css_grid_track_resolver.nim tests/test_css_grid_placement.nim tests/test_grid_column_span.nim tests/test_grid_widget_render.nim tests/test_grid_widget_auto_columns.nim tests/test_grid_widget_auto_rows.nim tests/test_container_horizontal_lays_out_left_to_right.nim tests/test_dock_pinned_left.nim tests/test_double_width_text_reserved_correctly.nim tests/test_layout_reflow_delta.nim tests/test_layout_engine_shared_with_cocoa.nim tests/test_input_simple_keys_corpus.nim tests/test_input_mouse_sgr_corpus.nim tests/test_input_partial_sequence.nim tests/test_input_bracketed_paste.nim tests/test_input_kitty_protocol.nim tests/test_input_in_band_resize.nim tests/test_input_reissue_on_overlength.nim tests/test_input_grapheme_cursor.nim tests/test_input_password_mask.nim tests/test_input_selection_keybindings.nim tests/test_input_typing_and_cursor.nim tests/test_css_tokenize_real_textual_corpus.nim tests/test_css_parse_real_textual_corpus.nim tests/test_css_match_specificity_corpus.nim tests/test_css_cascade_full_chain.nim tests/test_css_cascade_reaches_compositor.nim tests/test_css_pseudo_state_focus_repaints.nim tests/test_css_styles_cache_invalidation.nim tests/test_css_tailwind_compat.nim tests/test_css_error_recovery.nim tests/test_css_extended_properties.nim tests/test_color_parse_corpus.nim tests/test_color_blend_gamma_correct.nim tests/test_colorsystem_luminosity_spread.nim tests/test_textual_dark_byte_identical.nim tests/test_runtime_theme_switch.nim tests/test_at_dark_at_light_full_app.nim tests/test_isonim_theme_token_compat.nim tests/test_easing_byte_parity.nim tests/test_animator_full_chain.nim tests/test_animation_cancellation.nim tests/test_animation_pilot_wait_for_animation.nim tests/test_color_blend_in_animation.nim tests/test_compositor_idle_no_writes.nim tests/test_compositor_single_cell_diff.nim tests/test_compositor_overlay_layer.nim tests/test_compositor_tint_overlay.nim tests/test_caret_shape.nim tests/test_compositor_wide_glyph_ghost_cell.nim tests/test_compositor_strip_cache_hit.nim tests/test_compositor_ambiguous_width_policy.nim tests/test_compositor_grapheme_continuation.nim tests/test_segment_dedup.nim tests/test_posix_driver_real_pty.nim tests/test_posix_driver_resize_real.nim tests/test_posix_driver_mouse_real.nim tests/test_posix_driver_panic_restores_terminal.nim tests/test_posix_driver_sigterm_clean_exit.nim tests/test_windows_driver_keys_round_trip.nim tests/test_windows_driver_resize.nim tests/test_widget_set_snapshot_windows.nim tests/test_windows_driver_ctrl_c_clean_exit.nim tests/test_windows_driver_alt_screen.nim tests/test_windows_driver_vt_input.nim tests/test_windows_key_decoder.nim tests/test_static_borders_real_cells.nim tests/test_label_rich_text_wraps.nim tests/test_container_scroll_keyboard.nim tests/test_placeholder_widget.nim tests/test_rule_widget.nim tests/test_m11_widget_snapshot_coverage.nim tests/test_button_activate_with_enter.nim tests/test_focus_tab_order.nim tests/test_event_propagation.nim tests/test_switch_keyboard_toggle.nim tests/test_radio_set_exclusive.nim tests/test_m12_introspection_per_widget.nim tests/test_m12_widget_snapshot_coverage.nim tests/test_listview_keyboard_navigation.nim tests/test_modal_focus_trap_real.nim tests/test_modal_animation_frames.nim tests/test_select_dropdown_keyboard.nim tests/test_menu_keyboard.nim tests/test_tabs_wrap_option.nim tests/test_collapsible_animation.nim tests/test_toast_autodismiss.nim tests/test_image_widget_kitty.nim tests/test_image_widget_protocol_fallback.nim tests/test_image_widget_hot_reload.nim tests/test_graphics_integration.nim tests/test_worker_runs_to_completion.nim tests/test_worker_cancellation.nim tests/test_workers_isolated_per_harness.nim tests/test_fuzzy_matcher_corpus.nim tests/test_palette_open_search_run.nim tests/test_datatable_virtualisation_perf.nim tests/test_check_thresholds_isolated.nim tests/test_datatable_sort_keyboard.nim tests/test_datatable_selection.nim tests/test_datatable_snapshot_coverage.nim tests/test_tree_expand_lazy.nim tests/test_directory_tree_real_fs.nim tests/test_tree_snapshot_coverage.nim tests/test_textarea_undo_redo.nim tests/test_textarea_syntax_highlighting.nim tests/test_textarea_word_wrap_grapheme_aware.nim tests/test_textarea_treesitter_nim.nim tests/test_textarea_render_with_highlight.nim tests/test_textarea_unhighlighted_still_works.nim tests/test_markdown_renders_textual_readme.nim tests/test_richlog_autofollow_real.nim tests/test_log_basics.nim tests/test_progress_bar_animates.nim tests/test_sparkline_renders.nim tests/test_header_footer_welcome.nim tests/test_task_app_tui_snapshot_five_states.nim tests/test_task_app_shared_vm_byte_identical.nim tests/test_task_app_pilot_drive_real_stack.nim tests/test_task_app_web_target_compiles.nim tests/test_textual_compat.nim tests/test_textual_compat_batch2.nim tests/test_textual_compat_batch3.nim tests/test_m24_bench_full.nim tests/test_record_replay_byte_identical.nim tests/test_recording_round_trip_serialisation.nim tests/test_timeline_html_diffable.nim tests/test_assertNoOverlap_catches_misalignment.nim tests/test_assertSinglePassPaint.nim tests/test_web_driver_byte_parity.nim tests/test_web_driver_packet_roundtrip.nim tests/test_web_driver_caps_declaration.nim tests/test_demos_compile_and_run.nim tests/test_m24_benchmark_publishing_contract.nim tests/test_render_native_tui_reactive.nim tests/test_nimcache_is_worktree_local.nim tests/test_worker_stream.nim tests/test_loading_boundary_conformance.nim tests/test_loading_boundary_tui_screen.nim tests/test_no_legacy_isonim_apis.nim tests/test_code_browser_file_service.nim tests/test_log_viewer_log_source.nim tests/test_calculator_reactive.nim tests/test_dictionary_reactive.nim tests/test_code_browser_reactive.nim tests/test_log_viewer_reactive.nim tests/test_task_app_demo_reactive.nim tests/test_fasthtml_dom.nim tests/test_fasthtml_portable.nim tests/test_fasthtml_form_values.nim tests/test_fasthtml_layout.nim tests/test_fasthtml_png_limits.nim tests/test_fasthtml_page_bounds.nim tests/test_fasthtml_ask_send_queue.nim tests/test_fasthtml_ask_tui.nim tests/test_fasthtml_ask_http.nim tests/test_fasthtml_ask_referenced_files.nim tests/test_fasthtml_ask_comments_reload.nim tests/test_fasthtml_ask_tui_input.nim tests/test_fasthtml_ask_handoff.nim tests/test_fasthtml_ask_priority.nim tests/test_fasthtml_ask_multitab.nim tests/test_fasthtml_ask_no_undo_button.nim tests/test_fasthtml_ask_errors.nim tests/test_fasthtml_ask_author_form.nim tests/test_fasthtml_ask_empty_choice.nim tests/test_fasthtml_ask_choice_marker.nim tests/test_fasthtml_ask_tui_graphics.nim tests/test_fasthtml_ask_tui_ux.nim tests/test_fasthtml_ask_client.nim tests/test_fasthtml_ask_sse_tick.nim tests/test_fasthtml_ask_blocking_ui.nim tests/test_fasthtml_ask_origin.nim tests/test_fasthtml_ask_id_jump.nim tests/test_fasthtml_ask_tags_and_search.nim tests/test_fasthtml_minimal_no_addons.nim tests/test_fasthtml_media_audio_svg.nim"

# --- Default targets (per repo-requirements.md) ---

# Build the tree-sitter grammar archive that `treesitter_ffi.nim` links.
#
# Both grammar repositories commit their generated C: tree-sitter-nim its
# `src/parser.c` (ABI 15) and hand-written `src/scanner.c`, tree-sitter-aiken
# its `src/parser.c` (ABI 14). Nothing is generated, so neither the
# tree-sitter CLI nor node is needed. The sibling checkouts are only read.
#
# The objects go into a single static library, which is what
# `treesitter_ffi.nim` links. It used to `{.compile.}` the C sources
# directly, and that does not scale: tree-sitter-nim's `parser.c` is a
# 42 MB single translation unit that takes 34 s to compile at -O0 on a
# 32-core host, and Nim's nimcache is per-project, so every one of the 147
# binaries in `tests` recompiled it from scratch. That is ~88 minutes of
# grammar compilation per full-suite job, and this repo's `ci.yml` runs 87
# such checks -- roughly 128 CPU-hours per CI run, for a byte-identical
# object file each time. Compiling it once per checkout and linking the
# archive makes it 34 s per job.
#
# The typed `isonim-tui.grammars.*` edges in repro.nim build the same
# objects; keep the two in step. Archive freshness is keyed on the grammar
# sources, so a re-clone or a grammar bump rebuilds it and nothing else does.
grammars:
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(cd "$(dirname "{{justfile()}}")" && pwd)"
    nim_dir="$(cd "$repo_root/../tree-sitter-nim" 2>/dev/null && pwd || true)"
    aiken_dir="$(cd "$repo_root/../tree-sitter-aiken" 2>/dev/null && pwd || true)"
    if [ -z "$nim_dir" ] || [ -z "$aiken_dir" ]; then
      echo "missing sibling ../tree-sitter-nim or ../tree-sitter-aiken (declared in .github/sibling-repos)" >&2
      exit 1
    fi

    out_dir="$repo_root/build/grammars"
    mkdir -p "$out_dir"

    # Archive both grammars once. `-O0` deliberately: this is generated
    # table-driven C with no hot loops of its own, and -O1/-O2 measured
    # 58 s / 37 s against -O0's 34 s for no runtime benefit that shows up
    # in `just bench`.
    archive="$out_dir/libisonim_tui_grammars.a"
    srcs="$nim_dir/src/parser.c $nim_dir/src/scanner.c $aiken_dir/src/parser.c"
    if [ -f "$archive" ] && [ -z "$(find $srcs -newer "$archive" 2>/dev/null)" ]; then
      echo "[grammars] $archive is up to date"
      exit 0
    fi
    echo "[grammars] building $archive"
    rm -f "$archive"
    # The C compiler: `$CC` when set, else `cc`, else `gcc`. The Windows dev
    # env has gcc and no `cc`; gcc is also the backend Nim itself uses off
    # Darwin, and the one repro.nim's `uses:` declares there.
    c_compiler="${CC:-}"
    if [ -z "$c_compiler" ]; then
      if command -v cc >/dev/null 2>&1; then c_compiler=cc; else c_compiler=gcc; fi
    fi
    {{rq}} "$c_compiler" -c -O0 -fPIC -I"$nim_dir/src" "$nim_dir/src/parser.c" -o "$out_dir/ts_nim_parser.o"
    {{rq}} "$c_compiler" -c -O0 -fPIC -I"$nim_dir/src" "$nim_dir/src/scanner.c" -o "$out_dir/ts_nim_scanner.o"
    {{rq}} "$c_compiler" -c -O0 -fPIC -I"$aiken_dir/src" "$aiken_dir/src/parser.c" -o "$out_dir/ts_aiken_parser.o"
    {{rq}} "${AR:-ar}" rcs "$archive" "$out_dir/ts_nim_parser.o" "$out_dir/ts_nim_scanner.o" "$out_dir/ts_aiken_parser.o"
    echo "[grammars] $archive: $(stat -c%s "$archive") bytes"

# Build through the Reprobuild graph (`repro.nim`), which leases every action
# from the host's RunQuota budget: the grammar archive the `grammars` recipe
# builds, and every suite of `tests` at the release, debug and danger points
# plus the native-HMR suites (binaries under `build/test-bin/`). CI's
# reprobuild lane runs the same command.
build:
    repro build

# Run every suite through the Reprobuild graph (`repro test`): each suite in
# `tests` at `--mm:orc --threads:on` with `-d:release`, `-d:debug` and
# `-d:danger`, the three points `test-orc` runs, and the two native-HMR suites
# with `-d:isonimHmr`, as `test-hmr` runs them. Every compile carries the style
# gate from `config.nims`. CI's reprobuild lane runs the same command.
test:
    repro test

# The same suites and points as `test`, compiled and run directly with the
# compiler in the dev shell (no `repro` needed): `test-orc` then `test-hmr`,
# the recipe `just test` was before it ran the graph. CI's nix-flavour test
# jobs run it; each compile and run takes a RunQuota lease through `{{rq}}`.
test-matrix: test-orc test-hmr

# NH-M2 — native hot module reload, end-to-end on this renderer.
#
# A separate recipe rather than an entry in `tests` because the suite
# requires `-d:isonimHmr`: without the flag `isonim/native/hmr` has no
# registry and no agent callbacks, and the file refuses to compile rather
# than passing vacuously. Run under the same mm/mode/threads as the
# default matrix point.
test-hmr: grammars
    @mkdir -p test-logs
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -d:isonimHmr -r tests/test_native_hmr_tui.nim 2>&1 | \
        tee test-logs/hmr.log
    # NH-M3: the TUI reconciler instance and its identity gate. Same
    # flag, same reason — without `-d:isonimHmr` there is no registry,
    # so the "reload" the gate drives would not happen and every
    # assertion would be about a tree that was never rebuilt.
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -d:isonimHmr -r tests/test_tui_reconciler_identity.nim 2>&1 | \
        tee -a test-logs/hmr.log

# NH-M4 — the same renderer against the REAL Reprobuild HCR agent.
#
# OPT-IN, and deliberately not part of `test`. It is the only recipe in
# this repo that reaches outside the checkout: it builds
# `librepro_hcr_agent.so` and the `hcr_patch_driver` coordinator from the
# sibling `../reprobuild`, recompiles an edited fixture with `nim`, and
# drives real patches over a real agent Unix socket. That is a genuine
# external toolchain dependency, so it gets its own entry point rather
# than turning the default matrix point red on a machine that has no
# reprobuild checkout.
#
# It does NOT skip when the prerequisite is missing — it fails with the
# remedy. `linux-x86_64` only, and the source refuses to compile
# elsewhere rather than compiling to a `skip()` that exits 0.
#
# Runtime on a warm cache is dominated by the six agent/target builds,
# not by the reload cycles themselves; see the per-arm timings the gate
# prints.
test-real-agent-hmr: grammars
    @mkdir -p test-logs
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -d:isonimHmr -r tests/test_real_agent_tui_hmr_cycle.nim 2>&1 | \
        tee test-logs/real-agent-hmr.log

# Sub-recipes (verb-noun pattern). Required by §3 of repo-requirements.
test-unit: test-orc

test-integration:
    @echo "isonim-tui has no separate integration suite — every test is real-stack."
    @echo "M2 added the TerminalTestHarness suite (driver/pilot/snapshot tests)."

test-snapshots: grammars
    @mkdir -p test-logs
    @for t in tests/test_snapshot_six_formats_recorded.nim tests/test_snapshot_html_report_on_failure.nim tests/test_snapshot_record_mode.nim tests/test_snapshot_stable_across_runs.nim; do \
      echo "[snap] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:orc -d:release --threads:on \
        -r $t 2>&1 | tee -a test-logs/snapshots.log; \
    done

# M29 — real-terminal integration suite. Spawns small per-widget test
# apps under TermAssert (real pty + libvterm) and drives them via
# scripted Pilot-style scenarios. Roughly 10x slower than the headless
# `test` target — runs on PR but not on every iteration.
test-real-terminal: grammars
    @mkdir -p test-logs/real-terminal
    @for t in {{real-terminal-tests}}; do \
      echo "[real-terminal] $t"; \
      {{rq}} nim c {{nim-flags}} {{real-terminal-paths}} \
        --mm:orc -d:release --threads:on \
        -r $t 2>&1 | tee -a test-logs/real-terminal/run.log; \
    done

# FastHTML Ask — `fasthtml-ask`, the one-process terminal + web app that
# answers queued FastHTML questions (docs/fasthtml-ask.md). Built into
# `build/fasthtml-ask`.
build-fasthtml-ask: grammars
    @mkdir -p build
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
      -o:build/fasthtml-ask tools/fasthtml_ask/fasthtml_ask.nim

# Install `fasthtml-ask` into `$PREFIX/bin` (default `~/.local/bin`).
install-fasthtml-ask prefix=(env_var('HOME') / ".local"): build-fasthtml-ask
    install -D -m 0755 build/fasthtml-ask {{prefix}}/bin/fasthtml-ask

# The web surface of `fasthtml-ask` in headless Chromium, over the DevTools
# protocol with Node's built-in WebSocket (no npm packages). Needs `node`,
# `chromium` (or `$CHROMIUM`), `unshare` and `ip` on PATH: the suite runs in
# a loopback-only network namespace of its own, and exits 77 with a SKIP line
# where none can be made (macOS, user namespaces off).
test-fasthtml-ask-browser: build-fasthtml-ask
    node tests/browser/test_netns.mjs
    node tests/browser/test_fasthtml_ask_browser.mjs build/fasthtml-ask

# M29 cross-emulator follow-up — runs `tests/real_terminal/
# test_real_cross_emulator.nim` only, in isolation, so CI can pin a
# job that requires the X11 / Xvfb stack without dragging the full
# real-terminal suite onto the same lane. The test itself spawns
# xvfb-run + xterm / kitty / alacritty + tmux; if any of those tools
# is absent from PATH, the affected sub-test self-skips.
test-cross-emulator: grammars
    @mkdir -p test-logs/real-terminal
    {{rq}} nim c {{nim-flags}} {{real-terminal-paths}} \
      --mm:orc -d:release --threads:on \
      -r tests/real_terminal/test_real_cross_emulator.nim 2>&1 | \
      tee -a test-logs/real-terminal/cross-emulator.log

# Lint: nim check + nixfmt --check + markdownlint + shellcheck/shfmt on scripts.
lint: lint-nim lint-nix lint-markdown lint-shell

# No `grammars` dependency: this recipe only runs `nim check`, which never
# links, and `treesitter_ffi.nim` no longer `{.compile.}`s the grammar C
# sources -- so there is nothing here for the grammars to resolve. Lint
# therefore skips the archive build. Verified: `nim check` on `treesitter_ffi.nim` succeeds
# with `build/grammars/` absent entirely.
lint-nim:
    @mkdir -p test-logs
    {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc src/isonim_tui.nim 2>&1 | tee test-logs/lint-nim.log
    {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on tools/fasthtml_ask/fasthtml_ask.nim 2>&1 | tee -a test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

lint-markdown:
    #!/usr/bin/env bash
    set -euo pipefail
    command -v markdownlint-cli2 >/dev/null
    inventory=$(mktemp)
    trap 'rm -f "$inventory"' EXIT
    git ls-files -z -- '*.md' > "$inventory"
    documents=()
    while IFS= read -r -d '' document; do
      documents+=("$document")
    done < "$inventory"
    if (( ${#documents[@]} == 0 )); then
      echo "No tracked Markdown documents" >&2
      exit 1
    fi
    markdownlint-cli2 "${documents[@]}"

# Shell linting per repo-requirements §8 (table row: Shell | shfmt | shellcheck).
# Both binaries are provided by the dev shell (flake.nix). Outside the dev
# shell we degrade gracefully so a developer running `just lint` from a
# bare zsh still gets the Nim / Nix / Markdown checks.
lint-shell:
    @mkdir -p test-logs
    @if command -v shellcheck >/dev/null 2>&1; then \
      shellcheck scripts/*.sh 2>&1 | tee test-logs/lint-shell.log; \
    else \
      echo "shellcheck not available; skipping (run in nix develop)"; \
    fi
    @if command -v shfmt >/dev/null 2>&1; then \
      shfmt -d -i 2 -ci scripts/*.sh 2>&1 | tee -a test-logs/lint-shell.log; \
    else \
      echo "shfmt not available; skipping (run in nix develop)"; \
    fi

format: format-nim format-nix format-shell

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/isonim_tui.nim src/isonim_tui/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

format-shell:
    @if command -v shfmt >/dev/null 2>&1; then \
      shfmt -w -i 2 -ci scripts/*.sh; \
    else \
      echo "shfmt not available; skipping shell formatting"; \
    fi

# Single-source-of-truth version bump (§6).
bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' isonim_tui.nimble

# --- Charter matrix (memory managers x compile modes x threading) ---
#
# Each `test-<axis>` recipe runs the full test list under one configuration.
# CI runs them in parallel via the matrix in .github/workflows/ci.yml.

test-arc:
    just _matrix arc release on
    just _matrix arc debug on
    just _matrix arc danger on

test-orc:
    just _matrix orc release on
    just _matrix orc debug on
    just _matrix orc danger on

test-refc:
    just _matrix refc release on
    just _matrix refc debug on
    just _matrix refc danger on

# There is no `--threads:off` cell. The drivers are built on a reader
# thread and `system.Channel`, so isonim-tui requires `--threads:on` by
# design (not a failure being hidden); `src/isonim_tui.nim` refuses to
# compile without it.

# Sanitizers (Linux/amd64 only).
test-asan: grammars
    @mkdir -p test-logs
    @for mode in release danger; do \
      for t in {{tests}}; do \
        echo "[asan/$mode] $t"; \
        CC=clang CXX=clang++ \
        {{rq}} nim c {{nim-flags}} {{src-paths}} \
          --mm:orc -d:$mode -d:useMalloc --threads:on \
          --cc:clang \
          --passC:-fsanitize=address --passL:-fsanitize=address \
          --debugger:native \
          -r $t 2>&1 | tee -a test-logs/asan-$mode.log; \
      done; \
    done

# UndefinedBehaviorSanitizer. Every report aborts the suite: clang's default
# handler prints and returns, which left the binary exiting 0 whatever UBSan
# saw. `-fno-sanitize-recover=undefined` goes on the compile and the link
# line alike.
#
# `tests/ubsan-function.ignorelist` turns off the `function` check in
# Nim-generated C only: ORC's trace/destroy calls and nil-environment closure
# calls go through a differently typed pointer by design. The check stays on
# for hand-written C and C++ (Yoga), and every other check stays on
# everywhere. `tests/test_ubsan_fatal.nim` reads these flags and proves all
# of that.
test-ubsan: grammars
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[ubsan] $t"; \
      CC=clang CXX=clang++ \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --cc:clang \
        --passC:-fsanitize=undefined --passL:-fsanitize=undefined \
        --passC:-fno-sanitize-recover=undefined \
        --passL:-fno-sanitize-recover=undefined \
        --passC:-fsanitize-ignorelist={{justfile_directory()}}/tests/ubsan-function.ignorelist \
        -r $t 2>&1 | tee -a test-logs/ubsan.log; \
    done

# A local diagnostic, not a CI gate: every threaded test reports the data
# race and the locked-mutex destroy inside Nim's own `system.Channel`
# (see the comment above the `sanitizers` job in .github/workflows/ci.yml).
# Read the reports for frames outside lib/system/channels_builtin.nim.
test-tsan: grammars
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[tsan] $t"; \
      CC=clang CXX=clang++ \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --cc:clang \
        --passC:-fsanitize=thread --passL:-fsanitize=thread \
        -r $t 2>&1 | tee -a test-logs/tsan.log; \
    done

test-lsan: grammars
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[lsan] $t"; \
      CC=clang CXX=clang++ \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --cc:clang \
        --passC:-fsanitize=leak --passL:-fsanitize=leak \
        -r $t 2>&1 | tee -a test-logs/lsan.log; \
    done

# A local diagnostic, not a CI gate: every test fails on the "possibly
# lost" block that `std/unittest` keeps referenced until exit (see the
# comment above the `sanitizers` job in .github/workflows/ci.yml). Read the
# "definitely lost" and invalid-access reports, not the exit status.
test-valgrind: grammars
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p test-logs
    for t in {{tests}}; do
      out=test-logs/valgrind-$(basename $t .nim)
      echo "[valgrind] $t"
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --debugger:native \
        -o:$out $t 2>&1 | tee -a test-logs/valgrind.log
      {{rq}} valgrind --leak-check=full --show-leak-kinds=all --error-exitcode=1 \
        --child-silent-after-fork=yes \
        $out 2>&1 | tee -a test-logs/valgrind.log
      ec=${PIPESTATUS[0]}
      if [ $ec -ne 0 ]; then
        echo "valgrind reported errors for $t (exit=$ec)"
        exit $ec
      fi
    done

test-all: test-arc test-orc test-refc
    @echo "Charter primary matrix complete."

# Internal: one matrix cell.  $1=mm, $2=mode, $3=threads
_matrix mm mode threads: grammars
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

# Clean test-logs and nim caches.
clean:
    rm -rf test-logs nim-cache
    find tests -maxdepth 1 -type f -executable -name "test_*" -not -name "*.nim" -delete

# --- Benchmarks ---
#
# The M24 benchmark suite lives under `benchmarks/` (one source per metric), driven by
# `scripts/collect-benchmark-metrics.sh` which writes
# `bench-results/benchmark_results.json` in github-action-benchmark
# format. `scripts/render-bench-report.sh` produces the
# self-contained `bench-results/report.html`.
#
# Both recipes accept an optional argument: pass "--quick" to run the
# abbreviated CI variant.

bench *FLAGS: grammars
    @mkdir -p bench-results
    bash scripts/collect-benchmark-metrics.sh {{FLAGS}}
    bash scripts/render-bench-report.sh
    @echo "[bench] results: bench-results/benchmark_results.json" >&2
    @echo "[bench] report:  bench-results/report.html" >&2

bench-quick:
    just bench --quick

# --- Windows lane (M10) ---
#
# `check-windows-cross` cross-checks the Windows code path from a Linux
# host using `nim check --os:windows`. This does NOT need a mingw cross
# compiler — Nim's frontend (lexer, parser, semantic check) runs to
# completion before the C compiler is invoked, so all the Windows-only
# imports (kernel32 procs, ReadConsoleInputW, SetConsoleCtrlHandler,
# etc.) are validated. Mirrors the gate nim-termctl ships.
#
# The Windows tests themselves run on the real Windows lane below.
# `nim check` only -- see the note on `lint-nim` for why `grammars` is not
# a dependency here.
#
# Every test is checked too, because the Windows repro leg builds every test:
# a test that does not compile under `--os:windows` (an identifier only
# exported off Windows, say) fails that leg, and this recipe catches it
# from Linux first. `pipefail` makes a failed check fail the recipe; before
# it, the exit status was `tee`'s.
check-windows-cross:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p test-logs
    {{rq}} nim check {{nim-flags}} {{src-paths}} --os:windows --mm:orc \
      src/isonim_tui/drivers/windows_driver.nim 2>&1 | \
      tee test-logs/check-windows-cross.log
    for t in {{tests}}; do
      echo "[windows-cross-check] $t"
      {{rq}} nim check {{nim-flags}} {{src-paths}} --os:windows --mm:orc \
        --threads:on "$t" 2>&1 | tee -a test-logs/check-windows-cross.log
    done

# Native Windows lane — runs on `windows-latest` in CI. Builds and runs
# the M10 WindowsDriver tests against the real Win32 Console API. The
# `when defined(windows)` guards in each test file flip on, exercising
# `ReadConsoleInputW` / `WriteConsoleInputW` / `GetConsoleMode` /
# `SetConsoleCtrlHandler` / `GenerateConsoleCtrlEvent` end-to-end.
#
# Linux-only tests (the `test_posix_driver_*` files that import
# `std/posix` unconditionally) aren't part of this lane — those run
# on the Linux + macOS lanes via `just test`. The windows-driver tests
# also appear in the main `tests` list so the Linux matrix compiles
# them (with `skip()` on the runtime side) — that's the cross-platform
# scaffolding regression gate.
test-windows:
    @mkdir -p test-logs
    @for t in {{windows-driver-tests}}; do \
      echo "[windows] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -r $t 2>&1 | tee -a test-logs/windows.log; \
    done

# The flake's package (`nix build .#default`), as CI's `nix-build` job runs it.
# Through `{{rq}}` the build takes a RunQuota lease, and RunQuota's nix adapter
# bounds its jobs and cores to the grant; without RunQuota it is the plain
# `nix build`.
nix-build:
    {{rq}} nix build .#default

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh

# Consume real owning benchmark output; run `just bench --quick` first.
# These refusal fixtures never measure or publish a reference baseline.
bench-tools-test:
    node tools/test-benchmark-directions.mjs bench-results/benchmark_results.json benchmarks/metric-directions.json "$(git rev-parse HEAD)"

# The gate for the `{{rq}}` bridge: every bridged recipe above takes a lease
# for each heavy command, and two sessions at once stay inside one budget
# (`tests/test_runquota_bridge.sh`, with stand-in tools and a private RunQuota
# daemon); then the same run with `{{rq}}` stripped from the Justfile, which
# must fail. Needs `runquota` with the `run` verb and `runquotad` on PATH (or
# in RUNQUOTA_BIN_DIR).
test-runquota-bridge:
    bash tests/test_runquota_bridge.sh --require
    bash tests/test_runquota_bridge.sh --require --mutate-drop-bridge
