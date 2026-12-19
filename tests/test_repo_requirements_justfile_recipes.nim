## test_repo_requirements_justfile_recipes
##
## Verifies the `Justfile` defines every recipe the organisation's
## repository requirements ask of every repo:
##   build, test, lint, format (with `fmt` alias), bench, bench --quick.
## Plus the `t` short alias.
##
## We grep the Justfile directly rather than shelling out to `just
## --list`. The check is structural ("the recipe is declared") rather
## than behavioural ("the recipe runs successfully") — actual recipe
## execution is exercised by the `lint` and `test` jobs in CI.

import unittest
import std/[algorithm, os, strutils]

const repoRoot = currentSourcePath().parentDir().parentDir()

proc loadJustfile(): string =
  result = readFile(repoRoot / "Justfile")

proc hasRecipe(body, name: string): bool =
  ## Recipe declarations look like `name:` or `name PARAM:` at the
  ## start of a line (no leading whitespace). Just allows a colon, an
  ## optional parameter list, then either EOL or a comment.
  for line in body.splitLines:
    let trimmed = line.strip(leading = false, trailing = true)
    if trimmed.startsWith(name & ":") or
       trimmed.startsWith(name & " "):
      return true
  return false

proc hasAlias(body, alias, target: string): bool =
  ## `alias <name> := <target>` line.
  for line in body.splitLines:
    let s = line.strip()
    if s.startsWith("alias " & alias & " :=") and target in s:
      return true
  return false

proc justfileListedTests(body: string): seq[string] =
  ## Paths named by the ``tests := "..."`` list.
  for line in body.splitLines:
    if line.startsWith("tests := \""):
      for word in line["tests := \"".len .. ^2].splitWhitespace:
        result.add(word)
  doAssert result.len > 0, "the Justfile has no `tests := \"...\"` line"

proc excludedTestFiles(body: string): seq[string] =
  ## ``# tests-excluded: tests/test_foo.nim — why it stays out of `tests` ``.
  ## A path with no reason is not an exclusion: the comment is the record
  ## of why that file is absent from the gate.
  const marker = "# tests-excluded:"
  for line in body.splitLines:
    let trimmed = line.strip()
    if not trimmed.startsWith(marker):
      continue
    let rest = trimmed[marker.len .. ^1].strip()
    let parts = rest.splitWhitespace()
    doAssert parts.len >= 2,
      "an exclusion needs a path and a comment saying why: " & line
    let path = parts[0]
    doAssert path.startsWith("tests/test_") and path.endsWith(".nim"),
      "an exclusion must name a tests/test_*.nim file: " & line
    doAssert path notin result, "exclusion listed twice: " & path
    result.add(path)

proc runByARecipe(body, path: string): bool =
  ## Whether a non-comment line of the Justfile (a recipe body) names
  ## ``path``: an excluded suite still has to be run by some recipe.
  for line in body.splitLines:
    let trimmed = line.strip()
    if trimmed.len == 0 or trimmed.startsWith("#"):
      continue
    if trimmed.startsWith("tests := \""):
      continue
    for word in trimmed.splitWhitespace:
      if word == path:
        return true
  return false

proc testSuiteFiles(): seq[string] =
  ## Every ``tests/test_*.nim`` file, not suites nested in subdirectories.
  for kind, path in walkDir(repoRoot / "tests"):
    if kind != pcFile:
      continue
    let name = path.extractFilename
    if name.startsWith("test_") and name.endsWith(".nim"):
      result.add("tests/" & name)
  result.sort()

suite "repo requirements: Justfile recipes":
  let body = loadJustfile()

  test "test_recipe_build":
    check hasRecipe(body, "build")

  test "test_recipe_test":
    check hasRecipe(body, "test")

  test "test_recipe_lint":
    check hasRecipe(body, "lint")

  test "test_recipe_format":
    check hasRecipe(body, "format")

  test "test_alias_fmt":
    check hasAlias(body, "fmt", "format")

  test "test_recipe_bench":
    check hasRecipe(body, "bench")

  test "test_recipe_bench_quick":
    # `bench --quick` is exposed via a `bench-quick` recipe (Just doesn't
    # accept `--` flags directly in recipe names; the convention across
    # nim-pty/libvterm/termctl is `bench-quick`).
    check hasRecipe(body, "bench-quick") or hasRecipe(body, "bench")

  test "test_alias_t":
    check hasAlias(body, "t", "test")

  test "test_recipe_bump_version":
    # §6: single-source-of-truth version bump.
    check hasRecipe(body, "bump-version")

  test "test_every_suite_file_is_listed_or_excluded":
    # A tests/test_*.nim file in neither the Justfile `tests` list nor a
    # commented `# tests-excluded:` line is not run by `just test`.
    let listed = justfileListedTests(body)
    let excluded = excludedTestFiles(body)
    for path in listed:
      check fileExists(repoRoot / path)
    for path in excluded:
      check fileExists(repoRoot / path)
      check path notin listed
      # An excluded file is still run, by its own recipe: a recipe line
      # names it. Without one it would run nowhere.
      check runByARecipe(body, path)
    var stray = newSeq[string]()
    for path in testSuiteFiles():
      if path notin listed and path notin excluded:
        stray.add(path)
    check stray == newSeq[string]()
