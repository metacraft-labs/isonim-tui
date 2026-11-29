## The umbrella module `isonim_tui` compiles without thread support.
##
## WHY. The POSIX driver and the packet (web) driver read input on a thread
## of their own and hand events over through a `Channel`, which exist only
## with `--threads:on`. The umbrella imported them on every non-Windows
## build, so any program that imports `isonim_tui` (a renderer's user, the
## test harness's user) failed to compile with `--threads:off`, with
## "undeclared identifier: 'Channel'" deep inside the driver. The umbrella
## now leaves the two drivers out of a `--threads:off` build, and each
## driver, imported directly without threads, stops with a message that
## says what it needs.
##
## WHAT THIS CHECKS, whatever `--threads` this test itself is built with:
##   1. a program that uses the umbrella and no driver passes `nim check`
##      with `--threads:off`, and with `--threads:on`;
##   2. with `--threads:on` the umbrella still exports both drivers;
##   3. importing either driver directly with `--threads:off` fails, and the
##      compiler's first error names the driver and `--threads:on`.
## Case 3 is also the control: it shows the probes really compile with
## `--threads:off` (were the option dropped, the direct imports would
## compile and case 3 would fail).
##
## Cost: four `nim check` runs over the umbrella (no C compile).
##
## NO MOCKS: the real compiler, the repo-root `config.nims` (the sibling
## paths), and the fixtures in `tests/fixtures/threads_off/`.

import std/[os, osproc, streams, strutils, unittest]

const
  Root = currentSourcePath().parentDir.parentDir
    ## `tests/<this file>` -> the checkout root.
  Fixtures = Root / "tests" / "fixtures" / "threads_off"
  CompilerAtBuild = getCurrentCompilerExe()

let nimExe =
  if fileExists(CompilerAtBuild): CompilerAtBuild
  else: findExe("nim")

proc nimCheck(fixture, threads: string): tuple[output: string; code: int] =
  ## `nim check --threads:<threads>` of `fixture`, run from the checkout
  ## root so the repo-root `config.nims` supplies the sibling paths.
  let args = @["check", "--hints:off", "--threads:" & threads,
               Fixtures / fixture]
  let p = startProcess(nimExe, workingDir = Root, args = args,
                       options = {poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

suite "the umbrella module without thread support":
  setup:
    require nimExe.len > 0

  test "a program that uses no driver compiles with --threads:off":
    let (output, code) = nimCheck("umbrella_user.nim", "off")
    checkpoint output
    check code == 0

  test "the same program compiles with --threads:on":
    let (output, code) = nimCheck("umbrella_user.nim", "on")
    checkpoint output
    check code == 0

  test "with --threads:on the umbrella exports both drivers":
    let (output, code) = nimCheck("threaded_driver_user.nim", "on")
    checkpoint output
    check code == 0

  test "each driver imported directly without threads says what it needs":
    for (fixture, module) in [("direct_posix_driver.nim", "posix_driver"),
                              ("direct_web_driver.nim", "web_driver")]:
      let (output, code) = nimCheck(fixture, "off")
      checkpoint fixture & ":\n" & output
      check code != 0
      # The first error is the driver's own: `nim check` goes on to report
      # what fails after it, but a reader sees the cause first.
      var firstError = ""
      for line in output.splitLines:
        if "Error:" in line:
          firstError = line
          break
      check ("isonim_tui/drivers/" & module & " needs --threads:on") in
        firstError
