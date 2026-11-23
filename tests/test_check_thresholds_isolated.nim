## test_check_thresholds_isolated — which benchmark thresholds may fail
## which job.
##
## `benchmarks/check_thresholds.nim` keeps two lists. `Thresholds` gate every
## run; `IsolatedThresholds` are wall-clock targets that gate only a run on
## the CPU-isolated benchmark runner (`--isolated`). On a shared runner they
## are recorded and reported but must not fail the gate, because a duration
## measured there includes the load of the host's other jobs. This test
## drives the gate's decision procedure directly with result tables, one
## metric over its bound at a time, and checks both modes.
##
## MOCK POLICY: no mocks. The metric tables are inputs to the real decision
## procedure the CLI runs; nothing is stubbed.

import std/[tables]
import unittest
import ../benchmarks/check_thresholds

proc passingValues(): Table[string, float] =
  ## A result set in which every threshold of both lists passes, with the
  ## value sitting exactly on its bound (bounds are inclusive).
  result = initTable[string, float]()
  for t in Thresholds: result[t.name] = t.bound
  for t in IsolatedThresholds: result[t.name] = t.bound

proc outside(t: Threshold): float =
  ## A value on the failing side of `t`'s bound.
  if t.smaller: t.bound * 2 + 1 else: t.bound / 2 - 1

proc verdictOf(results: seq[ThresholdResult]; name: string): Verdict =
  for r in results:
    if r.threshold.name == name: return r.verdict
  raise newException(KeyError, "no threshold named " & name)

suite "benchmark hard-threshold gate":
  test "DataTable initial paint is an isolated-only 50 ms threshold":
    var found = false
    for t in IsolatedThresholds:
      if t.name == "DataTable initial paint":
        found = true
        check t.smaller
        check t.bound == 50.0
        check t.unit == "ms"
    check found
    for t in Thresholds:
      check t.name != "DataTable initial paint"

  test "all thresholds at their bounds pass in both modes":
    for isolated in [false, true]:
      check failures(evaluateThresholds(passingValues(), isolated)) == 0

  test "an isolated-only threshold fails only with --isolated":
    check IsolatedThresholds.len > 0
    for t in IsolatedThresholds:
      checkpoint t.name
      var values = passingValues()
      values[t.name] = outside(t)
      let shared = evaluateThresholds(values, isolated = false)
      check failures(shared) == 0
      check verdictOf(shared, t.name) == vRecorded
      let iso = evaluateThresholds(values, isolated = true)
      check failures(iso) == 1
      check verdictOf(iso, t.name) == vFail

  test "a shared threshold fails in both modes":
    for t in Thresholds:
      checkpoint t.name
      var values = passingValues()
      values[t.name] = outside(t)
      for isolated in [false, true]:
        let results = evaluateThresholds(values, isolated)
        check failures(results) == 1
        check verdictOf(results, t.name) == vFail

  test "a missing metric is reported, not failed":
    var values = passingValues()
    values.del "DataTable initial paint"
    for isolated in [false, true]:
      let results = evaluateThresholds(values, isolated)
      check failures(results) == 0
      check verdictOf(results, "DataTable initial paint") == vMissing
