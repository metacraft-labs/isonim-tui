## Plain-text snapshot encoder.
##
## Produces a row-major dump of the screen buffer's runes. No styling,
## no escape sequences. The simplest possible diff format — `git diff`
## reads it directly.

import std/[unicode, strutils]
import ../../cells

proc isBlankCellText(text: string): bool =
  ## True when every rune of a cell's text is Unicode whitespace.
  ## `unicode.isWhiteSpace` tests the same code points as the default
  ## rune set of `unicode.strip` (`spaceRanges` and `unicodeSpaces` in
  ## the stdlib's `pure/includes/unicode_ranges.nim` list the same
  ## code points), so a row trims exactly the whitespace a correct
  ## `strip(leading = false)` would trim.
  for r in text.runes:
    if not r.isWhiteSpace:
      return false
  true

proc encodePlaintext*(buf: ScreenBuffer): string =
  ## One line per row, terminated by a single '\n'. Width-2 cells emit
  ## the wide rune; their ghost trailing-half cell is skipped.
  ##
  ## Trailing whitespace is trimmed so cosmetic blanks don't bloat the
  ## snapshot; tests still detect content differences exactly. The trim
  ## works on whole cells, so it can never cut a multi-byte UTF-8
  ## sequence. It deliberately does not call `unicode.strip`: in Nim
  ## 2.2.4 (the Linux dev shell's) its trailing scan decoded a lone
  ## UTF-8 continuation byte as the Latin-1 code point of the same
  ## value, so a row ending in a three- or four-byte rune whose last
  ## byte is 0x85 (NEL) or 0xA0 (NBSP) — `▅` is `E2 96 85` — lost that
  ## byte, and the encoder emitted invalid UTF-8 that differed between
  ## Nim versions. Nim 2.2.8
  ## and later find the rune head with `getRuneHeadIdx` instead
  ## (https://github.com/nim-lang/Nim/blob/v2.2.8/lib/pure/unicode.nim).
  ##
  ## A row with no non-blank cell is kept whole, at full width. That is
  ## what `unicode.strip(leading = false)` has always returned for an
  ## all-whitespace string (its trailing scan only moves the end once it
  ## meets a non-whitespace rune), and every committed golden records
  ## blank rows that way.
  var lines: seq[string] = @[]
  for r in 0 ..< buf.rowsCount:
    var line = ""
    var keep = -1  # byte length up to the end of the last non-blank cell
    for c in 0 ..< buf.cols:
      let cell = buf[r, c]
      if cell.width == 0: continue
      let text = cellText(cell)
      line.add text
      if not isBlankCellText(text):
        keep = line.len
    if keep >= 0:
      line.setLen(keep)
    lines.add line
  result = lines.join("\n") & "\n"
