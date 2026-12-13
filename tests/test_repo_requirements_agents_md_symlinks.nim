## test_repo_requirements_agents_md_symlinks
##
## Asserts:
##   * `AGENTS.md` exists.
##   * `CLAUDE.md` does NOT exist (not even as a dangling symlink): Claude
##     Code reads `AGENTS.md` itself and a `CLAUDE.md` shadows it.
##   * `.github/copilot-instructions.md` is a symlink to `../AGENTS.md`.
##
## The organisation's repository requirements name `AGENTS.md` as the one
## agent-instruction file.
##
## The symlink is checked three ways, because Nim cannot read a link's
## target on Windows: `os.expandSymlink` is documented as "On Windows this
## is a noop, `symlinkPath` is simply returned" and returns its argument
## there (lib/std/private/ossymlinks.nim, `when defined(windows)`).
##
##   1. The checkout holds a symlink (`symlinkExists`: `lstat` + `S_ISLNK`
##      on POSIX, `FILE_ATTRIBUTE_REPARSE_POINT` on Windows), and it
##      resolves to `AGENTS.md` (`sameFile` follows links on both).
##   2. The committed tree records it as a symlink whose target is the
##      literal `../AGENTS.md`: Git stores a symlink as an index entry of
##      mode 120000 whose blob is the target text
##      (https://git-scm.com/docs/index-format, "object type"), read with
##      `git ls-files -s` and `git cat-file -p`. This works on every
##      platform, including a Windows checkout made with core.symlinks.
##   3. On POSIX, `readlink` (`expandSymlink`) returns that same literal.
##
## Running `git` makes this a repository-state test: `repro.nim` declares
## it with `mutableGitState`, so its result is never cached.

import unittest
import std/[os, osproc, streams, strutils]

const repoRoot = currentSourcePath().parentDir().parentDir()

proc gitOut(args: openArray[string]): string =
  ## Run `git -C <repoRoot> <args>` without a shell and return stdout.
  ## Fails the test (rather than skipping) when git is missing or fails.
  let git = findExe("git")
  doAssert git.len > 0, "git not found on PATH"
  let p = startProcess(git, args = @["-C", repoRoot] & @args,
                       options = {})
  defer: p.close()
  result = p.outputStream.readAll()
  let code = p.waitForExit()
  doAssert code == 0, "git " & args.join(" ") & " exited " & $code

suite "repo requirements: AGENTS.md + symlinks":
  test "test_AGENTS_md_exists":
    check fileExists(repoRoot / "AGENTS.md")

  test "test_CLAUDE_md_is_absent":
    # On Windows with core.symlinks=false the old CLAUDE.md -> AGENTS.md
    # symlink was checked out as a file holding the single word "AGENTS.md",
    # which is all a Claude Code session there then saw. `symlinkExists` is
    # checked as well as `fileExists` so a dangling symlink is still caught.
    let claudeMd = repoRoot / "CLAUDE.md"
    check not fileExists(claudeMd)
    check not symlinkExists(claudeMd)

  test "test_copilot_instructions_symlinks_to_AGENTS_md":
    let copilot = repoRoot / ".github" / "copilot-instructions.md"
    # 1. A symlink in the checkout, resolving to AGENTS.md.
    check symlinkExists(copilot)
    check sameFile(copilot, repoRoot / "AGENTS.md")
    # 2. Committed as a symlink (mode 120000) with target `../AGENTS.md`.
    #    `ls-files -s` prints "<mode> <object> <stage>\t<path>".
    let entry = gitOut(["ls-files", "-s", "--",
                        ".github/copilot-instructions.md"]).strip()
    let fields = entry.split('\t')[0].splitWhitespace()
    check fields.len == 3
    if fields.len == 3:
      check fields[0] == "120000"
      check gitOut(["cat-file", "-p", fields[1]]) == "../AGENTS.md"
    # 3. On POSIX the link itself says the same thing.
    when not defined(windows):
      check expandSymlink(copilot) == "../AGENTS.md"
