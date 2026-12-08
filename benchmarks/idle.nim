## benchmarks/idle.nim
##
## Idle CPU usage: the CPU time this process consumes (user + system,
## every thread) divided by the wall-clock length of a fixed window in
## which the standard app sits with no inputs. The compositor's "idle no
## writes" property (M8) means a healthy run stays well under 0.5%.
##
## CPU time comes from `processCpuNs` (CLOCK_PROCESS_CPUTIME_ID, ns), not
## from the utime+stime fields of /proc/self/stat. Those count clock
## ticks of 1/100 s, so over the 1 s window of a --quick run one tick
## charged to the process reads ~1.0% and none reads 0.0%: the metric
## could not express any value between 0% and 1%, and a single tick
## landing while the process ran briefly failed the 0.5% bound by chance.
## The nanosecond counter is the same quantity without that quantum.
##
## We fall back to 0% on non-Linux platforms — the spec calls for
## Linux benchmarks to live on the self-hosted runner; macOS just gets
## a placeholder entry.

import std/[monotimes, os, times]

import isonim_tui
import bench_common
import standard_app/app

proc main() =
  let opts = parseBenchOptions()
  let observeMs = if opts.quick: 1000 else: 5000

  let h = newTerminalTestHarness(StandardWidth, StandardHeight)
  discard buildStandardApp(h)

  # Force one paint so the buffer is settled before measurement.
  h.flush()

  # Sample the process CPU clock before / after a sleep window. The
  # compositor's "idle no writes" property (M8) means an undriven harness
  # consumes (almost) zero CPU — we sleep and confirm.
  let beforeNs = processCpuNs()
  let t0 = getMonoTime()
  sleep(observeMs)

  let dt = elapsedMs(t0)
  let afterNs = processCpuNs()
  let cpuNs = afterNs - beforeNs

  # cpu% = cpuSec / wallSec * 100
  let cpuSec = cpuNs.float / 1e9
  let wallSec = dt / 1000.0
  let cpuPct =
    if wallSec > 0.0: (cpuSec / wallSec) * 100.0
    else: 0.0

  stderr.writeLine "idle: ", $cpuPct, "% over ", $dt, " ms (",
                   cpuNs, " ns process CPU time)"

  writeBenchFragment(opts, [
    BenchEntry(name: "Idle CPU", unit: "%", value: cpuPct,
               extra: "observed over " & $observeMs & " ms")
  ])

  h.dispose()

main()
