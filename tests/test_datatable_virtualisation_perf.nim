## test_datatable_virtualisation_perf — M17 mandatory test.
##
## Renders a DataTable backed by 10k rows and confirms that it is
## virtualised: the work of the first paint follows the visible window,
## not the row count, and scrolling reuses what was already painted.
##
##   * Building the view of the 10k-row table and painting it for the
##     first time costs about as much as it does for a table that holds
##     only the viewport's rows. Both are timed in this process, on this
##     host, under the same load, and the test bounds their RATIO, not
##     either duration. A loaded or slow host stretches both alike, so the
##     ratio does not depend on host speed. A table that builds a node and
##     a strip for every row makes the large side roughly
##     `totalRows / viewportRows` times dearer, and the ratio grows with
##     the row count. Constructing the widget, which copies the row data
##     in any table, is not timed (see `mountTable`).
##   * The first paint of the 10k-row table builds strips for the visible
##     window only: `h.stripCacheStats` shows exactly the misses the
##     viewport-sized table produced, with no hits.
##   * Scrolling by one row past the viewport hits the strip cache for the
##     rows that stay visible (their row nodes keep stable ids), and
##     `h.dirtyRegions` lists a handful of rows, never the whole table.
##
## The test asserts no absolute wall-clock bound. The absolute initial
## paint target (< 50 ms at 100k rows) is the `DataTable initial paint`
## metric in `benchmarks/datatable_scroll.nim`, gated only on the
## CPU-isolated benchmark runner (`benchmarks/check_thresholds.nim`). A
## shared CI host runs other jobs beside this one, so a duration measured
## there says as much about its load as about this code.
##
## MOCK POLICY: no mocks. Real renderer, real compositor, real harness.

import std/[monotimes, times]
import unittest
import isonim_tui

const
  totalRows = 10_000
  viewportRows = 20
  ## Each table is mounted this many times and the fastest mount is kept.
  ## The minimum is the run least disturbed by the scheduler, the
  ## allocator or a cold cache, so it is the most repeatable figure.
  mountRepeats = 5
  ## Upper bound on `mount(10k rows) / mount(viewportRows rows)`, where a
  ## mount is the timed region of `mountTable`: `renderTree` and the
  ## first compositor paint, with the widget already constructed.
  ##
  ## History: the timed region used to include `newDataTable`, whose copy
  ## of the row data is O(rows) in any table. That copy was the whole
  ## difference between the two mounts. It put the virtualised ratio at
  ## about 1.4 to 4.7 in ordinary builds and up to 5.6 under asan, but at
  ## 6.7 to 7.2 under LeakSanitizer, whose allocator makes each copied
  ## row dearer, and CI lsan runs failed at 8.46 and 11.43 on virtualised
  ## code. The copy is now outside the timed region, so both sides do the
  ## same work and the virtualised ratio sits near 1.
  ##
  ## Measured on one Linux x86_64 host with the current timed region
  ## (isonim-tui 5b1cff3 plus this change, 2026-12-08):
  ## virtualised, 0.88 to 1.03 under lsan (five runs), and 0.92 to 1.10
  ## under orc release and debug, arc release, refc release, asan release
  ## and ubsan. With the body loop de-virtualised
  ## (`renderTree` emitting one node and one strip per row), the ratio was
  ## 314 under lsan, 380 under orc release and 40 under refc release.
  ## The refc side is again the closest: its mounts carry a large fixed
  ## cost that dilutes the ratio. 8 leaves a wide margin on both sides of
  ## every build measured, and the strip-cache checks below still catch a
  ## table that de-virtualised only part of the body.
  maxMountRatio = 8.0

let columns = @[
  ColumnDef(key: "id",    label: "ID",    width: 8),
  ColumnDef(key: "name",  label: "Name",  width: 16),
  ColumnDef(key: "role",  label: "Role",  width: 12),
  ColumnDef(key: "score", label: "Score", width: 6),
]

proc syntheticRows(count: int): seq[RowData] =
  ## A deterministic dataset: the absolute row index is stamped into each
  ## cell, so every row is distinct and no two runs differ.
  result = newSeqOfCap[RowData](count)
  for i in 0 ..< count:
    result.add RowData(cells: @[
      $i,
      "user_" & $i,
      (if i mod 3 == 0: "Engineer"
       elif i mod 3 == 1: "Designer"
       else: "Manager"),
      $((i * 17) mod 100)
    ])

type Mounted = object
  harness: TerminalTestHarness
  table: DataTableWidget
  ms: float

proc mountTable(rows: seq[RowData]): Mounted =
  ## Mounts a DataTable over `rows` in a fresh harness and times the work
  ## virtualisation bounds: the table building its view (`renderTree`)
  ## and the compositor's first paint of it.
  ##
  ## Constructing the widget is outside the timed region. `newDataTable`
  ## ingests the data: it copies `rows` into the widget and primes the
  ## row order, which is O(rows) in any table, virtualised or not. Under
  ## LeakSanitizer that copy dominates the large mount: in one measurement
  ## the O(rows) part of construction was about 3.5 ms (4.0 ms to
  ## construct over 10k rows, 0.5 ms over 20), while the view build and
  ## the paint together took about 0.6 ms at either size. It pushed the
  ## ratio to the bound on correct code. Building the dataset and the
  ## harness is untimed as well.
  ##
  ## The tree is built with the harness's renderer and handed over with
  ## `mountTree`, which is `mount` without the build closure: the harness
  ## constructor has already reset the node ids, so the nodes get the
  ## same ids `mount` would give them. `renderTree` runs once more inside
  ## the timed region. It rebuilds the table's children for the current
  ## scroll position, as it does on every scroll, so a table that emits a
  ## node per row pays for every row there, and the compositor paints
  ## every node it emitted. The compositor has painted nothing yet, so
  ## the first paint starts from an empty strip cache.
  result.harness = newTerminalTestHarness(80, viewportRows + 4)
  let r = result.harness.renderer
  let root = r.createElement("div")
  let table = newDataTable(r,
                           columns = columns,
                           rows = rows,
                           viewportHeight = viewportRows)
  r.appendChild(root, table.node)
  # Start the timed region from a collected heap, so a mount never pays
  # for collecting the garbage an earlier mount (or a disposed harness)
  # left behind.
  GC_fullCollect()
  let t0 = getMonoTime()
  table.renderTree()
  result.harness.mountTree(root)
  result.ms = float(inNanoseconds(getMonoTime() - t0)) / 1e6
  result.table = table

suite "M17: datatable virtualisation perf":
  test "test_datatable_virtualisation_perf":
    let largeRows = syntheticRows(totalRows)
    let viewRows = syntheticRows(viewportRows)

    # Interleave the two mounts so a burst of load on the host lands on
    # both series rather than on one of them.
    var largeMs = Inf
    var viewMs = Inf
    var viewStats: StripCacheStats
    # One untimed mount of each first: it pays the one-off costs (first
    # allocations, code and data caches) that no later mount repeats.
    mountTable(viewRows).harness.dispose()
    mountTable(largeRows).harness.dispose()
    for _ in 0 ..< mountRepeats:
      let v = mountTable(viewRows)
      viewMs = min(viewMs, v.ms)
      viewStats = v.harness.stripCacheStats()
      v.harness.dispose()
      let l = mountTable(largeRows)
      largeMs = min(largeMs, l.ms)
      l.harness.dispose()

    # The table under test for the cache and scroll checks: one more
    # fresh mount, so its counters start from zero.
    let m = mountTable(largeRows)
    let h = m.harness
    let table = m.table

    let ratio = largeMs / max(viewMs, 1e-3)
    let summary = "mount " & $totalRows & " rows: " & $largeMs & " ms; " &
                  $viewportRows & " rows: " & $viewMs & " ms; ratio " &
                  $ratio & " (bound " & $maxMountRatio & ")"
    # Printed on every run, not only on failure, so a CI log shows how
    # close each build comes to the bound.
    stderr.writeLine "[datatable-perf] " & summary
    checkpoint summary
    check ratio < maxMountRatio

    # Only the visible window + header generated cache entries. The
    # viewport-sized table paints the same window, so its first paint is
    # the exact reference; the absolute bound keeps the check meaningful
    # even if both tables regressed together.
    let initStats = h.stripCacheStats()
    checkpoint "first-paint misses: " & $initStats.misses &
               " (viewport-sized table: " & $viewStats.misses & ")"
    check initStats.misses == viewStats.misses
    check initStats.misses < 200      # well under totalRows
    check initStats.hits == 0

    # First selectedRow defaults to 0; scroll by one by pressing Down
    # several times so the topmost row falls out of the viewport.
    let p = newPilot(h)
    p.focus(table.node)
    let beforeStats = h.stripCacheStats()

    # Move cursor to last visible row, then one more — that triggers
    # `ensureScroll` to advance scrollY by one. The unchanged rows
    # should hit the cache.
    for _ in 0 ..< viewportRows + 1:
      p.press("down")

    let afterStats = h.stripCacheStats()
    let newHits = afterStats.hits - beforeStats.hits
    let newMisses = afterStats.misses - beforeStats.misses

    # We need cache hits — scrolling one row past the viewport should
    # let most surviving rows resolve from the cache. The selected
    # row's reverse-video styling means the new selection node is
    # always a miss, but the rest hit.
    check newHits > 0
    check newHits + newMisses > 0
    let hitRatio = newHits.float / float(newHits + newMisses)
    check hitRatio >= 0.20

    # `dirtyRegions` after the final scroll lists only a small set of
    # rows (the header may flip if the focus indicator changed; the
    # rows that shifted are dirty too). Critically, it is far less
    # than the total row count.
    let regions = h.dirtyRegions
    check regions.len < 200

    h.dispose()
