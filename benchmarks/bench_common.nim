## benchmarks/bench_common.nim — shared utilities for M24 benchmarks.
##
## Each benchmark writes one or more JSON entries to
## `bench-results/<name>.json` in a tiny array fragment. The aggregator
## (`scripts/collect-benchmark-metrics.sh`) reads every fragment and
## merges them into the single `bench-results/benchmark_results.json`.
##
## Format per github-action-benchmark v1:
##
##   {"name": "...", "unit": "ms", "value": 12.3, "extra": "..."}
##
## A `BenchEntry` value object captures one metric. `writeBenchFragment`
## serialises a seq into a JSON array file.

import std/[algorithm, json, os, strutils, monotimes, times]
when defined(linux):
  # Only these names: std/posix also exports a `sleep(cint)` and a `Time`
  # that would clash with std/os and std/times.
  from std/posix import Timespec, clock_gettime, CLOCK_PROCESS_CPUTIME_ID

type
  BenchEntry* = object
    name*: string
    unit*: string
    value*: float
    extra*: string

  BenchOptions* = object
    quick*: bool
    outputDir*: string
    fragmentName*: string

proc parseBenchOptions*(): BenchOptions =
  ## Parse `--quick` and `--output-dir=<path>` from `paramStr/Count`.
  ## A benchmark binary calls this at startup; defaults match the
  ## standard layout.
  result = BenchOptions(quick: false,
                        outputDir: "bench-results",
                        fragmentName: "")
  for i in 1 .. paramCount():
    let arg = paramStr(i)
    if arg == "--quick":
      result.quick = true
    elif arg.startsWith("--output-dir="):
      result.outputDir = arg["--output-dir=".len .. ^1]
    elif arg.startsWith("--fragment="):
      result.fragmentName = arg["--fragment=".len .. ^1]

const metricDirectionsSource = staticRead(currentSourcePath().parentDir / "metric-directions.json")
let metricDirections = parseJson(metricDirectionsSource)

proc directionToken(e: BenchEntry): string =
  ## The complete M24 producer descriptor corpus owns the direction. Unknown
  ## names/units fail instead of silently acquiring a comparison direction.
  var matches = 0
  for descriptor in metricDirections:
    if descriptor["name"].getStr == e.name:
      inc matches
      if descriptor["unit"].getStr != e.unit:
        raise newException(ValueError, "benchmark unit disagrees with descriptor: " & e.name)
      case descriptor["direction"].getStr
      of "smaller": result = "target<="
      of "bigger": result = "target>="
      else: raise newException(ValueError, "unknown benchmark comparison direction")
  if matches != 1:
    raise newException(ValueError, "benchmark must have exactly one descriptor: " & e.name)
  if "target<=" in e.extra or "target>=" in e.extra:
    raise newException(ValueError, "benchmark extra already contains comparison metadata")

proc toJsonNode*(e: BenchEntry): JsonNode =
  result = %*{
    "name": e.name,
    "unit": e.unit,
    "value": e.value
  }
  let token = directionToken(e)
  result["extra"] = %(if e.extra.len > 0: e.extra & "; " & token else: token)

proc writeBenchFragment*(opts: BenchOptions; entries: openArray[BenchEntry]) =
  ## Serialise `entries` as a JSON array under
  ## `<outputDir>/<fragmentName>.json`. Creates the directory if needed.
  if not dirExists(opts.outputDir):
    createDir(opts.outputDir)
  let fragName =
    if opts.fragmentName.len > 0: opts.fragmentName
    else: extractFilename(getAppFilename())
  let fragPath = opts.outputDir / (fragName & ".json")
  var arr = newJArray()
  for e in entries:
    arr.add toJsonNode(e)
  writeFile(fragPath, $arr & "\n")
  stderr.writeLine "[bench:" & fragName & "] wrote " & $entries.len &
                   " entries to " & fragPath

proc nowMs*(): float =
  ## Current monotonic time in milliseconds (float, sub-millisecond
  ## precision). Used for cheap inline timings inside a benchmark.
  let t = getMonoTime()
  inMicroseconds(t - MonoTime()).float / 1000.0

proc elapsedMs*(start: MonoTime): float =
  let now = getMonoTime()
  inMicroseconds(now - start).float / 1000.0

proc nowMonoMs*(): MonoTime {.inline.} = getMonoTime()

proc percentile*(samples: openArray[float]; p: float): float =
  ## p in [0, 1]. Returns the linear-interpolated percentile of
  ## `samples` (which is sorted in-place via a copy).
  if samples.len == 0: return 0.0
  var s = newSeq[float](samples.len)
  for i, v in samples: s[i] = v
  s.sort()
  let idx = (p * float(s.len - 1))
  let lo = int(idx)
  let hi = min(lo + 1, s.len - 1)
  let frac = idx - float(lo)
  s[lo] * (1.0 - frac) + s[hi] * frac

proc median*(samples: openArray[float]): float =
  percentile(samples, 0.5)

proc mean*(samples: openArray[float]): float =
  if samples.len == 0: return 0.0
  var s = 0.0
  for v in samples: s += v
  s / float(samples.len)

proc processCpuNs*(): int64 =
  ## CPU time consumed so far by this process — every thread, user plus
  ## system — in nanoseconds, from `clock_gettime(CLOCK_PROCESS_CPUTIME_ID)`
  ## (Linux). Returns 0 on other platforms.
  ##
  ## This is the quantity /proc/self/stat reports as utime+stime, read
  ## from the scheduler's nanosecond runtime counter instead of the
  ## tick-sampled field: /proc/self/stat counts in clock ticks (1/100 s),
  ## so over a 1 s window it can only say 0 % or ~1 %, which is coarser
  ## than the 0.5 % idle-CPU bound it is checked against.
  ## https://man7.org/linux/man-pages/man2/clock_gettime.2.html
  ## https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html (fields 14-15)
  when defined(linux):
    var ts: Timespec
    if clock_gettime(CLOCK_PROCESS_CPUTIME_ID, ts) != 0:
      return 0'i64
    return ts.tv_sec.int64 * 1_000_000_000'i64 + ts.tv_nsec.int64
  else:
    return 0'i64

proc rssKb*(): int64 =
  ## Read /proc/self/statm (Linux) and return resident-set size in KB.
  ## Returns 0 on non-Linux platforms.
  when defined(linux):
    if not fileExists("/proc/self/statm"): return 0
    let raw = readFile("/proc/self/statm")
    let parts = raw.splitWhitespace()
    if parts.len < 2: return 0
    try:
      # statm fields are in pages. Page size is typically 4096.
      let resPages = parseBiggestInt(parts[1]).int64
      let pageKb = 4'i64
      return resPages * pageKb
    except ValueError:
      return 0
  else:
    return 0
