## test_ubsan_fatal
##
## `just test-ubsan` must fail when UndefinedBehaviorSanitizer reports.
## Clang's default handler prints the report and returns, so without
## `-fno-sanitize-recover` the test binary exits 0 whatever UBSan saw and
## the CI sanitizers job cannot go red.
##
## This suite reads the literal flags of the recipe's per-suite `nim c`
## from the `Justfile`, builds a small probe program with them, and checks
## what those flags do, not how they are spelled:
##
## - undefined behaviour in Nim code aborts the probe (an oversized shift;
##   the dev shell's clang wrapper passes `-fwrapv`, which removes the
##   signed-overflow check, so an overflow would prove nothing);
## - a call through a pointer of the wrong function type made in
##   hand-written C aborts it, so the `function` check is still on outside
##   Nim's output;
## - Nim's own mismatched calls (ORC tracing a cycle, a closure called with
##   a nil environment) run clean, so the ignorelist covers them;
## - built without the ignorelist, those two Nim patterns do report, so the
##   previous check is not vacuous.
##
## `test-ubsan` runs on Linux only (the CI sanitizers job), so the suite
## skips elsewhere.

import std/[os, osproc, streams, strutils]
import unittest

const repoRoot = currentSourcePath().parentDir().parentDir()

const probeNim = """
import std/[os, strutils]

{.compile: "ubsan_probe_c.c".}
proc mismatchedCall(v: cint): cint {.
  importc: "isonim_ubsan_probe_mismatched_call", cdecl.}

type Node = ref object
  next: Node
  payload: seq[int]

proc makeCycle(n: int) =
  let a = Node(payload: @[n])
  let b = Node(next: a, payload: @[n + 1])
  a.next = b

type Holder = ref object
  cb: proc (x: int) {.closure.}

var total = 0

# An explicit `{.closure.}` proc that touches only globals: it takes an
# environment parameter, and its environment is nil. The worker and
# animator suites hand their callbacks over the same way.
let addTo = proc (x: int) {.closure.} =
  total += x

proc hold(cb: proc (x: int) {.closure.}): Holder {.noinline.} =
  Holder(cb: cb)

proc closureCalls(h: Holder; n: int): int {.noinline.} =
  for i in 0 ..< n:
    h.cb(i)
  total

case paramStr(1)
of "shift":
  # Operands from the command line, so the optimiser cannot fold the shift.
  echo parseInt(paramStr(2)) shl parseInt(paramStr(3))
of "cfunc":
  echo mismatchedCall(cint(parseInt(paramStr(2))))
of "closure":
  echo closureCalls(hold(addTo), parseInt(paramStr(2)))
of "cycle":
  for i in 0 ..< parseInt(paramStr(2)):
    makeCycle(i)
  GC_fullCollect()
  echo "collected"
else:
  quit "unknown probe " & paramStr(1), 2
"""

const probeC = """
/* A call through a pointer of the wrong function type, in hand-written C. */
static long isonim_ubsan_probe_takes_long(long x) { return x + 1; }

int isonim_ubsan_probe_mismatched_call(int v) {
  int (*volatile fp)(int) =
      (int (*)(int))(void (*)(void))isonim_ubsan_probe_takes_long;
  return fp(v);
}
"""

const functionReport = "through pointer to incorrect function type"

proc recipeBody(justfile, name: string): string =
  ## Indented body of the Just recipe `name`, without the header line.
  var inRecipe = false
  for line in justfile.splitLines:
    if not inRecipe:
      if line.startsWith(name & ":") or line.startsWith(name & " "):
        inRecipe = true
      continue
    if line.len == 0 or line[0] notin {' ', '\t'}:
      break
    result.add(line)
    result.add('\n')

proc suiteCommand(recipe: string): string =
  ## The `for t in ... done` loop: the command CI runs for every suite.
  var inLoop = false
  for line in recipe.splitLines:
    var words = line.strip()
    if words.startsWith("@"):
      words = words[1 .. ^1].strip()
    if not inLoop:
      if not words.startsWith("for t in"):
        continue
      inLoop = true
    result.add(line)
    result.add('\n')
    if words == "done":
      break

proc literalNimFlags(command, root: string): seq[string] =
  ## Flags written out on the suite's `nim c`, up to `-r`. `{{nim-flags}}`
  ## and `{{src-paths}}` are not literals and the probe needs neither;
  ## `{{justfile_directory()}}` is resolved to the checkout.
  var tokens: seq[string] = @[]
  for raw in command.replace("\\\n", " ").splitWhitespace:
    var tok = raw
    while tok.len > 0 and tok[^1] in {';', '\\'}:
      tok.setLen(tok.len - 1)
    if tok.len > 0:
      tokens.add(tok.replace("{{justfile_directory()}}", root))
  var i = 0
  while i + 1 < tokens.len:
    if tokens[i] == "nim" and tokens[i + 1] == "c":
      i += 2
      while i < tokens.len and tokens[i] != "-r":
        if tokens[i][0] == '-':
          result.add(tokens[i])
        inc i
      break
    inc i

proc runCaptured(bin: string; args: seq[string]): tuple[code: int;
    output: string] =
  let p = startProcess(bin, args = args, options = {poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()

type Probe = object
  error: string      ## why the probes could not be built; empty when built
  flags: seq[string] ## the recipe's literal flags
  recipeBin: string  ## built with exactly those flags
  noIgnoreBin: string ## the same, minus `-fsanitize-ignorelist=`

proc buildProbe(dir, name: string; flags: seq[string]): tuple[bin,
    error: string] =
  let bin = dir / name
  var args = @["c", "--hints:off", "--nimcache:" & (dir / ("nimcache_" &
      name)), "-o:" & bin]
  args.add(flags)
  args.add(dir / "ubsan_probe.nim")
  let compiled = runCaptured(findExe("nim"), args)
  if compiled.code != 0:
    return ("", "probe " & name & " failed to compile (exit " &
      $compiled.code & ") with " & flags.join(" ") & ":\n" & compiled.output)
  (bin, "")

proc setUpProbe(root, dir: string): Probe =
  let recipe = recipeBody(readFile(root / "Justfile"), "test-ubsan")
  if recipe.len == 0:
    return Probe(error: "Justfile has no test-ubsan recipe")
  let command = suiteCommand(recipe)
  if command.len == 0:
    return Probe(error: "test-ubsan has no `for t in` suite loop")
  if "CC=clang" notin command or "CXX=clang++" notin command:
    return Probe(error: "test-ubsan's loop does not set CC=clang CXX=clang++")
  result.flags = literalNimFlags(command, root)
  for f in result.flags:
    if "{{" in f:
      return Probe(error: "unresolved interpolation in test-ubsan flag " & f)
  if findExe("nim").len == 0:
    return Probe(error: "nim is not on PATH")
  createDir(dir)
  writeFile(dir / "ubsan_probe.nim", probeNim)
  writeFile(dir / "ubsan_probe_c.c", probeC)
  # The compiler the recipe exports: the dev shell's `nim` takes the C
  # compiler from `CC`/`CXX`, whatever `--cc` says.
  putEnv("CC", "clang")
  putEnv("CXX", "clang++")
  # The behaviour under test is the flags', not the caller's environment's.
  delEnv("UBSAN_OPTIONS")
  let built = buildProbe(dir, "recipe", result.flags)
  if built.error.len > 0:
    return Probe(error: built.error)
  result.recipeBin = built.bin
  var noIgnore: seq[string] = @[]
  for f in result.flags:
    if "-fsanitize-ignorelist=" notin f:
      noIgnore.add(f)
  let control = buildProbe(dir, "no_ignorelist", noIgnore)
  if control.error.len > 0:
    return Probe(error: control.error)
  result.noIgnoreBin = control.bin

proc describe(p: Probe; args: seq[string];
    r: tuple[code: int; output: string]): string =
  "flags: " & p.flags.join(" ") & "\nprobe " & args.join(" ") & " exit " &
    $r.code & ":\n" & r.output

when not defined(linux):
  suite "UBSan recipe aborts on undefined behavior":
    test "test_ubsan_fatal_linux_only":
      skip()
else:
  let probeDir = getTempDir() / ("isonim-tui-ubsan-" & $getCurrentProcessId())
  let probe = setUpProbe(repoRoot, probeDir)

  suite "UBSan recipe aborts on undefined behavior":
    setup:
      if probe.error.len > 0:
        checkpoint(probe.error)
        fail()

    test "test_ubsan_fatal_nim_undefined_behavior_aborts":
      if probe.error.len == 0:
        let args = @["shift", "1", "64"]
        let r = runCaptured(probe.recipeBin, args)
        checkpoint(describe(probe, args, r))
        check "shift exponent" in r.output
        check r.code != 0

    test "test_ubsan_fatal_function_check_on_for_handwritten_c":
      if probe.error.len == 0:
        let args = @["cfunc", "41"]
        let r = runCaptured(probe.recipeBin, args)
        checkpoint(describe(probe, args, r))
        check functionReport in r.output
        check r.code != 0

    test "test_ubsan_fatal_nim_codegen_calls_run_clean":
      if probe.error.len == 0:
        for args in [@["closure", "3"], @["cycle", "50"]]:
          let r = runCaptured(probe.recipeBin, args)
          checkpoint(describe(probe, args, r))
          check "runtime error" notin r.output
          check r.code == 0

    test "test_ubsan_fatal_nim_codegen_calls_report_without_ignorelist":
      if probe.error.len == 0:
        for args in [@["closure", "3"], @["cycle", "50"]]:
          let r = runCaptured(probe.noIgnoreBin, args)
          checkpoint(describe(probe, args, r))
          check functionReport in r.output

  removeDir(probeDir)
