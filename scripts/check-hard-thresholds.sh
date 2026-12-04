#!/usr/bin/env bash
# scripts/check-hard-thresholds.sh
#
# Hard-failure gate. Reads bench-results/benchmark_results.json and
# fails (exit 1) when any of these absolute targets are exceeded:
#
#   Cold start to first paint    < 50 ms
#   Input latency p50            < 16 ms
#   Input latency p99            < 33 ms
#   Idle CPU                     < 0.5 %
#   RSS at idle (standard app)   < 30 MB
#   RSS per added widget         <= 20 KB (see benchmarks/check_thresholds.nim)
#   Strip cache hit rate         > 95 %
#
# With --isolated it also fails when the isolated-only targets are
# exceeded:
#
#   DataTable initial paint      < 50 ms
#
# Only the `benchmark-isolated` job passes --isolated. Those targets are
# wall-clock figures that a shared runner measures together with the load
# of whatever else it runs, so the shared `benchmark-gate` job reports
# them (INFO lines) without failing on them. The lists live in
# benchmarks/check_thresholds.nim.
#
# Usage: check-hard-thresholds.sh [--isolated] [results-json]
#
# These mirror the absolute targets in the M24 milestone test list
# ("bench_*_meets_target"). The CI workflow combines this gate with
# github-action-benchmark's relative 120% baseline check; together they
# implement the spec's hard-threshold table.
#
# When run locally with no JSON file, the script returns 0 (no-op).
# When the JSON exists but is malformed, it returns 1 — the contract
# is "the file must be readable".

set -euo pipefail

ISOLATED=()
INPUT=""
for arg in "$@"; do
  case "$arg" in
    --isolated) ISOLATED=(--isolated) ;;
    -*)
      echo "[hard-threshold] unknown option: $arg" >&2
      exit 64
      ;;
    *)
      if [ -n "$INPUT" ]; then
        echo "usage: $0 [--isolated] [results-json]" >&2
        exit 64
      fi
      INPUT="$arg"
      ;;
  esac
done
INPUT="${INPUT:-bench-results/benchmark_results.json}"

if [ ! -f "$INPUT" ]; then
  echo "[hard-threshold] $INPUT not found; skipping (run scripts/collect-benchmark-metrics.sh first)" >&2
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# We use a small Nim helper because the merge/render scripts already do.
# This keeps the dependency surface aligned with `nix develop` (no Python).
HELPER="$REPO_ROOT/bench-results/_bin/check_thresholds"
HELPER_SRC="$REPO_ROOT/benchmarks/check_thresholds.nim"
# Rebuild when the source is newer than the cached helper: a helper built
# from an older source would apply an older threshold list, and one that
# predates --isolated would read that flag as the input path, find no such
# file and pass without checking anything.
if [ ! -x "$HELPER" ] || [ "$HELPER_SRC" -nt "$HELPER" ]; then
  mkdir -p "$(dirname "$HELPER")"
  nim c --styleCheck:off --hints:off --warnings:off \
    --mm:orc -d:release \
    --path:"$REPO_ROOT/src" \
    -o:"$HELPER" \
    "$HELPER_SRC" >&2
fi

"$HELPER" "${ISOLATED[@]}" "$INPUT"
