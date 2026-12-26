## test_m24_benchmark_publishing_contract — where benchmark numbers may
## come from.
##
## A benchmark result is only worth keeping if it was measured without other
## work on the machine. isonim-tui therefore stores and publishes results
## (the PR comparison comment, and the gh-pages baseline in its two channels
## `perf/bench` and `perf/bench-bigger`) only from the CPU-isolated,
## single-tenant benchmark runner, selected by
## `[linux, x64, benchmark-isolated]`. Shared runners may run the suite as a
## pass/fail threshold gate and nothing more. The jobs that publish measure
## nothing and run nothing of the repository. This test reads
## `.github/workflows/benchmark.yml` and checks that contract:
##
##   * one job measures on exactly `[linux, x64, benchmark-isolated]` and
##     hands its two result files on as the artifact
##     `benchmark-measurement`; no other job uploads that artifact;
##   * every job that touches gh-pages, runs github-action-benchmark or
##     pushes needs that job and takes that artifact and no other;
##   * such a job checks out no source, sets up no dev shell and runs no
##     command of the repository; the verifier it runs is written out in the
##     workflow and equals tools/verify-benchmark-publication.mjs;
##   * write permission is held by those jobs only: contents for the job that
##     pushes, pull requests for the other; and every job runs for a pull
##     request only from a branch of this repository;
##   * one job publishes both channels to gh-pages, for the dev branch or an
##     explicit baseline request, and only if the measuring job passed; it
##     verifies the result before it pushes, changes nothing after that, and
##     no step up to the push has a condition of its own;
##   * the workflow starts only for a push, a pull request or by hand, and
##     no job or step of it may fail unnoticed;
##   * each channel has one name of its own, the same in the comparison, the
##     publication, the verifier and the baseline check: the action finds its
##     comment and its history by that name;
##   * the baseline check reports a baseline only for a channel whose
##     published file holds that name, and fails when it cannot read it;
##   * no job creates gh-pages (an orphan branch made on a shared runner is
##     how an unmeasured baseline would start);
##   * every other job that runs the suite gates on the hard thresholds and
##     holds no write permission;
##   * the isolated job's threshold gate always runs and decides the job, so
##     no baseline is published after a missed threshold;
##   * only the isolated job passes `--isolated` to the threshold gate, so
##     the wall-clock targets that only that runner measures faithfully
##     (`IsolatedThresholds` in benchmarks/check_thresholds.nim) fail only
##     that job.
##
## It does not check whether gh-pages already holds data on the remote. That
## is a fact about the remote, not about this source tree: the branch holds
## no measurement until the first isolated run on `dev` publishes one, and a
## checkout made by CI has no local gh-pages ref either way.
##
## MOCK POLICY: one stand-in. The baseline check runs as committed, with a
## `gh` that answers from files, because the real one needs a token and the
## network. Everything else reads the committed workflow file. The test
## matches YAML structurally (job headers at two spaces of indentation under
## `jobs:`) instead of parsing it, because the dev shell carries no YAML
## library and the workflow is written in that one shape; a job written in
## another shape fails `test_jobs_were_found` rather than passing unseen.

import unittest
import std/[os, osproc, streams, strtabs, strutils, tables, tempfiles]

# The checkout the test runs in, not the one it was compiled in: a cached
# binary may have been built in another workspace.
let repoRoot = getCurrentDir()
doAssert fileExists(repoRoot / "isonim_tui.nimble"),
  "run from the isonim-tui checkout root"
let workflowPath = repoRoot / ".github" / "workflows" / "benchmark.yml"
let verifierPath = repoRoot / "tools" / "verify-benchmark-publication.mjs"
const isolatedRunsOn = "[linux, x64, benchmark-isolated]"
const measurement = "name: benchmark-measurement\n"
const
  sameRepository =
    "github.event.pull_request.head.repo.full_name == github.repository"
  # Each job's whole condition is one of these; a longer or a wider one is
  # a fault.
  measureWhen = "github.event_name != 'pull_request' || " & sameRepository
  compareWhen = "!cancelled() && github.event_name == 'pull_request' && " &
    sameRepository & " && " &
    "needs.benchmark-isolated.outputs.measured == 'true' && " &
    "(needs.benchmark-isolated.outputs.baseline-smaller == 'true' || " &
    "needs.benchmark-isolated.outputs.baseline-bigger == 'true')"
  publishWhen = "(" & measureWhen & ") && (github.ref == 'refs/heads/dev' " &
    "|| (github.event_name == 'workflow_dispatch' && " &
    "inputs.bootstrap-dev-baseline))"

type Job = object
  name: string
  runsOn: string
  body: string

proc parseJobs(text: string): OrderedTable[string, Job] =
  ## Splits the `jobs:` mapping into one entry per job. A job header is a
  ## line of the form `  <name>:`; its body runs to the next header.
  result = initOrderedTable[string, Job]()
  var inJobs = false
  var current = ""
  for line in text.splitLines():
    if line == "jobs:":
      inJobs = true
      continue
    if not inJobs: continue
    if line.len > 0 and not line.startsWith(" ") and not line.startsWith("#"):
      break                      # a later top-level key ends `jobs:`
    if line.startsWith("  ") and not line.startsWith("   ") and
        line.strip().endsWith(":") and not line.strip().startsWith("#"):
      current = line.strip()[0 ..< ^1]
      result[current] = Job(name: current)
      continue
    if current.len == 0: continue
    let stripped = line.strip()
    if line.startsWith("    runs-on:") and not line.startsWith("     "):
      result[current].runsOn = stripped["runs-on:".len .. ^1].strip()
    if not stripped.startsWith("#"):
      result[current].body.add stripped & "\n"

proc yamlKey(line: string): string =
  ## The key a line sets, however it is spaced or quoted; "" for none.
  var text = line.strip()
  if text.startsWith("-"): text = text[1 .. ^1].strip()
  let colon = text.find(':')
  if colon > 0: text[0 ..< colon].strip().strip(chars = {'"', '\''}) else: ""

proc isKey(line: string): bool =
  ## Does the line set a key that is one plain word?
  let key = line.yamlKey
  key.len > 0 and key.allCharsInSet({'a'..'z', '0'..'9', '-'})

proc steps(job: Job): seq[string] =
  ## The job's steps, each with the line of its dash first.
  let start = job.body.find("\nsteps:\n")
  if start < 0: return
  for line in job.body[start + "\nsteps:\n".len .. ^1].splitLines():
    if line.startsWith("-") and line.isKey: result.add ""
    if result.len > 0: result[^1].add line & "\n"

proc conditions(step: string): seq[string] =
  for line in step.splitLines():
    if line.yamlKey == "if": result.add line[line.find(':') + 1 .. ^1].strip()

proc triggers(text: string): seq[string] =
  ## The events of the workflow's `on:` block.
  var inside = false
  for line in text.splitLines():
    if line.len > 0 and line[0] notin {' ', '#'}: inside = line == "on:"
    elif inside and line.startsWith("  ") and not line.startsWith("   ") and
        not line.strip().startsWith("#"):
      result.add line.yamlKey

proc publishes(job: Job): bool =
  ## Any of these makes a job a producer of stored or published results.
  for marker in ["gh-pages", "github-action-benchmark", "git push",
                 " push ", "auto-push: true", "comment-always"]:
    if marker in job.body: return true

proc condition(job: Job): string =
  ## The job's own `if:` on one line; the steps' conditions come later.
  let stop = job.body.find("\nsteps:\n")
  if stop < 0: return ""
  var inside = false
  for line in job.body[0 ..< stop].splitLines():
    if line.yamlKey == "if":
      inside = true
      let value = line[line.find(':') + 1 .. ^1].strip()
      if value notin [">-", ">"]: result.add value
    elif inside and line.isKey: return
    elif inside: result.add (if result.len > 0: " " else: "") & line

proc unguardedProblems(job: Job): seq[string] =
  ## In a job that pushes, every step up to the push runs only if all steps
  ## before it passed, and the verifier is one of them. So none of them has
  ## a condition of its own, and what follows the push is clean-up. Nothing
  ## between the verifier and the push changes what is pushed.
  const
    # Right after the end of the function, so nothing decides whether it runs.
    call = "\n}\nconsole.log(JSON.stringify(verifyPublication(\n"
    unchanged = """test -z "$(git -C "$smaller" status --porcelain)""" & "\""
    pushed = "git -C \"$smaller\" push origin gh-pages:gh-pages"
  let verify = job.body.find(call)
  let push = job.body.find("\n" & pushed & "\n")
  if verify < 0 or push < verify:
    result.add job.name & ": does not verify before it pushes"
    return
  if job.body.count(" push ") + job.body.count(" push\n") != 1:
    result.add job.name & ": pushes more than once"
  for line in job.body[verify .. push].splitLines():
    if "git " in line and line != unchanged:
      result.add job.name & ": works on what was verified: " & line
  for step in job.steps:
    for condition in step.conditions:
      result.add job.name & ": a step up to the push has a condition: " &
        condition
    if pushed in step: break

proc thresholdProblems(job: Job): seq[string] =
  ## The isolated job publishes only after its thresholds: that step runs
  ## whatever happened before, and its command is the last one of it.
  const gate = "dev-exec bash scripts/check-hard-thresholds.sh --isolated \\\n" &
    "bench-results/benchmark_results.json\n"
  var gates = 0
  for step in job.steps:
    if "check-hard-thresholds.sh" notin step: continue
    inc gates
    if step.conditions != @["always()"]:
      result.add job.name & ": the threshold gate does not always run"
    if not step.strip().endsWith(gate.strip()) or "set -euo pipefail\n" notin step:
      result.add job.name & ": the threshold gate does not decide the job"
  if gates != 1: result.add job.name & ": not exactly one threshold gate"

proc withoutBlankLines(text: string): string =
  for line in text.splitLines():
    if line.strip().len > 0: result.add line.strip() & "\n"

proc publishProblems(jobs: OrderedTable[string, Job]): seq[string] =
  ## What is wrong with the way results get from the measuring job to the
  ## jobs that publish them. Empty when the contract holds.
  var measuring: seq[string] = @[]
  var publishers = 0
  for job in jobs.values:
    if job.runsOn == isolatedRunsOn: measuring.add job.name
    let uploads = "uses: actions/upload-artifact@" in job.body and
      measurement in job.body
    if uploads != (job.runsOn == isolatedRunsOn):
      result.add job.name & ": only the isolated job hands on a measurement"
    if "continue-on-error" in job.body:
      result.add job.name & ": a job or a step of it may fail unnoticed"
  if measuring.len != 1:
    return result & @["not exactly one job on the isolated runner"]
  result.add jobs[measuring[0]].thresholdProblems
  for job in jobs.values:
    let wanted =
      if not job.publishes: measureWhen
      elif " push " in job.body: publishWhen
      else: compareWhen
    if job.condition != wanted:
      result.add job.name & ": runs on another condition: " & job.condition
    if not job.publishes:
      if ": write\n" in job.body:
        result.add job.name & ": measures and may write"
      if "permissions:\ncontents: read\n" notin job.body:
        result.add job.name & ": does not limit itself to reading"
      continue
    inc publishers
    if "\nneeds: " & measuring[0] & "\n" notin job.body and
        "\nneeds: [" & measuring[0] & "]\n" notin job.body:
      result.add job.name & ": publishes without the isolated job"
    if job.body.count("uses: actions/download-artifact@") != 1 or
        job.body.count(measurement) != 1:
      result.add job.name & ": takes its numbers from elsewhere"
    let pushes = " push " in job.body
    let grant = if pushes: "\ncontents: write\n" else: "\npull-requests: write\n"
    if job.body.count(": write\n") != 1 or grant notin job.body:
      result.add job.name & ": not exactly the one write permission it needs"
    if pushes:
      # `publishWhen` names no status function, so GitHub also requires the
      # success of the measuring job.
      result.add job.unguardedProblems
    for foreign in ["actions/checkout", "setup-dev-env", "dev-exec", "just ",
                    "nix ", "scripts/", "git show", "git clone", "uses: ./",
                    "node "]:
      if foreign in job.body:
        result.add job.name & ": runs code of the repository: " & foreign
  if publishers == 0: result.add "no job publishes"

let workflow = readFile(workflowPath)
let jobs = parseJobs(workflow)

suite "M24: benchmark publishing contract":
  test "test_jobs_were_found":
    check jobs.len >= 2
    for job in jobs.values:
      check job.runsOn.len > 0

  test "test_only_the_isolated_measurement_is_published":
    let problems = publishProblems(jobs)
    checkpoint problems.join("; ")
    check problems.len == 0
    check workflow.triggers == @["push", "pull_request", "workflow_dispatch"]
    # The workflow itself grants nothing beyond reading.
    check "\npermissions:\n  contents: read\n\njobs:\n" in workflow

  test "test_a_job_that_breaks_the_rule_is_found":
    # Each fault alone must be reported; an edit that finds nothing to
    # replace would prove nothing.
    for (original, fault) in [
      ("    needs: benchmark-isolated\n", ""),
      ("          name: benchmark-measurement\n          path: bench-results\n",
       "          name: benchmark-thresholds-report\n          path: bench-results\n"),
      ("      - name: Publish once without retries\n",
       "      - uses: actions/checkout@v5\n      - name: Publish\n"),
      ("      - name: Publish once without retries\n",
       "      - run: bash scripts/bench-baseline-status.sh\n      - name: P\n"),
      ("    permissions:\n      contents: read\n    outputs:\n",
       "    permissions:\n      contents: write\n    outputs:\n"),
      ("      contents: read\n      pull-requests: write\n",
       "      contents: write\n      pull-requests: write\n"),
      ("      contents: read\n      pull-requests: write\n",
       "      contents: write\n"),
      ("      (github.event_name != 'pull_request' ||",
       "      always() && (github.event_name != 'pull_request' ||"),
      ("      (github.ref == 'refs/heads/dev' ||",
       "      always() && (github.ref == 'refs/heads/dev' ||"),
      ("      (github.event_name != 'pull_request' ||",
       "      (true || github.event_name != 'pull_request' ||"),
      ("console.log(JSON.stringify(verifyPublication(", "console.log(String(("),
      ("    runs-on: [linux, x64, benchmark-isolated]\n",
       "    runs-on: [self-hosted, linux, x64]\n"),
      ("github.event.pull_request.head.repo.full_name == github.repository &&\n",
       "true &&\n"),
      ("inputs.bootstrap-dev-baseline))\n    #",
       "inputs.bootstrap-dev-baseline)) || github.event_name == 'push'\n    #"),
      ("inputs.bootstrap-dev-baseline))\n    #",
       "inputs.bootstrap-dev-baseline) || true)\n    #"),
      ("baseline-bigger == 'true')\n    needs:",
       "baseline-bigger == 'true') || github.event_name == 'push'\n    needs:"),
      ("      - name: Verify the combined publication\n",
       "      - name: Verify the combined publication\n        if: false\n"),
      ("      - name: Verify the combined publication\n",
       "      - if: github.event_name == 'push'\n        name: Verify\n"),
      ("      - name: Verify the combined publication\n",
       "      - name: Verify\n        continue-on-error: true\n"),
      ("      - name: Publish once without retries\n",
       "      - name: Publish once\n        if: always()\n"),
      ("      - name: Publish once without retries\n",
       "      - name: Publish once\n        if: ${{ !cancelled() }}\n"),
      ("    name: benchmark baseline (isonim-tui, dev)\n",
       "    name: benchmark baseline\n    continue-on-error: true\n"),
      ("      - name: Publish once without retries\n",
       "      - name: Publish once\n        \"if\": always()\n"),
      ("      - name: Publish once without retries\n",
       "      - name: Publish once\n        if : always()\n"),
      ("      - name: Publish once without retries\n",
       "      -  if: always()\n         name: Publish once\n"),
      ("            console.log(JSON.stringify(verifyPublication(",
       "            // console.log(JSON.stringify(verifyPublication("),
      ("            console.log(JSON.stringify(verifyPublication(",
       "            if (false)\n            console.log(JSON.stringify(verifyPublication("),
      ("            console.log(JSON.stringify(verifyPublication(",
       "            try { console.log(JSON.stringify(verifyPublication("),
      ("      - name: Verify the combined publication\n",
       "      - run: git -C benchmark-data-smaller push https://example.org/x gh-pages\n" &
         "      - name: Verify the combined publication\n"),
      ("          git -C \"$smaller\" push origin",
       "          git -C \"$smaller\" commit --amend --no-edit\n" &
         "          git -C \"$smaller\" push origin"),
      ("      - name: Hard-threshold gate\n        if: always()\n",
       "      - name: Hard-threshold gate\n        if: false\n"),
      ("      - name: Hard-threshold gate\n        if: always()\n",
       "      - name: Hard-threshold gate\n"),
      ("      - name: Hard-threshold gate\n        if: always()\n",
       "      - name: Hard-threshold gate\n        if: always()\n" &
         "        continue-on-error: true\n"),
      ("            bench-results/benchmark_results.json\n\n      # `benchmark-publish`",
       "            bench-results/benchmark_results.json || true\n\n      # `benchmark-publish`"),
      ("    name: benchmark (isonim-tui, Linux)\n",
       "    name: benchmark (isonim-tui, Linux)\n    continue-on-error: true\n"),
      ("      github.event.pull_request.head.repo.full_name == github.repository &&\n",
       "      github.event.pull_request.head.repo.full_name == github.repository &&\n" &
         "      startsWith(github.event.pull_request.title, 'bench: ') &&\n"),
      ("      - name: Prove a current dev source and a fresh publication parent\n",
       "      - timeout-minutes: 5\n        if: github.event_name == 'push'\n"),
      ("      - name: Verify the combined publication\n",
       "      - run: |\n          cd benchmark-data-smaller\n          git push\n" &
         "      - name: Verify the combined publication\n"),
    ]:
      checkpoint original & " -> " & fault
      check original in workflow
      check publishProblems(parseJobs(workflow.replace(original, fault))).len > 0

  test "test_a_harmless_edit_is_no_fault":
    for (original, edit) in [
      ("    needs: benchmark-isolated\n", "    needs: [benchmark-isolated]\n"),
      ("    name: benchmark comparison (isonim-tui, pull request)\n", ""),
      ("    if: >-\n      !cancelled()", "    if: >\n      !cancelled()"),
      ("    needs: benchmark-isolated\n    # Measures nothing",
       "    name: another\n    needs: benchmark-isolated\n    # Measures nothing"),
      ("      - name: Publish once without retries\n", "      - name: Push\n"),
      ("      - name: Remove all owned baseline-clone credentials\n",
       "      - name: Say so\n        if: failure()\n        run: echo failed\n" &
         "      - name: Remove all owned baseline-clone credentials\n"),
    ]:
      checkpoint original & " -> " & edit
      check original in workflow
      let problems = publishProblems(parseJobs(workflow.replace(original, edit)))
      checkpoint problems.join("; ")
      check problems.len == 0

  test "test_another_trigger_is_found":
    for trigger in ["pull_request_target:", "workflow_run:", "schedule:"]:
      let more = workflow.replace("  workflow_dispatch:\n",
        "  " & trigger & "\n  workflow_dispatch:\n")
      check more.triggers.len == 4

  test "test_publication_verifier_is_the_tested_tool":
    # From the function's header to its closing brace in the first column.
    let tool = readFile(verifierPath)
    const header = "export function verifyPublication("
    let start = tool.find(header)
    let stop = tool.find("\n}\n\nif (process.argv[1]")
    check start >= 0
    check stop > start
    let body = withoutBlankLines(tool[start + "export ".len ..< stop + 2])
    check body.count("\n") >= 40
    check body in withoutBlankLines(jobs["benchmark-publish"].body)

  test "test_one_job_publishes_both_channels":
    var found = 0
    for job in jobs.values:
      if " push " notin job.body: continue
      inc found
      check "gh-pages-branch: gh-pages" in job.body
      check "github.ref == 'refs/heads/dev' ||" in job.body
      check "benchmark-data-dir-path: perf/bench\n" in job.body
      check "benchmark-data-dir-path: perf/bench-bigger\n" in job.body
      check "push origin gh-pages:gh-pages" in job.body
    check found == 1
    # The action itself never pushes, for a PR comparison or a baseline.
    check "auto-push: true" notin workflow

  test "test_each_channel_has_its_own_name":
    let status = readFile(repoRoot / "scripts" / "bench-baseline-status.sh")
    let verifier = readFile(verifierPath)
    var names: seq[string] = @[]
    for (dir, tool) in {"perf/bench": "customSmallerIsBetter",
                        "perf/bench-bigger": "customBiggerIsBetter"}:
      var used: seq[string] = @[]
      for job in jobs.values:
        for step in job.steps:
          if "benchmark-data-dir-path: " & dir & "\n" notin step: continue
          check "tool: " & tool & "\n" in step
          for line in step.splitLines():
            if line.startsWith("name: \""): used.add line["name: \"".len ..< ^1]
      checkpoint dir & ": " & used.join("; ")
      check used.len == 2                 # the comparison and the publication
      check used[0] == used[1]
      check "['" & dir & "', '" & used[0] & "', '" & tool & "'" in verifier
      check "\"$(probe " & dir & " '" & used[0] & "')\"" in status
      names.add used[0]
    check names[0] != names[1]

  test "test_baseline_check_reads_the_published_files":
    const smallName = "isonim-tui Performance (Linux)"
    const bigName = smallName & ", bigger is better"
    let bash = findExe("bash", followSymlinks = false)
    require bash.len > 0
    let dir = createTempDir("isonim-tui-baseline-", "")
    defer: removeDir(dir)
    createDir(dir / "bin")
    # Answers as gh does: the file on stdout; for a failure what `<file>.err`
    # holds on stderr and exit 1. It knows only the two files' raw form.
    writeFile(dir / "bin" / "gh", """#!/usr/bin/env bash
want='Accept: application/vnd.github.raw+json'
[ "$#" = 4 ] && [ "$1 $2 $3" = "api -H $want" ] || exit 2
case $4 in
  'repos/o/r/contents/perf/bench/data.js?ref=gh-pages') f=small ;;
  'repos/o/r/contents/perf/bench-bigger/data.js?ref=gh-pages') f=big ;;
  *) exit 2 ;;
esac
cat "$ANSWERS/$f"
[ ! -e "$ANSWERS/$f.err" ] || { cat "$ANSWERS/$f.err" >&2; exit 1; }
""")
    setFilePermissions(dir / "bin" / "gh", {fpUserRead, fpUserWrite, fpUserExec})
    let env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env["PATH"] = dir / "bin" & PathSep & getEnv("PATH")
    env["ANSWERS"] = dir
    env["GITHUB_REPOSITORY"] = "o/r"
    env["GITHUB_OUTPUT"] = dir / "output"
    env.del "GITHUB_STEP_SUMMARY"
    proc history(names: varargs[string]): string =
      result = "window.BENCHMARK_DATA = {\n  \"entries\": {\n"
      for name in names:
        result.add "    \"" & name & "\": [\n      {\"commit\": " &
          "{\"message\": \"about HTTP 404 and " & bigName & "\"}}\n    ],\n"
    proc outcome(small, big: string; smallErr = "", bigErr = ""): string =
      ## The check's two outputs, or "failed" if it fails and writes none.
      for (name, text, err) in [("small", small, smallErr), ("big", big, bigErr)]:
        writeFile(dir / name, text)
        removeFile(dir / name & ".err")
        if err.len > 0: writeFile(dir / name & ".err", err & "\n")
      writeFile(dir / "output", "")
      # As in test_m24_bench_full: `bash` by its full path from PATH, and the
      # script by a relative one.
      let p = startProcess(bash, workingDir = repoRoot,
                           args = ["scripts/bench-baseline-status.sh"],
                           env = env, options = {poStdErrToStdOut})
      defer: p.close()
      checkpoint p.outputStream.readAll()
      let code = p.waitForExit()
      let wrote = readFile(dir / "output").splitWhitespace().join(" ")
      if code == 0: wrote
      elif wrote.len == 0: "failed"
      else: "failed after writing " & wrote
    const notFound = "gh: Not Found (HTTP 404)"
    let small = history(smallName)
    let big = history(smallName, bigName)
    check outcome(small, big) == "smaller=true bigger=true"
    # Published before the channel had its own name.
    check outcome(small, small) == "smaller=true bigger=false"
    check outcome("{}", big, smallErr = notFound) == "smaller=false bigger=true"
    check outcome(small, "{}", bigErr = notFound) == "smaller=true bigger=false"
    check outcome(small, "", bigErr = "gh: Server Error (HTTP 500)") == "failed"
    # A download that breaks off: the part that came holds both texts.
    check outcome(small, big, bigErr = "unexpected EOF") == "failed"
    check outcome(small, big, smallErr = "unexpected EOF") == "failed"

  test "test_no_job_creates_gh_pages":
    for job in jobs.values:
      checkpoint job.name
      check "--orphan" notin job.body
      check "checkout -b gh-pages" notin job.body
      check "switch -c gh-pages" notin job.body

  test "test_shared_runner_jobs_gate_only":
    var gates = 0
    for job in jobs.values:
      if job.runsOn == isolatedRunsOn: continue
      if "just bench" notin job.body: continue
      inc gates
      checkpoint job.name
      check not job.publishes
      check "check-hard-thresholds.sh" in job.body
      check "contents: read" in job.body
      check "--isolated" notin job.body
    check gates >= 1

  test "test_isolated_job_gates_isolated_thresholds":
    var found = 0
    for job in jobs.values:
      if job.runsOn != isolatedRunsOn: continue
      if "just bench" notin job.body: continue
      inc found
      checkpoint job.name
      check "check-hard-thresholds.sh --isolated" in job.body
    check found == 1
