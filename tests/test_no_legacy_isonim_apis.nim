## isonim-tui's code uses no retired reactive API, and keeps no hand-written
## async state that the framework's async primitive replaces.
##
## WHAT IS RETIRED. IsoNim retires its resource, suspense and transition
## APIs (`createResource`, `createDeferredResource`, `createServerResource`,
## `SuspenseContext`, `useTransition`, `startTransition`, the other names in
## `RetiredIdents`, and the modules `isonim/core/{resource,suspense,transition}`
## and `isonim/server/data_loading` that define them) in favour of
## `createAsync` / `createAsyncStream` and the `AsyncValue` they return, and
## of the loading boundary (`isonim_tui/loading`): an async value's
## `loading`, `pending`, `inFlight` and `done` say what a hand-written phase
## enum or pending flag said, and a superseded answer is dropped by the
## primitive, so no caller counts generations to recognise a stale one. A
## worker's result reaches a ViewModel through
## `isonim_tui/worker/worker_stream`.
##
## WHAT THIS CHECKS, over the checkout's own sources (`*.nim`, `*.nims`,
## `*.nimble` and the Markdown documentation), tests and examples included:
##   1. no file names a retired identifier or imports a retired module;
##   2. no Nim file that imports IsoNim (`isonim` or `isonim/...`) increments
##      a generation counter (an identifier `generation`, `gen`, `epoch`, or
##      ending in `Generation`, `Gen` or `Epoch`, held directly or in a
##      signal), creates a loading, pending, busy, fetching, waiting or
##      in-flight signal or an `AsyncState` signal, or declares a phase enum
##      (named `*Phase`, `*State`, `*Status` or `*Stage`) with a loading,
##      pending, busy, fetching, in-flight, waiting or refreshing member.
##
## ONE NAMED EXCEPTION to rule 2, in `AllowedPhaseEnums`: the worker's own
## lifecycle, `WorkerState` (`wsPending`, `wsRunning`, ...), a port of
## Textual's worker states. It is the state of the producer, not async state
## a ViewModel keeps about an answer: `worker_stream` turns it into the async
## value a ViewModel reads. The exception names the file and the type, and
## the gate fails if the exception no longer matches anything, so it cannot
## silently cover a new enum.
##
## WHY THE GATE CANNOT PASS VACUOUSLY. It asserts the scope it read (enough
## files, IsoNim code among them, the example ViewModels) and runs every
## detector against a planted line that must be caught before trusting a
## clean tree.
##
## NO MOCKS: the real files of this checkout, read from the filesystem. It
## does not shell out to git, so it runs in any tree that holds the sources.

import std/[os, strutils, unittest]

const RepoRoot = currentSourcePath().parentDir.parentDir
  ## `tests/<this file>` -> the checkout root.

const ThisFile = "tests/test_no_legacy_isonim_apis.nim"
  ## Names every pattern it looks for, so it is the one file not scanned.

const
  RetiredIdents = ["createResource", "createDeferredResource",
                   "createServerResource", "Resource", "DeferredResource",
                   "ResourceState", "ResourceFetcherInfo",
                   "ownedResourceStates", "SuspenseContext",
                   "newSuspenseContext", "inSuspense", "registerPending",
                   "resolvePending", "useTransition", "startTransition",
                   "TransitionState"]
    ## Every exported name of the retired modules that is specific to them
    ## (their generic `loading`, `refresh` and `val` are left out: the
    ## current primitive and plain signals use the same words).
  RetiredModules = ["isonim/core/resource", "isonim/core/suspense",
                    "isonim/core/transition", "isonim/server/data_loading"]
  SkippedDirs = ["build", "nimcache", "node_modules", "result", "test-logs",
                 "bench-results"]
    ## Build and test outputs (hidden directories such as `.nimcache` are
    ## skipped too).
  AllowedPhaseEnums = [("src/isonim_tui/worker/worker.nim", "WorkerState")]
    ## (file, enum) pairs exempt from the phase-enum rule; see the header.

proc isWordChar(c: char): bool = c.isAlphaNumeric or c == '_'

proc identifiers(line: string): seq[string] =
  ## The identifier tokens of a line, in order, with `#` comments dropped
  ## (a `#` inside a string literal is kept: the quote state is tracked).
  var inStr = false
  var i = 0
  var cur = ""
  while i < line.len:
    let c = line[i]
    if inStr:
      if c == '\\': i += 1
      elif c == '"': inStr = false
    elif c == '"': inStr = true
    elif c == '#': break
    if not inStr and c.isWordChar:
      cur.add c
    elif cur.len > 0:
      result.add cur
      cur = ""
    i += 1
  if cur.len > 0: result.add cur

proc codeOf(line: string): string =
  ## The line without its `#` comment, for the operator checks below.
  var inStr = false
  for i, c in line:
    if c == '"' and (i == 0 or line[i - 1] != '\\'): inStr = not inStr
    elif c == '#' and not inStr: return line[0 ..< i]
  line

proc findWord(hay, needle: string; start = 0): int =
  ## The index of the first word-anchored occurrence of `needle` at or after
  ## `start`, or -1.
  var start = start
  while true:
    let at = hay.find(needle, start)
    if at < 0: return -1
    let before = if at == 0: ' ' else: hay[at - 1]
    let after = if at + needle.len >= hay.len: ' ' else: hay[at + needle.len]
    if not before.isWordChar and not after.isWordChar: return at
    start = at + needle.len

proc hasWord(hay, needle: string): bool = hay.findWord(needle) >= 0

proc isGenName(id: string): bool =
  id in ["generation", "gen", "epoch"] or
    id.endsWith("Generation") or id.endsWith("Gen") or id.endsWith("Epoch")

proc saysPending(id: string): bool =
  let l = id.toLowerAscii
  for w in ["loading", "pending", "busy", "fetching", "inflight", "in_flight",
            "waiting", "refreshing"]:
    # `waiting` also covers `awaiting`.
    if w in l: return true

proc retiredUse(line: string): string =
  ## The retired identifier or module the line names (comments included:
  ## a mention is a mention), or "".
  for id in RetiredIdents:
    if line.hasWord(id): return id
  for m in RetiredModules:
    if m in line: return m

proc counterIncrement(line: string): bool =
  ## `inc gen`, `inc(self.loadGeneration)`, `vm.loadGeneration.inc()`,
  ## `epoch += 1`, `vm.gen.val += 1`, `gen = gen + 1`,
  ## `self.gen.val = self.gen.val + 1`.
  let ids = line.identifiers
  let code = line.codeOf
  for i, id in ids:
    if id == "inc":
      # The operand is the last identifier of the dotted path that follows.
      var j = i + 1
      while j + 1 < ids.len and code.contains(ids[j] & "." & ids[j + 1]):
        j += 1
      if j < ids.len and ids[j].isGenName: return true
    elif id.isGenName:
      # Every word-anchored occurrence: the counter may be read on the left
      # of the line and written further right.
      var at = code.findWord(id)
      while at >= 0:
        var rest = code[at + id.len .. ^1]
        # A counter held in a signal is written through `.val`.
        if rest.startsWith(".val") and (rest.len == 4 or not rest[4].isWordChar):
          rest = rest[4 .. ^1]
        if rest.startsWith(".inc") and (rest.len == 4 or not rest[4].isWordChar):
          return true
        rest = rest.strip
        if rest.startsWith("+="): return true
        if rest.startsWith("=") and not rest.startsWith("=="):
          let rhs = rest[1 .. ^1]
          if rhs.hasWord(id) and "+" in rhs: return true
        at = code.findWord(id, at + id.len)

proc pendingSignal(line: string): bool =
  ## `let loading = createSignal(false)`, `createSignal[AsyncState](...)`.
  let ids = line.identifiers
  let at = ids.find("createSignal")
  if at < 0: return false
  for k in 0 ..< ids.len:
    if (k < at and ids[k].saysPending) or ids[k] == "AsyncState": return true

proc phaseEnums(lines: seq[string]): seq[int] =
  ## 1-based lines declaring `<Name>Phase|State|Status|Stage = enum` with a
  ## member that says loading/pending/...; members follow on the same line or
  ## on the more indented lines below.
  for i, raw in lines:
    let code = raw.codeOf
    let eq = code.find("= enum")
    if eq < 0: continue
    # The type's name: the first identifier left of `=` that is not the
    # `type` keyword (an export marker or a pragma may follow it).
    var name = ""
    for id in code[0 ..< eq].identifiers:
      if id != "type":
        name = id
        break
    if not (name.endsWith("Phase") or name.endsWith("State") or
            name.endsWith("Status") or name.endsWith("Stage")): continue
    var members = code[eq + 6 .. ^1].identifiers
    let indent = raw.len - raw.strip(trailing = false).len
    var j = i + 1
    while j < lines.len:
      let s = lines[j]
      if s.strip.len > 0 and s.len - s.strip(trailing = false).len <= indent:
        break
      members.add s.identifiers
      j += 1
    for m in members:
      if m.saysPending:
        result.add i + 1
        break

proc enumNameAt(line: string): string =
  ## The type name a `... = enum` line declares.
  let code = line.codeOf
  let eq = code.find("= enum")
  if eq < 0: return ""
  for id in code[0 ..< eq].identifiers:
    if id != "type": return id

proc allowedPhaseEnum(file, name: string): bool =
  for (f, n) in AllowedPhaseEnums:
    if f == file and n == name: return true

proc importsIsoNim(lines: seq[string]): bool =
  for raw in lines:
    let t = raw.codeOf.strip
    for kw in ["import ", "from ", "include ", "export "]:
      if t.startsWith(kw) and "isonim/" in t: return true
      # The umbrella module: `import isonim`, `import std/os, isonim`,
      # `from isonim import createSignal`.
      if t.startsWith(kw) and "isonim" in t.identifiers: return true
    # A multi-line import's item.
    if t.startsWith("isonim/") or t == "isonim" or t == "isonim,": return true

proc collectSources(dir, rel: string; acc: var seq[string]) =
  ## Walks `dir` (the checkout path `rel`), pruning hidden and build
  ## directories before descending, so the mutant cache under `build/` is
  ## never read. Symbolic links are not followed (a Nix `result` link points
  ## outside the checkout).
  for kind, name in walkDir(dir, relative = true, skipSpecial = true):
    let r = if rel.len == 0: name else: rel & "/" & name
    case kind
    of pcDir:
      if not (name.startsWith(".") or name in SkippedDirs):
        collectSources(dir / name, r, acc)
    of pcFile:
      if r != ThisFile and (r.endsWith(".nim") or r.endsWith(".nims") or
          r.endsWith(".nimble") or r.endsWith(".md")):
        acc.add r
    else: discard

proc sources(): seq[string] =
  collectSources(RepoRoot, "", result)

suite "the detectors catch a planted use":
  # The positive controls: a detector that cannot see these lines would
  # report every tree clean.
  test "retired identifiers and modules":
    check retiredUse("  let r = createResource(fetchUser)") == "createResource"
    check retiredUse("import isonim/core/suspense") == "isonim/core/suspense"
    check retiredUse("startTransition(proc() = discard)") == "startTransition"
    check retiredUse("  if r.state == ResourceState.Ready:") == "ResourceState"
    check retiredUse("  var r: Resource[int]") == "Resource"
    check retiredUse("  # a mention in a comment: SuspenseContext") == "SuspenseContext"
    check retiredUse("let r = createAsync(fetchUser)") == ""
    check retiredUse("let fd = createAsyncNativeSocket(d)") == ""
  test "generation counters":
    check counterIncrement("    inc vm.loadGeneration")
    check counterIncrement("  inc(self.gen)")
    check counterIncrement("  epoch += 1")
    check counterIncrement("  gen = gen + 1")
    check counterIncrement("  vm.loadGeneration.inc()")
    check counterIncrement("  vm.epoch.val += 1")
    check counterIncrement("  self.gen = self.gen + 1")
    check counterIncrement("  vm.gen.val = vm.gen.val + 1")
    check counterIncrement("  let current = gen; gen += 1")
    check not counterIncrement("  inc count")
    check not counterIncrement("  let n = vm.loadGeneration")
    check not counterIncrement("  echo \"gen += 1\"")
    check not counterIncrement("  if gen == current: return")
  test "pending signals":
    check pendingSignal("  let loading = createSignal(false)")
    check pendingSignal("  isPending*: Signal[bool] = createSignal(false)")
    check pendingSignal("  st = createSignal[AsyncState](asIdle)")
    check pendingSignal("  let waitingForReply = createSignal(false)")
    check not pendingSignal("  let count = createSignal(0)")
  test "IsoNim imports":
    check importsIsoNim(@["import isonim/core/signals"])
    check importsIsoNim(@["import isonim"])
    check importsIsoNim(@["import std/[os, strutils], isonim"])
    check importsIsoNim(@["from isonim import createSignal"])
    check importsIsoNim(@["import std/os,", "  isonim/dsl/ui"])
    check not importsIsoNim(@["import isonim_tui/app"])
    check not importsIsoNim(@["# import isonim"])
    check not importsIsoNim(@["import std/os"])
  test "the exception covers only the worker's lifecycle enum":
    check allowedPhaseEnum("src/isonim_tui/worker/worker.nim", "WorkerState")
    check not allowedPhaseEnum("src/isonim_tui/worker/worker.nim", "LoadPhase")
    check not allowedPhaseEnum("examples/code_browser/code_browser.nim",
                               "WorkerState")
    check enumNameAt("  WorkerState* = enum") == "WorkerState"
    check enumNameAt("type FetchStatus* {.pure.} = enum") == "FetchStatus"
  test "phase enums":
    check phaseEnums(@["type", "  LoadPhase = enum", "    lpIdle", "    lpLoading",
                       "  Other = object"]) == @[2]
    check phaseEnums(@["  ReplyState* = enum rsIdle, rsPending, rsDone"]) == @[1]
    check phaseEnums(@["type FetchStatus* {.pure.} = enum", "  idle, fetching"]) == @[1]
    check phaseEnums(@["  Color = enum red, loadingRed"]).len == 0
    check phaseEnums(@["  ToolState = enum tsOn, tsOff"]).len == 0

suite "the checkout's sources":
  let files = sources()
  var nimFiles, isonimFiles: seq[string]
  for f in files:
    if f.endsWith(".md"): continue
    nimFiles.add f
    if readFile(RepoRoot / f).splitLines.importsIsoNim: isonimFiles.add f
  echo "  scanned ", files.len, " files, ", nimFiles.len, " of them Nim, ",
    isonimFiles.len, " of them IsoNim code"

  test "the gate read the right tree":
    check nimFiles.len >= 300
    check isonimFiles.len >= 50
    for f in ["src/isonim_tui/worker/worker.nim",
              "src/isonim_tui/loading.nim",
              "examples/code_browser/code_browser.nim",
              "examples/log_viewer/log_viewer.nim",
              "tests/test_worker_stream.nim"]:
      check f in isonimFiles
    check "docs/workers.md" in files

  test "no file names a retired resource, suspense or transition API":
    for f in files:
      let lines = readFile(RepoRoot / f).splitLines
      for n, line in lines:
        let use = retiredUse(line)
        if use.len > 0:
          checkpoint f & ":" & $(n + 1) & ": " & use
          fail()

  test "no IsoNim file keeps hand-written async state":
    var exemptionsUsed = 0
    for f in isonimFiles:
      let lines = readFile(RepoRoot / f).splitLines
      for n, line in lines:
        if counterIncrement(line):
          checkpoint f & ":" & $(n + 1) & ": generation counter: " & line.strip
          fail()
        if pendingSignal(line):
          checkpoint f & ":" & $(n + 1) & ": pending signal: " & line.strip
          fail()
      for n in phaseEnums(lines):
        if allowedPhaseEnum(f, enumNameAt(lines[n - 1])):
          inc exemptionsUsed
          continue
        checkpoint f & ":" & $n & ": phase enum: " & lines[n - 1].strip
        fail()
    # A stale exception (the enum renamed, moved or gone) fails, so it
    # cannot later cover something else.
    check exemptionsUsed == AllowedPhaseEnums.len
