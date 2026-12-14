## test_snapshot_stable_across_runs
##
## Running the same test 10 times in a tight loop produces byte-identical
## SVG and JSON outputs (no embedded timestamps, no nondeterministic ids,
## no font-metrics jitter).
##
## A second suite pins the plaintext encoder's trailing-whitespace trim
## to whole cells, so its output is valid UTF-8 and the same on every
## Nim version: Nim 2.2.4's `unicode.strip` cut the last byte off a row
## ending in `▅` (E2 96 85), and the goldens it recorded then differed
## from the output of Nim 2.2.10 on Windows.

import unittest
import isonim_tui
import std/[os, unicode]

const snapName = "m2_stable_across_runs"

proc snapDir(): string =
  let cwd = getCurrentDir()
  if dirExists(cwd / "tests" / "snapshots"):
    return cwd / "tests" / "snapshots"
  if dirExists(cwd / "snapshots"):
    return cwd / "snapshots"
  cwd / "tests" / "snapshots"

proc cleanSnap() =
  let d = snapDir() / snapName
  if dirExists(d):
    removeDir(d)

proc buildAndSnap(): tuple[svg, cellmap, plaintext, ansi, treedump: string] =
  ## Build a fresh harness, mount a fixed tree, return raw encoded
  ## output for each format. We use the encoders directly to bypass
  ## the file IO and assert byte-equality across runs of the *encode*
  ## step.
  let h = newTerminalTestHarness(20, 3)
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    let root = r.createElement("div")
    r.setAttribute(root, "id", "stable")
    r.appendChild(root, r.createTextNode("stable"))
    root)

  result.svg = encodeSvg(h.screenBuffer())
  result.cellmap = encodeCellMap(h.screenBuffer())
  result.plaintext = encodePlaintext(h.screenBuffer())
  result.ansi = encodeAnsi(h.screenBuffer())
  result.treedump = encodeTreeDump(h.compositor, h.root)

  h.dispose()

suite "M2: snapshot stability across runs":
  test "test_snapshot_stable_across_runs":
    cleanSnap()
    let baseline = buildAndSnap()
    for i in 1 ..< 10:
      let actual = buildAndSnap()
      check actual.svg == baseline.svg
      check actual.cellmap == baseline.cellmap
      check actual.plaintext == baseline.plaintext
      check actual.ansi == baseline.ansi
      check actual.treedump == baseline.treedump

proc rowOf(cols: int; text: string): ScreenBuffer =
  ## A one-row buffer holding `text`'s runes from column 0, blank after.
  result = newScreenBuffer(cols, 1)
  var col = 0
  for r in text.runes:
    result.setCell(0, col, newCell(r))
    inc col

suite "M2: plaintext encoder trims whole cells":
  test "test_plaintext_keeps_rune_ending_in_nel_byte":
    # U+2585 LOWER FIVE EIGHTHS BLOCK is E2 96 85; its last byte is the
    # value of U+0085 NEL, which is Unicode whitespace.
    check encodePlaintext(rowOf(6, "ab\u2585")) == "ab\u2585\n"
    check encodePlaintext(rowOf(6, "\u2585 ")) == "\u2585\n"

  test "test_plaintext_keeps_rune_ending_in_nbsp_byte":
    # U+2020 DAGGER is E2 80 A0; A0 is the value of U+00A0 NO-BREAK
    # SPACE. (A two-byte rune such as U+00E0, C3 A0, survived even the
    # old trim, which re-decoded it from its lead byte.)
    check encodePlaintext(rowOf(5, "x\u2020")) == "x\u2020\n"
    check encodePlaintext(rowOf(5, "x\u00E0")) == "x\u00E0\n"

  test "test_plaintext_output_is_valid_utf8":
    let enc = encodePlaintext(rowOf(8, "\u2585\u2020\u2585"))
    check validateUtf8(enc) == -1

  test "test_plaintext_trims_trailing_unicode_whitespace_cells":
    # Trailing blank cells, and a trailing NO-BREAK SPACE cell, go.
    check encodePlaintext(rowOf(6, "ok")) == "ok\n"
    check encodePlaintext(rowOf(6, "ok\u00A0")) == "ok\n"
    check encodePlaintext(rowOf(6, " ok")) == " ok\n"

  test "test_plaintext_keeps_all_blank_row_whole":
    # The committed goldens record a blank row at full width.
    check encodePlaintext(newScreenBuffer(4, 2)) == "    \n    \n"
