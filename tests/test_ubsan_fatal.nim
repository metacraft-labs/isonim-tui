## test_ubsan_fatal
##
## `test-ubsan` compiles every suite with `-fsanitize=undefined`. Clang's
## default handler prints the report and returns, so the test binary exits
## 0 whatever UBSan reported and the CI sanitizers job stays green.
##
## This probe compiles a program whose undefined behavior is one signed
## integer overflow. `{.push overflowChecks: off.}` keeps Nim from
## rewriting the add as a checked helper, and the operands come from the
## command line so the optimiser cannot delete the operation. The compile
## uses the literal flags of the recipe's per-suite `nim c` (every
## `--passC` / `--passL` and the `--mm` / `-d` / `--threads` / `--cc`
## tokens on that command). The process must exit non-zero, and its
## output must name the overflow, so a flag set that recovers fails here
## and a probe that never overflowed cannot pass.

import std/[os, osproc, streams, strutils]
import unittest

const repoRoot = currentSourcePath().parentDir().parentDir()

const probeSource = """
import std/[os, strutils]

{.push overflowChecks: off.}
proc rawAdd(a, b: int): int =
  a + b
{.pop.}

let a = parseInt(paramStr(1))
let b = parseInt(paramStr(2))
let s = rawAdd(a, b)
if s == 0:
  echo "zero"
else:
  echo s
"""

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

proc shellWords(line: string): string =
  ## A recipe line with the Just quiet marker and the continuation
  ## backslash removed, so the flag scan sees the shell words.
  result = line.strip()
  if result.startsWith("@"):
    result = result[1 .. ^1].strip()
  while result.len > 0 and result[^1] == '\\':
    result.setLen(result.len - 1)
    result = result.strip()

proc suiteCommand(recipe: string): string =
  ## The `for t in ... done` loop, which is the command CI runs for
  ## every suite. Flags on the probe step above that loop are not it.
  var inLoop = false
  for line in recipe.splitLines:
    let words = shellWords(line)
    if not inLoop:
      if words.startsWith("for t in"):
        inLoop = true
        result.add(line)
        result.add('\n')
      continue
    result.add(line)
    result.add('\n')
    if words == "done":
      break

proc literalNimFlags(command: string): seq[string] =
  ## Flags written out on the suite `nim c` line, stopping at `-r`.
  ## Interpolations such as `{{nim-flags}}` and `{{src-paths}}` are not
  ## literals; the probe is a stdlib program and does not need the sibling
  ## search path. Tokens after `-r` belong to the shell pipeline (`tee -a`)
  ## and are not compiler flags.
  let flat = command.replace("\\\n", " ")
  var tokens: seq[string] = @[]
  for raw in flat.splitWhitespace:
    var tok = raw
    while tok.len > 0 and tok[^1] in {';', '\\'}:
      tok.setLen(tok.len - 1)
    if tok.len > 0:
      tokens.add(tok)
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

proc probeFailure(root: string): string =
  ## Empty when the recipe's flags abort the overflow probe. Otherwise
  ## a description of how the gate failed to prove itself.
  let recipe = recipeBody(readFile(root / "Justfile"), "test-ubsan")
  if recipe.len == 0:
    return "Justfile has no test-ubsan recipe"
  let command = suiteCommand(recipe)
  if command.len == 0:
    return "test-ubsan has no `for t in` suite loop"
  if "CC=clang" notin command or "CXX=clang++" notin command:
    return "test-ubsan suite loop does not export CC=clang CXX=clang++"
  let flags = literalNimFlags(command)
  var sawPassC = false
  var sawPassL = false
  for f in flags:
    if f.startsWith("--passC:"):
      sawPassC = true
    if f.startsWith("--passL:"):
      sawPassL = true
  if not sawPassC or not sawPassL:
    return "test-ubsan suite command has no --passC and --passL flags:\n" &
      command

  let dir = getTempDir() / ("isonim-tui-ubsan-" & $getCurrentProcessId())
  createDir(dir)
  defer: removeDir(dir)
  let src = dir / "overflow_probe.nim"
  let bin = dir / "overflow_probe"
  writeFile(src, probeSource)
  let nimExe = findExe("nim")
  if nimExe.len == 0:
    return "nim is not on PATH"
  # Same compiler the recipe exports. `--hints:off` and a private
  # nimcache keep this probe's log and objects out of the suite's.
  putEnv("CC", "clang")
  putEnv("CXX", "clang++")
  var args = @[
    "c", "--hints:off", "--nimcache:" & (dir / "nimcache"), "-o:" & bin]
  args.add(flags)
  args.add(src)
  let compiled = runCaptured(nimExe, args)
  if compiled.code != 0:
    return "overflow probe failed to compile (exit " & $compiled.code &
      ") with " & flags.join(" ") & ":\n" & compiled.output

  let ran = runCaptured(bin, @[$high(int), "1"])
  let report = "flags: " & flags.join(" ") & "\n" & ran.output
  if "signed integer overflow" notin ran.output:
    return "overflow probe exit " & $ran.code &
      " did not report signed integer overflow.\n" & report
  if ran.code == 0:
    return "UBSan reported signed integer overflow and the probe exited 0. " &
      "A fatal handler would have aborted it, and the sanitizers job would " &
      "have gone red.\n" & report
  return ""

suite "UBSan recipe aborts on undefined behavior":
  test "test_ubsan_fatal_signed_overflow":
    let reason = probeFailure(repoRoot)
    if reason.len > 0:
      checkpoint(reason)
      fail()
    check reason.len == 0
