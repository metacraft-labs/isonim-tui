#!/usr/bin/env bash
# scripts/collect-benchmark-metrics.sh
#
# Runs the isonim-tui M24 benchmark suite end-to-end:
#   1. Builds each per-metric benchmark binary under bench-results/_bin
#   2. Runs each one in turn (with optional --quick), capturing JSON
#   3. Merges every fragment into a single
#      bench-results/benchmark_results.json in github-action-benchmark
#      format.
#
# Usage:
#   scripts/collect-benchmark-metrics.sh [--quick]
#   scripts/collect-benchmark-metrics.sh --output-dir=DIR
#
# Diagnostic output goes to stderr; the merged JSON is written to
# bench-results/benchmark_results.json (no stdout writes — the file
# is the contract).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

QUICK=""
OUTPUT_DIR="$REPO_ROOT/bench-results"
KEEP_BINS=0
ONLY=""

for arg in "$@"; do
  case "$arg" in
    --quick) QUICK="--quick" ;;
    --keep-bins) KEEP_BINS=1 ;;
    --output-dir=*) OUTPUT_DIR="${arg#--output-dir=}" ;;
    --only=*) ONLY="${arg#--only=}" ;;
  esac
done

log() { echo "[bench-metrics] $*" >&2; }

mkdir -p "$OUTPUT_DIR"
BIN_DIR="$OUTPUT_DIR/_bin"
mkdir -p "$BIN_DIR"

# The source roots of the Nim libraries this repo consumes from its sibling
# producers (isonim, nim-termctl, nim-pty, nim-everywhere).
#
# Inside a Reprobuild action (`repro test` runs this script from the
# `test_m24_bench_full` execute edge) the engine names them in
# `REPRO_NIM_PATH_DIRS`, separated like PATH (`;` on Windows, `:`
# elsewhere). These are the roots the graph's own compiles get, and they are
# not always the sibling's working tree: isonim's library declares Yoga as a
# required submodule, so its root is an owned copy of `src/` with Yoga in
# place, which exists even where the sibling checkout's submodule was never
# initialised (CI clones siblings without submodules). Each root is passed as
# `--excludePath:<root> --path:<root>`, the projection the engine applies to
# its own `nim c` edges: Nim parses the command line, then the config files,
# then the command line again, and a repeated `--path` is not moved, so a
# plain `--path` would rank below the `../isonim/src` that `config.nims`
# adds. Excluding the root first makes the second pass put it back on top.
#
# Outside an action (`just bench` from a developer shell) the variable is
# unset, and the siblings' working trees are used, as `config.nims` does.
PRODUCER_PATHS=()
if [ -n "${REPRO_NIM_PATH_DIRS:-}" ]; then
  case "${OSTYPE:-}" in
    msys* | cygwin* | win32*) path_sep=';' ;;
    *) path_sep=':' ;;
  esac
  IFS="$path_sep" read -ra producer_roots <<<"$REPRO_NIM_PATH_DIRS"
  for root in "${producer_roots[@]}"; do
    [ -n "$root" ] || continue
    PRODUCER_PATHS+=("--excludePath:$root" "--path:$root")
  done
  log "Nim producer roots from REPRO_NIM_PATH_DIRS: ${producer_roots[*]}"
else
  PRODUCER_PATHS=(
    "--path:$REPO_ROOT/../isonim/src"
    "--path:$REPO_ROOT/../nim-termctl/src"
    "--path:$REPO_ROOT/../nim-pty/src"
    "--path:$REPO_ROOT/../nim-everywhere/src"
  )
fi

# The tree-sitter runtime the benchmarks link. `treesitter_ffi.nim` passes
# `-ltree-sitter` and leaves its resolution to whoever links.
#
# Inside a Reprobuild action the graph has built that runtime from pinned
# tree-sitter source into `build/tree-sitter-runtime/libtree-sitter.a`
# (action `isonim-tui.tree_sitter_runtime.archive` in `repro.nim`), and every
# test build edge gets `-I<root>/build/tree-sitter-runtime/src/lib/include`
# and `-L<root>/build/tree-sitter-runtime` for it. The bench test's execute
# edge runs after its build edge, which runs after the archive, so the
# archive exists by the time this script runs. Passing the same two flags
# links the benchmarks against the runtime the tests link, rather than
# whatever `libtree-sitter` the host has: the Windows environment has none,
# and the Linux dev shell's comes from nixpkgs, not from the pin. A missing
# archive here means the graph changed under the script, so it is an error,
# not a reason to fall back to a host library.
#
# Outside an action (`just bench`) nothing is added: the dev shell supplies
# the runtime, as it does for every other `just` recipe.
#
# Under Git for Windows' bash `$REPO_ROOT` reads `/c/...`, which the native
# gcc does not understand inside a `--passC:`/`--passL:` value (MSYS rewrites
# only arguments that are paths as a whole), so it is converted to `C:/...`.
TS_RUNTIME_FLAGS=()
if [ -n "${REPRO_NIM_PATH_DIRS:-}" ]; then
  ts_runtime_dir="$REPO_ROOT/build/tree-sitter-runtime"
  for required in "$ts_runtime_dir/libtree-sitter.a" \
    "$ts_runtime_dir/src/lib/include/tree_sitter/api.h"; do
    if [ ! -f "$required" ]; then
      log "ERROR: $required is missing; the graph's tree_sitter_runtime" \
        "actions should have produced it before this script ran"
      exit 1
    fi
  done
  case "${OSTYPE:-}" in
    msys* | cygwin*) ts_runtime_dir="$(cygpath -m "$ts_runtime_dir")" ;;
  esac
  TS_RUNTIME_FLAGS=(
    "--passC:-I$ts_runtime_dir/src/lib/include"
    "--passL:-L$ts_runtime_dir"
  )
  log "tree-sitter runtime from the graph: $ts_runtime_dir"
fi

NIM_PATHS=(
  "${PRODUCER_PATHS[@]}"
  "--path:$REPO_ROOT/src"
  "--path:$REPO_ROOT/tests"
  "--path:$REPO_ROOT/benchmarks"
  "--path:$REPO_ROOT/benchmarks/standard_app"
  "--path:$REPO_ROOT/../nim-faststreams"
  "--path:$REPO_ROOT/../nim-stew"
)

# --parallelBuild bounded by the CPUs this process may use (nproc reads
# the affinity mask); Nim's own default counts every host thread, which
# over-commits a CPU-capped CI container (see nim-flags in the Justfile).
NIM_FLAGS=(
  "--styleCheck:off"
  "--mm:orc"
  "-d:release"
  "--threads:on"
  "--hints:off"
  "--warnings:off"
  "--parallelBuild:$(nproc)"
  "${TS_RUNTIME_FLAGS[@]}"
)

# Ordered list of benchmark sources. Each name corresponds to
# benchmarks/<name>.nim and writes an array fragment to
# $OUTPUT_DIR/<name>.json.
ALL_BENCHES=(
  cold_start
  latency
  idle
  datatable_scroll
  compositor_diff
  memory
  animation
  css
  reactive
  snapshot
  input_parser
  vs_textual
)

if [ -n "$ONLY" ]; then
  IFS=',' read -ra BENCHES <<<"$ONLY"
else
  BENCHES=("${ALL_BENCHES[@]}")
fi

build_one() {
  local name="$1"
  local src="$REPO_ROOT/benchmarks/$name.nim"
  local out="$BIN_DIR/bench_$name"
  if [ ! -f "$src" ]; then
    log "ERROR: source not found: $src"
    return 1
  fi
  log "building $name"
  nim c "${NIM_FLAGS[@]}" "${NIM_PATHS[@]}" -o:"$out" "$src" >&2
}

run_one() {
  local name="$1"
  local out="$BIN_DIR/bench_$name"
  if [ ! -x "$out" ]; then
    log "ERROR: binary missing: $out"
    return 1
  fi
  log "running $name${QUICK:+ (quick)}"
  "$out" $QUICK --output-dir="$OUTPUT_DIR" --fragment="$name" >&2 || {
    log "WARN: $name exited non-zero; fragment may be missing"
  }
}

merge_fragments() {
  local merger="$BIN_DIR/merge_fragments"
  if [ ! -x "$merger" ]; then
    log "building merge_fragments helper"
    nim c "${NIM_FLAGS[@]}" "${NIM_PATHS[@]}" -o:"$merger" \
      "$REPO_ROOT/benchmarks/merge_fragments.nim" >&2
  fi
  log "merging fragments via merge_fragments helper"
  "$merger" "$OUTPUT_DIR" "${BENCHES[@]}" >&2
}

main() {
  for name in "${BENCHES[@]}"; do
    build_one "$name"
  done
  for name in "${BENCHES[@]}"; do
    run_one "$name"
  done

  merge_fragments

  log "summary:"
  if [ -f "$OUTPUT_DIR/benchmark_results.json" ]; then
    if command -v jq >/dev/null 2>&1; then
      jq -r '.[] | "  " + .name + ": " + (.value|tostring) + " " + .unit' \
        "$OUTPUT_DIR/benchmark_results.json" >&2 || true
    else
      log "(install jq for a pretty summary)"
    fi
  fi

  if [ "$KEEP_BINS" -eq 0 ]; then
    rm -rf "$BIN_DIR"
  fi
}

main "$@"
