## What the terminal renderer says it shows of CSS is what its cells show.
##
## Each sample is painted by the real compositor, through the same
## `setStyle` a component uses, and compared with the same tree without it.

import std/[sequtils, unicode, unittest]
import isonim/css/values/capabilities
import isonim_tui/cells
import isonim_tui/renderer
import isonim_tui/testing/harness
import isonim_tui/css_capabilities

const
  inColors = ["color", "background-color", "background"]
  shownColors = [("#7c7aed", rgbColor(0x7c, 0x7a, 0xed)),
    ("black", ansiColor(acBlack)), ("red", ansiColor(acRed)),
    ("green", ansiColor(acGreen)), ("yellow", ansiColor(acYellow)),
    ("blue", ansiColor(acBlue)), ("magenta", ansiColor(acMagenta)),
    ("cyan", ansiColor(acCyan)), ("white", ansiColor(acWhite))]

proc painted(property = ""; value = ""): seq[Cell] =
  ## Three lines of text in four rows. The last has the style.
  let h = newTerminalTestHarness(6, 4)
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    let root = r.createElement("div")
    for i, text in ["zero", "one", "two"]:
      let line = r.createElement("div")
      r.appendChild(line, r.createTextNode(text))
      if i == 2 and property.len > 0: r.setStyle(line, property, value)
      r.appendChild(root, line)
    root)
  for row in 0 ..< 4:
    for col in 0 ..< 6: result.add h.cellAt(row, col)
  h.dispose()

let plain = painted()

suite "What the terminal renderer shows of CSS":
  test "a colour of the list is the one in the cells":
    for property in inColors:
      for (value, color) in shownColors:
        checkpoint property & ": " & value
        check tuiCssCapabilities.showsCssValue(property, value)
        var wanted = plain
        for col in 0 ..< "two".len:
          if property == "color": wanted[12 + col].fg = color
          else: wanted[12 + col].bg = color
        let cells = painted(property, value)
        check cells[0 ..< 15] == wanted[0 ..< 15]

  test "a value of the list that says what is so without it changes nothing":
    for (property, value) in [("background-color", "transparent"),
        ("background", "transparent"), ("position", "static")]:
      checkpoint property & ": " & value
      check tuiCssCapabilities.showsCssValue(property, value)
      check painted(property, value) == plain

  test "a colour that is not in the list is not in the cells":
    for property in inColors:
      for value in ["#abc", "#7c7aedff", "orange", "rgb(1, 2, 3)", "currentcolor",
          "RED", "transparent"]:
        if value == "transparent" and property != "color": continue
        checkpoint property & ": " & value
        check not tuiCssCapabilities.showsCssValue(property, value)
        # The terminal's own colour stands in for it.
        check painted(property, value).allIt(it.fg in [plain[0].fg, defaultColor()] and
          it.bg == plain[0].bg)

  test "a value that is not in the list is not shown":
    for (property, value) in [("background", "linear-gradient(red, blue)"),
        ("position", "relative"), ("position", "fixed"), ("padding", "1px"),
        ("width", "3px"), ("top", "1px"), ("font-weight", "bold"),
        ("display", "none"), ("opacity", "0.5"), ("border", "1px solid red")]:
      checkpoint property & ": " & value
      check not tuiCssCapabilities.showsCssValue(property, value)
      check painted(property, value) == plain

  test "an absolute position is not where CSS puts it":
    check not tuiCssCapabilities.showsCssValue("position", "absolute")
    check painted("position", "absolute")[12].rune != plain[12].rune

  test "the list can be read and every part of it has a sample":
    check cssCapabilityProblems(tuiCssCapabilities).len == 0
    var samples = @[("background-color", "transparent"), ("background", "transparent"),
      ("position", "static")]
    for property in inColors:
      for (value, _) in shownColors: samples.add (property, value)
    check tuiCssCapabilities.cssCapabilitiesWithoutSample(samples).len == 0
