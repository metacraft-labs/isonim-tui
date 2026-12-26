#!/usr/bin/env bash
# scripts/bench-baseline-status.sh
#
# Report whether a published benchmark baseline exists for each channel, so
# the PR comparison runs only against a real baseline and says so plainly
# when there is none.
#
# The baseline is the github-action-benchmark history on the `gh-pages`
# branch: `perf/bench/data.js` (smaller-is-better channel) and
# `perf/bench-bigger/data.js` (bigger-is-better channel), under the name the
# action has in `.github/workflows/benchmark.yml`. It is published
# only by an isolated run on `dev`, so until the first such run there is
# nothing to compare against. That state is reported as a notice and in the
# job summary, and the hard-threshold gate still runs; it is never reported
# as a passed comparison.
#
# Writes `smaller=true|false` and `bigger=true|false` to $GITHUB_OUTPUT.
# Only "not found" (HTTP 404, for the branch or the file) or a file without
# that name means "no baseline". Any other failure to ask is an error, so an
# auth or network problem cannot pass for an empty baseline.
#
# Needs: gh, GH_TOKEN, GITHUB_REPOSITORY, GITHUB_OUTPUT.
set -euo pipefail

: "${GITHUB_REPOSITORY:?}" "${GITHUB_OUTPUT:?}"

probe() {
  # $1 = channel directory on gh-pages, $2 = the channel's name. Prints true
  # or false.
  local path="$1/data.js" out rc err
  err="$(mktemp)"
  set +e
  # The raw form: the JSON form leaves out the content of a file above 1 MiB.
  out="$(gh api -H 'Accept: application/vnd.github.raw+json' \
    "repos/${GITHUB_REPOSITORY}/contents/${path}?ref=gh-pages" 2>"$err")"
  rc=$?
  set -e
  # What gh says is kept apart from the file, whose text can hold anything.
  err="$(cat "$err"; rm -f -- "$err")"
  if [ "$rc" -eq 0 ]; then
    if grep -qF "\"$2\": [" <<<"$out"; then echo true; else echo false; fi
  elif grep -q 'HTTP 404' <<<"$err"; then
    echo false
  else
    echo "bench-baseline-status: could not determine whether gh-pages:${path} exists: ${err}" >&2
    return 1
  fi
}

smaller="$(probe perf/bench 'isonim-tui Performance (Linux)')"
bigger="$(probe perf/bench-bigger 'isonim-tui Performance (Linux), bigger is better')"
printf 'smaller=%s\nbigger=%s\n' "$smaller" "$bigger" >>"$GITHUB_OUTPUT"

for pair in "smaller:perf/bench:${smaller}" "bigger:perf/bench-bigger:${bigger}"; do
  IFS=: read -r channel dir present <<<"$pair"
  if [ "$present" = true ]; then
    echo "bench-baseline-status: ${channel} channel: baseline present at gh-pages:${dir}/data.js; comparing."
  else
    msg="No published ${channel}-is-better baseline yet (gh-pages:${dir}/data.js does not exist or has no history under this channel's name). This PR is NOT compared against a baseline on that channel; only the hard-threshold gate applies. The first isolated benchmark run on dev publishes the baseline."
    echo "::notice title=No benchmark baseline (${channel})::${msg}"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      printf -- '- **No benchmark baseline (%s):** %s\n' "$channel" "$msg" >>"$GITHUB_STEP_SUMMARY"
    fi
  fi
done
