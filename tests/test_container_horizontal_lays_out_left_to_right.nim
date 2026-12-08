## test_container_horizontal_lays_out_left_to_right
##
## M23 Batch-3: `Container` with `clHorizontal` now dispatches to
## the real left-to-right horizontal-stack render path by default
## (the legacy vertical fall-through was retired and the affected
## M23 goldens were re-recorded against the new layout in the same
## change-set).
##
## We mount a Container with `clHorizontal` and assert each child's
## text occupies its expected slot, and that a style a child sets on one
## of its rows (a selected row in reverse video, say) stays on that
## child's slot of the row.

import unittest
import std/unicode
import isonim_tui

suite "M23 horizontal: container lays out left-to-right":

  test "test_horizontal_three_statics_share_row":
    let h = newTerminalTestHarness(40, 3)
    var container: ContainerWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      container = newContainer(r,
        width = 30, viewportHeight = 1,
        layout = clHorizontal)
      for label in ["AAA", "BBB", "CCC"]:
        let s = newStatic(r, label, width = cellWidth(label), height = 1)
        # Tag the child with a declared cell-width so the horizontal
        # layout can honour it (matches how other widgets advertise
        # their natural width to layout).
        r.setAttribute(s.node, "data-cell-width", $cellWidth(label))
        container.append(s.node)
      r.appendChild(root, container.node)
      root)

    # Each label is 3 cells: AAA (0..2), BBB (3..5), CCC (6..8). Then
    # the rest of the 30-cell row is padded with spaces.
    check h.cellAt(0, 0).rune == Rune('A'.ord)
    check h.cellAt(0, 1).rune == Rune('A'.ord)
    check h.cellAt(0, 2).rune == Rune('A'.ord)
    check h.cellAt(0, 3).rune == Rune('B'.ord)
    check h.cellAt(0, 5).rune == Rune('B'.ord)
    check h.cellAt(0, 6).rune == Rune('C'.ord)
    check h.cellAt(0, 8).rune == Rune('C'.ord)
    check h.cellAt(0, 9).rune == Rune(' '.ord)
    check h.cellAt(0, 29).rune == Rune(' '.ord)

    h.dispose()

  test "test_horizontal_natural_widths_when_no_attribute":
    # Without `data-cell-width`, the container falls back to the
    # natural display-width of the child's text payload.
    let h = newTerminalTestHarness(40, 2)
    var container: ContainerWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      container = newContainer(r,
        width = 20, viewportHeight = 1,
        layout = clHorizontal)
      for label in ["X", "YY", "ZZZ"]:
        let s = newStatic(r, label, width = cellWidth(label), height = 1)
        container.append(s.node)
      r.appendChild(root, container.node)
      root)

    # Natural widths: X(1), YY(2), ZZZ(3). Total = 6, slack = 14, all
    # consumed as padding to fill the row.
    check h.cellAt(0, 0).rune == Rune('X'.ord)
    check h.cellAt(0, 1).rune == Rune('Y'.ord)
    check h.cellAt(0, 2).rune == Rune('Y'.ord)
    check h.cellAt(0, 3).rune == Rune('Z'.ord)
    check h.cellAt(0, 5).rune == Rune('Z'.ord)
    check h.cellAt(0, 6).rune == Rune(' '.ord)

    h.dispose()

  test "test_horizontal_keeps_a_childs_row_style_in_its_slot":
    # Two children of two rows each. The left child's first row is in
    # reverse video and the right child's second row is bold, the way a
    # tree marks its cursor row; every other row is plain.
    let h = newTerminalTestHarness(10, 2)
    var container: ContainerWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      proc child(rows: openArray[(string, string)]): TerminalNode =
        result = r.createElement("div")
        for (text, style) in rows:
          let row = r.createElement("div")
          if style.len > 0:
            r.setStyle(row, style, "true")
          r.appendChild(row, r.createTextNode(text))
          r.appendChild(result, row)
      let root = r.createElement("div")
      container = newContainer(r, width = 8, viewportHeight = 2,
                               layout = clHorizontal)
      container.appendAll([
        child([("AAAA", "reverse"), ("aaaa", "")]),
        child([("BBBB", ""), ("bbbb", "bold")])])
      r.appendChild(root, container.node)
      root)

    for col in 0 .. 3:
      check h.cellAt(0, col).rune == Rune('A'.ord)
      check attrReverse in h.cellAt(0, col).attrs
      check h.cellAt(1, col).attrs == {}
    for col in 4 .. 7:
      check h.cellAt(0, col).rune == Rune('B'.ord)
      check h.cellAt(0, col).attrs == {}
      check h.cellAt(1, col).rune == Rune('b'.ord)
      check attrBold in h.cellAt(1, col).attrs
    # Past the container's width nothing is styled.
    check h.cellAt(0, 8).attrs == {}

    h.dispose()

  test "test_horizontal_plain_rows_stay_one_text_node":
    # A row whose slots carry no style is painted from a single text
    # node, as before styles were carried, so unstyled layouts keep
    # their exact tree.
    let h = newTerminalTestHarness(10, 1)
    var container: ContainerWidget
    h.mount(proc(r: TerminalRenderer): TerminalNode =
      let root = r.createElement("div")
      container = newContainer(r, width = 6, viewportHeight = 1,
                               layout = clHorizontal)
      for label in ["XYZ", "UVW"]:
        container.append(newStatic(r, label, width = 3, height = 1).node)
      r.appendChild(root, container.node)
      root)

    check container.node.children.len == 1
    let row = container.node.children[0]
    check row.children.len == 1
    check row.children[0].kind == tnkText
    check row.children[0].text == "XYZUVW"

    h.dispose()
