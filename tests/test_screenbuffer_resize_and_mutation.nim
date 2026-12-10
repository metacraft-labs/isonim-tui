## test_screenbuffer_resize_and_mutation
##
## `ScreenBuffer` beyond the equal-size, single-cell cases of
## `test_screenbuffer_diff_empty`: its dimensions and indexing, the row
## mutators (`setCell`, `setRow`) keeping each row's cache in step with its
## cells, buffer equality, and `diff` between buffers of different sizes --
## the resize case, where the compositor must paint every new row and blank
## every row and column the new buffer no longer covers.

import unittest
import std/unicode

import isonim_tui/cells

proc stripOf(s: string): Strip =
  var cells = newSeq[Cell](s.len)
  for i, ch in s:
    cells[i] = newCell(ch)
  newStrip(cells)

proc allBlank(cells: seq[Cell]): bool =
  for c in cells:
    if c != spaceCell(): return false
  true

suite "ScreenBuffer shape and mutators":
  test "test_new_screenbuffer_dimensions":
    let b = newScreenBuffer(7, 3)
    check b.cols == 7
    check b.rowsCount == 3
    check b.rows.len == 3
    for r in 0 ..< 3:
      check b.rows[r].len == 7
      check b.rows[r] == emptyStrip(7)

  test "test_index_reads_row_then_column":
    var b = newScreenBuffer(6, 3)
    b.setCell(1, 4, newCell('X'))
    b.setCell(2, 0, newCell('Y'))
    check b[1, 4] == newCell('X')
    check b[2, 0] == newCell('Y')
    check b[0, 0] == spaceCell()
    check b.rows[1].cells[4] == newCell('X')

  test "test_set_cell_refreshes_the_row_cache":
    var b = newScreenBuffer(4, 2)
    b.setCell(1, 2, newCell('Q'))
    check b.rows[1] == stripOf("  Q ")
    check b.rows[1].contentHash == stripOf("  Q ").contentHash
    b.setCell(1, 3, newCell('\x01')) # a zero-width cell
    check b.rows[1].displayWidth == 3
    check b.rows[0] == emptyStrip(4)

  test "test_set_row_replaces_the_row":
    var b = newScreenBuffer(3, 2)
    b.setRow(1, stripOf("abc"))
    check b.rows[1] == stripOf("abc")
    check b[1, 2] == newCell('c')
    let regions = newScreenBuffer(3, 2).diff(b)
    check regions.len == 1
    check regions[0].row == 1
    check regions[0].col == 0
    check regions[0].width == 3

  test "test_buffer_equality_covers_dimensions_and_cells":
    check newScreenBuffer(4, 2) == newScreenBuffer(4, 2)
    check newScreenBuffer(4, 2) != newScreenBuffer(4, 3)
    check newScreenBuffer(4, 3) != newScreenBuffer(4, 2)
    check newScreenBuffer(4, 2) != newScreenBuffer(5, 2)
    # With no rows there are no cells to tell the widths apart.
    check newScreenBuffer(4, 0) == newScreenBuffer(4, 0)
    check newScreenBuffer(4, 0) != newScreenBuffer(5, 0)
    var b = newScreenBuffer(4, 2)
    b.setCell(1, 1, newCell('x'))
    check b != newScreenBuffer(4, 2)
    check newScreenBuffer(4, 2) != b

suite "ScreenBuffer.diff across a resize":
  test "test_diff_one_new_row_is_painted":
    let a = newScreenBuffer(3, 2)
    var b = newScreenBuffer(3, 3)
    b.setRow(2, stripOf("xyz"))
    let regions = a.diff(b)
    check regions.len == 1
    check regions[0].row == 2
    check regions[0].col == 0
    check regions[0].width == 3
    check regions[0].cells == stripOf("xyz").cells

  test "test_diff_several_new_rows_are_painted_in_order":
    let a = newScreenBuffer(3, 2)
    let b = newScreenBuffer(3, 5)
    let regions = a.diff(b)
    check regions.len == 3
    for i, r in regions:
      check r.row == 2 + i
      check r.col == 0
      check r.width == 3
      check r.cells.len == 3

  test "test_diff_dropped_rows_are_blanked_at_the_old_width":
    var a = newScreenBuffer(5, 3)
    a.setRow(1, stripOf("hello"))
    a.setRow(2, stripOf("world"))
    let b = newScreenBuffer(2, 1)
    let regions = a.diff(b)
    # Row 0: columns 2..4 are no longer covered; rows 1 and 2 are gone.
    check regions.len == 3
    check regions[0].row == 0
    check regions[0].col == 2
    check regions[0].width == 3
    check allBlank(regions[0].cells)
    for i in 1 .. 2:
      check regions[i].row == i
      check regions[i].col == 0
      check regions[i].width == 5
      check regions[i].cells.len == 5
      check allBlank(regions[i].cells)

  test "test_diff_one_dropped_row":
    let a = newScreenBuffer(4, 2)
    let b = newScreenBuffer(4, 1)
    let regions = a.diff(b)
    check regions.len == 1
    check regions[0].row == 1
    check regions[0].width == 4
    check allBlank(regions[0].cells)
