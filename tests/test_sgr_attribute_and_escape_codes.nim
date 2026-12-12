## test_sgr_attribute_and_escape_codes
##
## The byte-level contract of `isonim_tui/text/ansi` that the other SGR
## suites leave implicit: the ECMA-48 / xterm code each `Attr` is turned on
## and off with, the 16-colour foreground / background codes (30-37 / 90-97,
## 40-47 / 100-107), the order a transition puts its codes in, that a
## transition leaves exactly the target attributes on (SGR 22 turns bold and
## dim off together), the cursor and screen-mode escapes, and the colour
## helpers (`namedColor`, `colorB`).
##
## A wrong code here is a wrong picture on every terminal (SGR 21 is double
## underline, not "bold off"; SGR 38 opens an extended colour), so each code
## is pinned individually. No mocks: the real encoder.

import unittest
import std/strutils

import isonim_tui/cells
import isonim_tui/text/ansi

const allAnsi = [acBlack, acRed, acGreen, acYellow, acBlue, acMagenta,
                 acCyan, acWhite, acBrightBlack, acBrightRed, acBrightGreen,
                 acBrightYellow, acBrightBlue, acBrightMagenta, acBrightCyan,
                 acBrightWhite]

proc afterSgr(shown: set[Attr]; bytes: string): set[Attr] =
  ## The attributes a terminal that shows `shown` shows once it has read the
  ## SGR sequences in `bytes`, by the ECMA-48 (8.3.117) / xterm meaning of
  ## each code: 22 is "normal intensity", neither bold nor faint.
  result = shown
  var i = 0
  while i < bytes.len:
    let stop = bytes.find('m', i)
    doAssert bytes.continuesWith("\x1b[", i) and stop > i,
      "not an SGR sequence: " & bytes.escape
    for p in bytes[i + 2 ..< stop].split(';'):
      let code = if p.len == 0: 0 else: parseInt(p)
      case code
      of 0: result = {}
      of 1: result.incl attrBold
      of 2: result.incl attrDim
      of 3: result.incl attrItalic
      of 4: result.incl attrUnderline
      of 5: result.incl attrBlink
      of 7: result.incl attrReverse
      of 8: result.incl attrInvisible
      of 9: result.incl attrStrike
      of 22: result = result - {attrBold, attrDim}
      of 23: result.excl attrItalic
      of 24: result.excl attrUnderline
      of 25: result.excl attrBlink
      of 27: result.excl attrReverse
      of 28: result.excl attrInvisible
      of 29: result.excl attrStrike
      else: doAssert false, "not an attribute code: " & p
    i = stop + 1

suite "SGR attribute codes":
  test "test_sgr_attribute_on_codes":
    let expected = [(attrBold, 1), (attrDim, 2), (attrItalic, 3),
                    (attrUnderline, 4), (attrBlink, 5), (attrReverse, 7),
                    (attrInvisible, 8), (attrStrike, 9)]
    for (a, code) in expected:
      check renderSgr(newStyle(), newStyle(attrs = {a})) ==
        "\x1b[" & $code & "m"

  test "test_sgr_attribute_off_codes":
    # Bold and dim share SGR 22 (normal intensity); the rest have their
    # own targeted reset, so no full `\e[0m` is needed.
    let expected = [(attrBold, 22), (attrDim, 22), (attrItalic, 23),
                    (attrUnderline, 24), (attrBlink, 25), (attrReverse, 27),
                    (attrInvisible, 28), (attrStrike, 29)]
    for (a, code) in expected:
      check renderSgr(newStyle(attrs = {a}), newStyle()) ==
        "\x1b[" & $code & "m"

  test "test_sgr_removals_come_before_additions":
    # Bold -> dim: SGR 22 also clears dim, so it must precede the 2.
    let bold = newStyle(attrs = {attrBold})
    let dim = newStyle(attrs = {attrDim})
    check renderSgr(bold, dim) == "\x1b[22;2m"
    check renderSgr(newStyle(attrs = {attrItalic}),
                    newStyle(attrs = {attrUnderline})) == "\x1b[23;4m"

  test "test_sgr_22_resends_the_kept_bold_or_dim":
    # SGR 22 turns bold and dim off together, so a transition that drops
    # one of the pair must turn the other back on after it: a bare 22
    # leaves neither.
    let both = newStyle(attrs = {attrBold, attrDim})
    check renderSgr(both, newStyle(attrs = {attrDim})) == "\x1b[22;2m"
    check renderSgr(both, newStyle(attrs = {attrBold})) == "\x1b[22;1m"

  test "test_sgr_every_attribute_transition_reaches_its_target":
    # For each of the 256 x 256 pairs of attribute sets, a terminal that
    # shows prev's attributes and reads renderSgr(prev, curr) shows
    # exactly curr's.
    var sets = @[default(set[Attr])]
    for a in Attr:
      for i in 0 ..< sets.len:
        sets.add(sets[i] + {a})
    check sets.len == 256
    var wrong: seq[string] = @[]
    for prev in sets:
      for curr in sets:
        let bytes = renderSgr(newStyle(attrs = prev), newStyle(attrs = curr))
        let shown = afterSgr(prev, bytes)
        if shown != curr:
          wrong.add($prev & " -> " & $curr & ": " & bytes.escape &
                    " leaves " & $shown)
    for w in wrong[0 ..< min(wrong.len, 3)]:
      checkpoint w
    check wrong.len == 0

  test "test_sgr_attributes_and_colours_in_one_sequence":
    let prev = newStyle()
    let curr = newStyle(fg = ansiColor(acRed), bg = ansiColor(acBlue),
                        attrs = {attrBold})
    check renderSgr(prev, curr) == "\x1b[1;31;44m"

suite "SGR colour codes":
  test "test_sgr_sixteen_foreground_colours":
    for i, c in allAnsi:
      let code = if i < 8: 30 + i else: 90 + (i - 8)
      check renderSgr(newStyle(), newStyle(fg = ansiColor(c))) ==
        "\x1b[" & $code & "m"

  test "test_sgr_sixteen_background_colours":
    for i, c in allAnsi:
      let code = if i < 8: 40 + i else: 100 + (i - 8)
      check renderSgr(newStyle(), newStyle(bg = ansiColor(c))) ==
        "\x1b[" & $code & "m"

  test "test_sgr_background_indexed_and_default":
    check renderSgr(newStyle(), newStyle(bg = indexedColor(208))) ==
      "\x1b[48;5;208m"
    check renderSgr(newStyle(bg = ansiColor(acRed)), newStyle()) == "\x1b[49m"
    check renderSgr(newStyle(bg = rgbColor(1, 2, 3)), newStyle()) == "\x1b[49m"

  test "test_sgr_indexed_foreground_full_range":
    for idx in [0'u8, 15, 16, 231, 255]:
      check renderSgr(newStyle(), newStyle(fg = indexedColor(idx))) ==
        "\x1b[38;5;" & $idx & "m"

  test "test_sgr_underline_colour_bright_ansi_is_its_palette_index":
    check renderSgr(newStyle(), newStyle(ul = ansiColor(acBrightRed))) ==
      "\x1b[58:5:9m"
    check renderSgr(newStyle(), newStyle(ul = ansiColor(acBrightWhite))) ==
      "\x1b[58:5:15m"

suite "cursor and screen-mode escapes":
  test "test_cursor_to_is_one_based_row_then_column":
    check cursorTo(0, 0) == "\x1b[1;1H"
    check cursorTo(2, 5) == "\x1b[3;6H"
    check cursorTo(23, 79) == "\x1b[24;80H"

  test "test_cursor_relative_moves":
    check cursorUp() == "\x1b[1A"
    check cursorDown() == "\x1b[1B"
    check cursorForward() == "\x1b[1C"
    check cursorBack() == "\x1b[1D"
    check cursorUp(3) == "\x1b[3A"
    check cursorDown(4) == "\x1b[4B"
    check cursorForward(5) == "\x1b[5C"
    check cursorBack(6) == "\x1b[6D"

  test "test_cursor_save_restore_hide_show":
    check cursorSave() == "\x1b[s"
    check cursorRestore() == "\x1b[u"
    check cursorHide() == "\x1b[?25l"
    check cursorShow() == "\x1b[?25h"

  test "test_clear_and_alt_screen":
    check clearScreen() == "\x1b[2J"
    check clearLine() == "\x1b[2K"
    check enableAltScreen() == "\x1b[?1049h"
    check disableAltScreen() == "\x1b[?1049l"

suite "colour helpers":
  test "test_named_colors_cover_the_sixteen_palette_entries":
    check namedColors.len == 16
    for i, entry in namedColors:
      check entry.ansi == allAnsi[i]
      check namedColor(entry.name) == ansiColor(allAnsi[i])
    check namedColor("red") == ansiColor(acRed)
    check namedColor("bright_black") == ansiColor(acBrightBlack)
    check namedColor("bright_white") == ansiColor(acBrightWhite)

  test "test_unknown_named_color_is_the_default_colour":
    check namedColor("no-such-colour") == defaultColor()
    check namedColor("") == defaultColor()
    check namedColor("Red") == defaultColor()

  test "test_color_builder_matches_the_plain_constructors":
    check colorB.indexed(5) == indexedColor(5)
    check colorB.indexed(200) == indexedColor(200)
    check colorB.ansi(acRed) == ansiColor(acRed)
    check colorB.ansi(acBrightCyan) == ansiColor(acBrightCyan)
    check colorB.ansi(acRed) != indexedColor(1)
