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
##     verifies the result before it pushes, and no step up to the push has a
##     condition of its own or may fail unnoticed;
##   * no job creates gh-pages (an orphan branch made on a shared runner is
##     how an unmeasured baseline would start);
##   * every other job that runs the suite gates on the hard thresholds and
##     holds no write permission;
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
## MOCK POLICY: no mocks. The test reads the committed workflow file. It
## matches YAML structurally (job headers at two spaces of indentation under
## `jobs:`) instead of parsing it, because the dev shell carries no YAML
## library and the workflow is written in that one shape; a job written in
## another shape fails `test_jobs_were_found` rather than passing unseen.

import unittest
import std/[os, strutils, tables]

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

proc publishes(job: Job): bool =
  ## Any of these makes a job a producer of stored or published results.
  for marker in ["gh-pages", "github-action-benchmark", "git push",
                 " push origin", "auto-push: true", "comment-always"]:
    if marker in job.body: return true

proc condition(job: Job): string =
  ## The job's own `if:` on one line; the steps' conditions come later.
  let start = job.body.find("if: ")
  let stop = job.body.find("\nruns-on: ")
  if start < 0 or stop < start: return ""
  for line in job.body[start + "if: ".len .. stop].splitLines():
    if line.startsWith("needs: "): break
    if line != ">-" and line.len > 0:
      result.add (if result.len > 0: " " else: "") & line

proc unguardedProblems(job: Job): seq[string] =
  ## In a job that pushes, every step up to the push runs only if all steps
  ## before it passed, and the verifier is one of them. So none of them has
  ## a condition of its own, no step of the job may fail unnoticed, and what
  ## follows the push is clean-up.
  if "continue-on-error" in job.body:
    result.add job.name & ": a step may fail unnoticed"
  let steps = job.body.find("\nsteps:\n")
  let verify = job.body.find("JSON.stringify(verifyPublication(\n")
  let push = job.body.find("push origin")
  if steps < 0 or verify < steps or push < verify:
    result.add job.name & ": does not verify before it pushes"
    return
  if job.body.count("push origin") != 1:
    result.add job.name & ": pushes more than once"
  for line in job.body[steps ..< push].splitLines():
    if line.startsWith("if:") or line.startsWith("- if:"):
      result.add job.name & ": a step before the push has a condition: " & line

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
  if measuring.len != 1:
    return result & @["not exactly one job on the isolated runner"]
  for job in jobs.values:
    let wanted =
      if not job.publishes: measureWhen
      elif "push origin" in job.body: publishWhen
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
    if "needs: " & measuring[0] & "\n" notin job.body:
      result.add job.name & ": publishes without the isolated job"
    if job.body.count("uses: actions/download-artifact@") != 1 or
        job.body.count(measurement) != 1:
      result.add job.name & ": takes its numbers from elsewhere"
    let pushes = "push origin" in job.body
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
    ]:
      checkpoint original & " -> " & fault
      check original in workflow
      check publishProblems(parseJobs(workflow.replace(original, fault))).len > 0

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
      if "push origin" notin job.body: continue
      inc found
      check "gh-pages-branch: gh-pages" in job.body
      check "github.ref == 'refs/heads/dev' ||" in job.body
      check "benchmark-data-dir-path: perf/bench\n" in job.body
      check "benchmark-data-dir-path: perf/bench-bigger\n" in job.body
      check "push origin gh-pages:gh-pages" in job.body
    check found == 1
    # The action itself never pushes, for a PR comparison or a baseline.
    check "auto-push: true" notin workflow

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
