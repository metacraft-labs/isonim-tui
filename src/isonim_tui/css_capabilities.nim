## What the terminal renderer shows of CSS.
##
## Per property, the values that reach the screen through
## `TerminalRenderer.setStyle` as they are written: a CSS value definition,
## and the units and hex colours that are read (isonim's
## `css/values/capabilities`). An editor uses the list to say which values a
## terminal cannot show. A value of a stylesheet (`addCss`) is TCSS, which has
## a grammar of its own.
##
## A colour's name is shown in the shade the terminal gives it, which its user
## chooses; `#rrggbb` is shown as it is. `transparent` text is not: it takes
## the terminal's own colour. An absolute position is not, because it starts at
## the screen's first cell and not where the element stood.

const colors = "<hex-color> | black | red | green | yellow | blue | magenta | " &
  "cyan | white"

const tuiCssCapabilities*: seq[tuple[property, syntax, forms: string]] = @[
  ("color", colors, "#6"),
  ("background-color", colors & " | transparent", "#6"),
  ("background", colors & " | transparent", "#6"),
  ("position", "static", "")]
