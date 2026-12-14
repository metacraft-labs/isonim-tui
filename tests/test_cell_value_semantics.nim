## test_cell_value_semantics
##
## The value semantics `isonim_tui/cells` promises for `Color`, `Cell` and
## `Strip`: which fields take part in equality, that the cached
## `contentHash` / `displayWidth` of a strip always describe its cells
## (whichever constructor or mutator built it), and what a terminal is sent
## for a cell (`cellText`).
##
## The compositor and the diff fast path lean on these: two cells that
## differ in any drawn property must compare unequal, and two strips whose
## cells differ must not share a content hash, or a changed cell would be
## treated as unchanged and never repainted. No mocks: real cell values.

import unittest
import std/unicode

import isonim_tui/cells

proc stripOf(s: string): Strip =
  var cells = newSeq[Cell](s.len)
  for i, ch in s:
    cells[i] = newCell(ch)
  newStrip(cells)

proc stripOfCell(c: Cell): Strip =
  newStrip(@[newCell('a'), c, newCell('z')])

suite "Color equality and hashing":
  test "test_color_kinds_never_compare_equal":
    # Same palette slot, different representation: a terminal draws these
    # differently (default vs. black, 16-colour vs. 256-colour vs. RGB).
    check defaultColor() != ansiColor(acBlack)
    check ansiColor(acBlack) != defaultColor()
    check ansiColor(acBlack) != indexedColor(0)
    check indexedColor(0) != ansiColor(acBlack)
    check indexedColor(0) != rgbColor(0, 0, 0)
    check defaultColor() != rgbColor(0, 0, 0)

  test "test_color_payload_takes_part_in_equality":
    check defaultColor() == defaultColor()
    check ansiColor(acRed) == ansiColor(acRed)
    check ansiColor(acRed) != ansiColor(acGreen)
    check indexedColor(17) == indexedColor(17)
    check indexedColor(17) != indexedColor(18)
    check rgbColor(1, 2, 3) == rgbColor(1, 2, 3)
    check rgbColor(1, 2, 3) != rgbColor(1, 2, 4)
    check rgbColor(1, 2, 3) != rgbColor(2, 1, 3)
    check rgbColor(1, 2, 3) != rgbColor(1, 3, 2)

  test "test_color_constructors_keep_their_arguments":
    let c = rgbColor(10, 20, 30)
    check c.kind == ckRgb
    check c.r == 10'u8
    check c.g == 20'u8
    check c.b == 30'u8
    let a = ansiColor(acCyan)
    check a.kind == ckAnsi
    check a.ansi == acCyan
    let x = indexedColor(208)
    check x.kind == ckIndexed
    check x.indexed == 208'u8
    check defaultColor().kind == ckDefault

  test "test_equal_colors_hash_equal_and_distinct_colors_hash_apart":
    check hash(rgbColor(1, 2, 3)) == hash(rgbColor(1, 2, 3))
    check hash(ansiColor(acRed)) == hash(ansiColor(acRed))
    check hash(rgbColor(1, 2, 3)) != hash(rgbColor(1, 2, 4))
    check hash(rgbColor(1, 2, 3)) != hash(rgbColor(1, 3, 3))
    check hash(ansiColor(acRed)) != hash(ansiColor(acGreen))
    check hash(indexedColor(1)) != hash(indexedColor(2))
    # The representation is part of the hash, as it is part of `==`.
    check hash(ansiColor(acRed)) != hash(indexedColor(1))
    check hash(defaultColor()) != hash(ansiColor(acBlack))

suite "Cell construction and equality":
  test "test_space_and_ghost_cells":
    let s = spaceCell()
    check s.rune == Rune(' '.ord)
    check s.width == 1
    check s.fg == defaultColor()
    check s.bg == defaultColor()
    check s.attrs == {}
    let g = ghostCell()
    check g.rune == Rune(0)
    check g.width == 0
    check g != s

  test "test_new_cell_width_estimate":
    check newCell('a').width == 1
    check newCell(' ').width == 1
    check newCell('~').width == 1
    check newCell('\x00').width == 0
    check newCell('\x1b').width == 0
    check newCell('\x1f').width == 0
    check newCell('\x7f').width == 0

  test "test_new_cell_keeps_colours_and_attributes":
    let c = newCell('x', fg = ansiColor(acRed), bg = ansiColor(acBlue),
                    attrs = {attrBold, attrItalic})
    check c.rune == Rune('x'.ord)
    check c.fg == ansiColor(acRed)
    check c.bg == ansiColor(acBlue)
    check c.attrs == {attrBold, attrItalic}
    let r = newCell(Rune(0x263A), fg = rgbColor(1, 2, 3),
                    bg = indexedColor(4), attrs = {attrStrike})
    check r.fg == rgbColor(1, 2, 3)
    check r.bg == indexedColor(4)
    check r.attrs == {attrStrike}

  test "test_every_drawn_field_takes_part_in_cell_equality":
    let base = newCell('x', fg = ansiColor(acRed))
    check base == newCell('x', fg = ansiColor(acRed))
    check base != newCell('y', fg = ansiColor(acRed))
    check base != newCell('x', fg = ansiColor(acGreen))
    check base != newCell('x', fg = ansiColor(acRed), bg = ansiColor(acRed))
    check base != newCell('x', fg = ansiColor(acRed), attrs = {attrBold})
    var underlined = base
    underlined.ul = rgbColor(9, 9, 9)
    check base != underlined
    var wide = base
    wide.width = 2
    check base != wide
    var marked = base
    marked.extra = "́"
    check base != marked

suite "cellText":
  test "test_cell_text_of_plain_wide_ghost_and_empty_cells":
    check cellText(newCell('a')) == "a"
    check cellText(newCell(Rune(0x4E2D))) == "中"
    check cellText(ghostCell()) == ""
    # An empty rune that still takes a cell is drawn as a blank.
    var blank = ghostCell()
    blank.width = 1
    check cellText(blank) == " "

  test "test_cell_text_appends_the_rest_of_the_grapheme":
    var c = newCell('e')
    c.extra = "́"
    check cellText(c) == "é"

suite "Strip cache always describes its cells":
  test "test_strip_hash_separates_cells_that_differ_in_one_field":
    let base = stripOfCell(newCell('x'))
    var ul = newCell('x')
    ul.ul = rgbColor(1, 2, 3)
    var marked = newCell('x')
    marked.extra = "́"
    var wide = newCell('x')
    wide.width = 2
    let variants = [
      stripOfCell(newCell('y')),
      stripOfCell(newCell('x', fg = ansiColor(acRed))),
      stripOfCell(newCell('x', bg = ansiColor(acRed))),
      stripOfCell(newCell('x', attrs = {attrBold})),
      stripOfCell(ul),
      stripOfCell(marked),
      stripOfCell(wide)]
    for v in variants:
      check v.contentHash != base.contentHash
      check v != base
    # Different attribute sets of the same size hash apart, too.
    check stripOfCell(newCell('x', attrs = {attrBold})).contentHash !=
      stripOfCell(newCell('x', attrs = {attrItalic})).contentHash

  test "test_strip_display_width_sums_cell_widths":
    var wide = newCell(Rune(0x4E2D))
    wide.width = 2
    check newStrip(@[wide, ghostCell(), newCell('a')]).displayWidth == 3
    check newStrip(@[newCell('a'), newCell('\x01')]).displayWidth == 1
    check newStrip(@[wide]).displayWidth == 2
    check newStrip(newSeq[Cell]()).displayWidth == 0

  test "test_empty_strip_is_all_blank_cells":
    let s = emptyStrip(4)
    check s.len == 4
    check s.displayWidth == 4
    for i in 0 ..< s.len:
      check s[i] == spaceCell()
    check s == stripOf("    ")
    check s.contentHash == stripOf("    ").contentHash

  test "test_strip_index_assignment_refreshes_the_cache":
    var s = stripOf("abc")
    s[1] = newCell('X')
    check s[1] == newCell('X')
    check s == stripOf("aXc")
    check s.contentHash == stripOf("aXc").contentHash
    s[2] = newCell('\x01')
    check s.displayWidth == 2

  test "test_strip_equality":
    check stripOf("abc") == stripOf("abc")
    check stripOf("abc") != stripOf("abd")
    check stripOf("abc") != stripOf("ab")
    check emptyStrip(0) == newStrip(newSeq[Cell]())
