#!/usr/bin/env bash
#
# test_runquota_bridge.sh — the recipes that still call the compiler, the C
# toolchain and the test binaries directly take a RunQuota lease through
# `{{rq}}`, and two sessions running them at once stay inside one shared
# budget.
#
# WHY IT EXISTS. `just build` and `just test` run through the Reprobuild graph,
# which leases every action itself. The other heavy recipes (the grammar
# archive `grammars`, the memory-manager matrix `_matrix` that CI's charter
# lane and `just test-matrix` run, `test-hmr`, `lint-nim`, the snapshot,
# real-terminal, sanitizer, valgrind and Windows recipes) put `{{rq}}`
# (`runquota.just`) in front of each heavy command. Without it every checkout,
# agent session or CI job on a host assumes it owns every core. A recipe that
# loses its prefix still passes, so this is the only thing that notices.
#
# WHAT IS REAL.
#   * the real `just` runs the REAL `Justfile` and `runquota.just` of this
#     repository, copied into two staged checkouts;
#   * a REAL `runquotad` on a private socket in a scratch directory, with a
#     one-slot budget, and the REAL `runquota run` bridge, found by the real
#     probe in `runquota.just`;
#   * peak concurrency is MEASURED by sampling /proc every 30 ms for the whole
#     contended run (counting live stub processes), not read from a log.
#
# WHAT IS MOCKED, AND WHY. `nim`, `cc`, `ar` and `valgrind` are STUB
# executables placed first on PATH, and the two grammar checkouts `grammars`
# reads (`../tree-sitter-nim`, `../tree-sitter-aiken`) are stand-in
# directories holding empty C sources. The real recipes compile and run over
# 170 suites per matrix point and compile a 42 MB parser; running them over to
# measure scheduling would measure the compiler. The property under test is which commands the
# Justfile hands to the bridge and that the bridge bounds them, so each stub
# stands in for "a process that holds one slot for a moment", and logs its argv
# and the RUNQUOTA_RUN_WIDTH it was started with. The `ar` stub also writes
# the one file the recipe checks for afterwards (the archive), as the real
# tool would. A stub never
# forks (a forked child would be a second process in the sampler), which is why
# it waits with a timed `read` on a FIFO instead of `sleep`.
#
# THE FALSIFYING MUTATION is built in: `--mutate-drop-bridge` strips `{{rq}} `
# from the staged Justfile. The run must then FAIL (no command gets a width,
# and the two contended sessions run at once, over the budget);
# `--mutate-drop-bridge` exits 0 only when it did fail.
#
# Run: bash tests/test_runquota_bridge.sh [--require] [--mutate-drop-bridge]
#
# Exit codes:
#   0  every check passed (with --mutate-drop-bridge: the mutated run failed,
#      as it must)
#   1  a check failed (with --mutate-drop-bridge: the mutated run PASSED,
#      which means the test cannot tell a bridged Justfile from an unbridged one)
#   3  not run: no `just`, no `runquota` with the `run` verb, no `runquotad`
#      beside it, or no /proc (with --require this is exit 1); the reason is
#      printed

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
require=0
mutate=0
for arg in "$@"; do
  case "${arg}" in
  --require) require=1 ;;
  --mutate-drop-bridge) mutate=1 ;;
  *)
    echo "unknown argument: ${arg}" >&2
    exit 2
    ;;
  esac
done

not_run() {
  echo "NOT RUN: $*" >&2
  if [ "${require}" -eq 1 ]; then exit 1; fi
  exit 3
}

budget_slots=1
# How long a stub holds its slot: short for the one-at-a-time recipes, which
# start about 2,300 commands between them, longer for the contended run, where
# the sampler has to see the overlap the budget must prevent.
quick_seconds=0.02
contended_seconds=0.1
# A hung daemon or a lost grant must fail the test, not hang it.
deadline_seconds=600

[ -d /proc/self ] || not_run "no /proc: the sampler reads /proc/<pid>/cmdline (Linux only)"
command -v just >/dev/null 2>&1 || not_run "no just on PATH"
rq_cli="$(command -v runquota 2>/dev/null || true)"
[ -n "${RUNQUOTA_BIN_DIR:-}" ] && rq_cli="${RUNQUOTA_BIN_DIR}/runquota"
[ -n "${rq_cli}" ] && [ -x "${rq_cli}" ] || not_run "no runquota on PATH (or in RUNQUOTA_BIN_DIR)"
rq_dir="$(dirname "${rq_cli}")"
rqd="${rq_dir}/runquotad"
[ -x "${rqd}" ] || not_run "no runquotad beside ${rq_cli}"
# A runquota that predates `run` prints its usage and exits 0 for it.
if ! "${rq_cli}" run --adapter list 2>/dev/null | grep -q '^adapters'; then
  not_run "${rq_cli} has no \`run\` verb"
fi

checks=0
failures=0
ok() {
  checks=$((checks + 1))
  printf '  [OK]     %s\n' "$*"
}
bad() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  printf '  [FAILED] %s\n' "$*"
}

# A short parent: a Unix socket path is limited to about 100 bytes.
work="$(mktemp -d /tmp/tuibrq.XXXXXX)"
daemon_pid=""
sampler_pid=""
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  if [ -n "${sampler_pid}" ]; then kill "${sampler_pid}" 2>/dev/null || true; fi
  # Only the daemon this script started: by its recorded PID, and only while
  # that PID is alive and its command line still names this run's directory.
  if [ -n "${daemon_pid}" ] && kill -0 "${daemon_pid}" 2>/dev/null &&
    ps -ww -o command= -p "${daemon_pid}" 2>/dev/null | grep -qF -- "${work}"; then
    kill "${daemon_pid}" 2>/dev/null || true
    wait "${daemon_pid}" 2>/dev/null || true
  fi
  rm -rf "${work:?}"
}
trap cleanup EXIT

# --- the stub toolchain ------------------------------------------------------
stubs="${work}/stubs"
mkdir -p "${stubs}"
mkfifo "${stubs}/hold"
log="${work}/stub.log"
: >"${log}"
cat >"${stubs}/nim" <<'STUB'
#!/usr/bin/env bash
# Stub tool: holds one slot for TUIBRQ_STUB_SECONDS and logs how it was
# started. No fork, so exactly one process per invocation is visible to the
# sampler.
case "${1:-}" in --version) echo "stub"; exit 0 ;; esac
here="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
tool="${BASH_SOURCE[0]##*/}"
printf 'start %s %s %s width=%s argv=%s\n' "${EPOCHREALTIME}" "${TUIBRQ_SESSION:-}" \
	"${tool}" "${RUNQUOTA_RUN_WIDTH:--}" "$*" >>"${TUIBRQ_LOG}"
# The file the recipe reads back after the real tool: `ar rcs <archive> ...`
# writes the archive.
case "${tool}" in
ar) : >"$2" ;;
esac
read -r -t "${TUIBRQ_STUB_SECONDS}" -u 9 9<>"${here}/hold"
printf 'end %s %s\n' "${EPOCHREALTIME}" "${TUIBRQ_SESSION:-}" >>"${TUIBRQ_LOG}"
exit 0
STUB
for tool in cc ar valgrind; do
  cp "${stubs}/nim" "${stubs}/${tool}"
done
chmod +x "${stubs}/nim" "${stubs}/cc" "${stubs}/ar" "${stubs}/valgrind"

# --- staged checkouts of this repository's Justfile -------------------------
stage() {
  local dir="$1"
  mkdir -p "${dir}"
  cp "${repo_root}/Justfile" "${repo_root}/runquota.just" "${dir}/"
  if [ "${mutate}" -eq 1 ]; then
    # The falsifying mutation: no bridge in any recipe.
    sed -i 's/{{rq}} //' "${dir}/Justfile"
  fi
}
stage "${work}/co-a"
stage "${work}/co-b"
# The two grammar checkouts `grammars` reads, beside the staged checkouts,
# with the three committed C sources it compiles.
mkdir -p "${work}/tree-sitter-nim/src" "${work}/tree-sitter-aiken/src"
: >"${work}/tree-sitter-nim/src/parser.c"
: >"${work}/tree-sitter-nim/src/scanner.c"
: >"${work}/tree-sitter-aiken/src/parser.c"

# --- a private daemon with a small budget ------------------------------------
sock="${work}/d.sock"
export RUNQUOTA_SOCKET="${sock}"
export RUNQUOTA_ENDPOINT_SCOPE=private
# A lease this test itself runs under (a leasing wrapper, CI) exports its width and
# stats key; a stand-in that inherited them would count as leased with the
# bridge removed, so they go too.
unset RUNQUOTA_USER_ENDPOINT_DIR RUNQUOTA_ENDPOINT_GROUP RUNQUOTA_ENDPOINT_OWNER_UID \
  RUNQUOTA_EXIT_WITH_PARENT RUNQUOTA_EXIT_WITH_PARENT_PID LISTEN_PID LISTEN_FDS \
  LISTEN_FDNAMES RUNQUOTA_PARENT_LEASE RUNQUOTA_RUN_WIDTH RUNQUOTA_RUN_STATS_KEY RQ
"${rqd}" --socket "${sock}" --host-config "${work}/host.toml" \
  --host-identity-file "${work}/host-id" --estimate-db "${work}/est.sqlite" \
  --no-write-stats --ambient-sample-interval-millis 0 \
  --memory-pressure-source unavailable --cpu-milli $((budget_slots * 1000)) \
  >"${work}/daemon.log" 2>&1 &
daemon_pid=$!
up=0
for _ in $(seq 1 100); do
  if "${rq_cli}" status >/dev/null 2>&1; then
    up=1
    break
  fi
  sleep 0.1
done
if [ "${up}" -ne 1 ]; then
  echo "the private daemon did not answer on ${sock}:" >&2
  cat "${work}/daemon.log" >&2
  exit 1
fi

echo "=== the bridged recipes on a ${budget_slots}-slot budget ==="
echo "    runquota: ${rq_cli}  ($("${rq_cli}" --version 2>&1 | head -1))"
[ "${mutate}" -eq 1 ] && echo "    MUTATION: {{rq}} removed from the staged Justfile"
echo

# run_recipe SESSION SECONDS RECIPE ARGS... -> exit status of `just RECIPE ARGS...`
run_recipe() {
  local session="$1" seconds="$2"
  shift 2
  (
    cd "${work}/co-${session}" || exit 99
    export TUIBRQ_LOG="${log}" TUIBRQ_STUB_SECONDS="${seconds}"
    export TUIBRQ_SESSION="tui-${session}"
    # `grammars` runs "${CC:-cc}" and "${AR:-ar}": the stubs, not whatever
    # compiler the calling shell names.
    unset CC AR
    export PATH="${stubs}:${rq_dir}:${PATH}"
    timeout "${deadline_seconds}" just "$@" >>"${work}/out-${session}.txt" 2>&1
  )
}

# The suite lists the recipes loop over, read from the staged Justfile so the
# expected counts follow it.
list_len() {
  sed -n "s/^$1 := \"\\(.*\\)\"\$/\\1/p" "${work}/co-a/Justfile" | wc -w
}
n_tests="$(list_len tests)"
n_real="$(list_len real-terminal-tests)"
n_windows="$(list_len windows-driver-tests)"
if [ "${n_tests}" -lt 1 ] || [ "${n_real}" -lt 1 ] || [ "${n_windows}" -lt 1 ]; then
  echo "could not read the suite lists from the Justfile (tests=${n_tests}" \
    "real-terminal-tests=${n_real} windows-driver-tests=${n_windows})" >&2
  exit 1
fi

# --- 1. every bridged recipe, one at a time: each heavy command has a lease ---
# recipe|its arguments|how many stub commands it must start
#
# `grammars` comes first: it compiles the three grammar sources and archives
# them (4 commands). Every later recipe that depends on
# it finds the archive up to date and adds nothing.
cases=(
  "grammars||4"
  "_matrix|orc release on|${n_tests}"
  "test-matrix||$((3 * n_tests + 2))"
  "test-hmr||2"
  "test-real-agent-hmr||1"
  "test-snapshots||4"
  "test-real-terminal||${n_real}"
  "test-cross-emulator||1"
  "lint-nim||$((n_tests + 1))"
  "test-asan||$((2 * n_tests))"
  # One extra command: the fatal-UB probe runs before the suite loop.
  "test-ubsan||$((n_tests + 1))"
  "test-tsan||${n_tests}"
  "test-lsan||${n_tests}"
  "test-valgrind||$((2 * n_tests))"
  "check-windows-cross||$((n_tests + 1))"
  "test-windows||${n_windows}"
)
for c in "${cases[@]}"; do
  IFS='|' read -r recipe args want <<<"${c}"
  before="$(grep -c '^start ' "${log}" || true)"
  # shellcheck disable=SC2086 # the arguments are words
  run_recipe a "${quick_seconds}" "${recipe}" ${args}
  rc=$?
  runs="$(grep '^start ' "${log}" | tail -n +"$((before + 1))")"
  n="$(printf '%s' "${runs}" | grep -c '^start ' || true)"
  unleased="$(printf '%s' "${runs}" | grep -vc ' width=[1-9]' || true)"
  if [ "${rc}" -ne 0 ]; then
    bad "just ${recipe} ${args}: exited ${rc}; last lines:"
    tail -n 6 "${work}/out-a.txt" | sed 's/^/             /'
  elif [ "${n}" -ne "${want}" ]; then
    bad "just ${recipe} ${args}: started ${n} heavy commands, expected ${want}"
  elif [ "${unleased}" -ne 0 ]; then
    bad "just ${recipe} ${args}: ${unleased} of ${n} heavy commands ran with no lease (no RUNQUOTA_RUN_WIDTH): the recipe is not routed through {{rq}}"
  else
    ok "just ${recipe} ${args}: all ${n} heavy commands ran under a lease"
  fi
done

for tool in cc ar valgrind; do
  if grep -q "^start .* ${tool} width=[1-9]" "${log}"; then
    ok "${tool} ran under a lease"
  else
    bad "${tool} never ran under a lease"
  fi
done
# One awk pass over the file, not `grep ... | grep -q`: under `pipefail` the
# `-q` reader exits at its first match, the writer then dies of SIGPIPE on a
# log this size (about 2,300 lines), and the pipeline reports failure even
# though the flag is there.
#
# The Justfile already passes `--parallelBuild:<num_cpus>` to every `nim`
# call, so the flag being present proves nothing. RunQuota's nim adapter
# lowers it to the granted width for compile commands (`nim c|cpp|js|compile`,
# not `nim check`), so every such call must have run under a lease and carry
# exactly that width. On a host whose own CPU count equals the grant (1 here)
# the two cannot be told apart; the width check still fails without the lease.
pb="$(awk '
  /^start / && match($0, / nim width=[^ ]* argv=/) {
    w = substr($0, RSTART + 11, RLENGTH - 17)
    a = substr($0, RSTART + RLENGTH)
    if (a !~ /^(c|cpp|js|compile) /) next
    n++
    if (w !~ /^[0-9]+$/) { bad++; next }
    if (match(a, /--parallelBuild:[0-9]+/) && substr(a, RSTART + 16, RLENGTH - 16) == w) good++
    else bad++
  }
  END { printf "%d %d %d", n, good, bad }' "${log}")"
read -r pb_n pb_good pb_bad <<<"${pb}"
if [ "${pb_n}" -gt 0 ] && [ "${pb_bad}" -eq 0 ]; then
  ok "the nim adapter set --parallelBuild to the granted width on all ${pb_n} compiles"
else
  bad "--parallelBuild matched the granted width on ${pb_good} of ${pb_n} nim compiles"
fi

# --- 2. two sessions at once share the budget --------------------------------
peak_file="${work}/peak"
stop_file="${work}/stop"
echo 0 >"${peak_file}"
# The stubs are recognised by their directory in /proc/<pid>/cmdline; the
# bracket keeps the sampler's own grep from matching itself.
stub_pat="${stubs%?}[${stubs: -1}]/"
(
  peak=0
  while [ ! -e "${stop_file}" ]; do
    n="$(grep -l -a -E -- "${stub_pat}" /proc/[0-9]*/cmdline 2>/dev/null | wc -l)"
    if [ "${n}" -gt "${peak}" ]; then
      peak="${n}"
      echo "${peak}" >"${peak_file}"
    fi
    sleep 0.03
  done
) &
sampler_pid=$!
run_recipe a "${contended_seconds}" _matrix orc debug on &
pa=$!
run_recipe b "${contended_seconds}" _matrix orc debug on &
pb=$!
wait "${pa}"
rca=$?
wait "${pb}"
rcb=$?
: >"${stop_file}"
wait "${sampler_pid}" 2>/dev/null || true
sampler_pid=""
peak="$(cat "${peak_file}")"
if [ "${rca}" -eq 0 ] && [ "${rcb}" -eq 0 ]; then
  ok "two concurrent \`just _matrix orc debug on\` sessions both exited 0"
else
  bad "concurrent sessions exited ${rca} and ${rcb}"
fi
if [ "${peak}" -ge 1 ] && [ "${peak}" -le "${budget_slots}" ]; then
  ok "sampled peak ${peak} <= budget ${budget_slots} across both sessions"
else
  bad "sampled peak ${peak} is outside 1..${budget_slots} (the budget)"
fi

echo
if [ "${failures}" -eq 0 ]; then
  echo "RESULT: OK (${checks} checks)"
  result=0
else
  echo "RESULT: FAILED (${failures} of ${checks} checks)"
  result=1
fi
if [ "${mutate}" -eq 1 ]; then
  if [ "${result}" -ne 0 ]; then
    echo "MUTATION KILLED: the unbridged Justfile failed the test, as it must"
    exit 0
  fi
  echo "MUTATION SURVIVED: the unbridged Justfile passed; this test cannot see the bridge"
  exit 1
fi
exit "${result}"
