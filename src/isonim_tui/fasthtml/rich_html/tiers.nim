## rich_html/tiers.nim — the seven image tiers, as a value.
##
## From a true-pixel graphics protocol (tier 0: Kitty, iTerm2, Sixel) down to
## an ASCII luminance ramp (tier 6), with the sub-cell geometry of each tier
## and the Unicode repertoire it needs. Nothing here reads the environment.
##
## The ordinal is the tier number, so a LARGER ordinal is a WEAKER rendering;
## `weakerOf` is the only place the comparison is written.
##
## Quadrants, sextants and octants are never chosen automatically: they need a
## font that has them, which no probe can detect; they are reachable by an
## explicit choice. The octant table (U+1CD00, Unicode 16) is checked against
## Unicode 16.0's character names.
##
## `DrawableTiers` says a tier produces bytes for a terminal; `itProtocol`
## does, as an escape payload rather than a grid of cells.
## `CellRenderableTiers` is the set `cell_render.renderCells` renders, and the
## one a cell painter must ask.
##
## Provenance: ported from Metacraft Labs' CodeTracer rich HTML renderer and
## terminal graphics modules, relicensed by Metacraft Labs under this
## repository's MIT license (2026-12-17).

type
  ImageTier* = enum
    itProtocol = 0    ## Kitty / iTerm2 / Sixel — true pixels
    itHalfBlock = 1   ## `▀` — 1x2, two full colours per cell
    itQuadrant = 2    ## `▘▝▖▗▚▞█` — 2x2
    itSextant = 3     ## U+1FB00… — 2x3
    itOctant = 4      ## U+1CD00… — 2x4
    itBraille = 5     ## `⠀`-`⣿` — 2x4 shape, one colour pair per cell
    itAscii = 6       ## luminance ramp — 1x1

  ImageProtocol* = enum
    ## Which tier-0 protocol an emission uses, or `ipNone` for no tier 0 at all.
    ipNone
    ipKitty
    ipITerm2
    ipSixel

  ImageHint* = enum
    ihPhoto
    ihLineArt
    ihMask

  UnicodeRepertoire* = enum
    ## What a terminal-and-font pair can be relied on to draw, as a ladder so
    ## `>=` orders it. See this module's header for the version corrections.
    urAscii          ## nothing above U+007F
    urBlocks1_1      ## U+2580 half blocks — Unicode 1.1
    urWide3_2        ## U+2596-U+259F quadrants (3.2), U+2800 braille (3.0)
    urSextants13     ## U+1FB00-U+1FB3B — Unicode 13
    urOctants16      ## U+1CD00-U+1CDE5 — Unicode 16

  SubCell* = object
    cols*: int
    rows*: int

const
  AutomaticTiers* = {itProtocol, itHalfBlock, itBraille, itAscii}

  DrawableTiers* = {itProtocol, itHalfBlock, itQuadrant, itSextant,
                    itOctant, itBraille, itAscii}
    ## The tiers that produce BYTES FOR A TERMINAL, one way or another: all
    ## seven since the octant table was verified (see the header).

  CellRenderableTiers* = DrawableTiers - {itProtocol}
    ## The tiers `cell_render.renderCells` will render: every drawable tier
    ## except tier 0, whose emission is `emit.emitProtocolImage`'s escape
    ## payload and has no cells at all.

func subCell*(tier: ImageTier): SubCell =
  case tier
  of itProtocol: SubCell(cols: 0, rows: 0)  ## not a cell rendering at all
  of itHalfBlock: SubCell(cols: 1, rows: 2)
  of itQuadrant: SubCell(cols: 2, rows: 2)
  of itSextant: SubCell(cols: 2, rows: 3)
  of itOctant: SubCell(cols: 2, rows: 4)
  of itBraille: SubCell(cols: 2, rows: 4)
  of itAscii: SubCell(cols: 1, rows: 1)

func subCellCount*(tier: ImageTier): int =
  let g = subCell(tier)
  g.cols * g.rows

func candidatesPerCell*(tier: ImageTier): int =
  ## How many (glyph, fg, bg) triples the per-cell search considers.
  case tier
  of itProtocol: 0
  of itAscii: 0           ## a ramp lookup, not a search
  else: 1 shl subCellCount(tier)

func requiredRepertoire*(tier: ImageTier): UnicodeRepertoire =
  case tier
  of itProtocol: urAscii      ## the escape payload is ASCII; the protocol is
                              ## gated by `ImageProtocol`, not by a repertoire
  of itHalfBlock: urBlocks1_1
  of itQuadrant: urWide3_2
  of itBraille: urWide3_2
  of itSextant: urSextants13
  of itOctant: urOctants16
  of itAscii: urAscii

func needsTwoColours*(tier: ImageTier): bool =
  ## Whether the tier needs a foreground AND a background to mean anything.
  ## Tier 6 carries luminance in the GLYPH, so it survives a monochrome
  ## terminal; every cell tier above it does not.
  tier in {itHalfBlock, itQuadrant, itSextant, itOctant, itBraille}

func weakerOf*(a, b: ImageTier): ImageTier =
  ## The safer of two tiers — the one that asks LESS of the terminal.
  if ord(a) >= ord(b): a else: b

func isWeakerOrEqual*(a, b: ImageTier): bool =
  ## `a` asks no more of the terminal than `b` does.
  ord(a) >= ord(b)

func tierName*(tier: ImageTier): string =
  case tier
  of itProtocol: "protocol"
  of itHalfBlock: "half-block"
  of itQuadrant: "quadrant"
  of itSextant: "sextant"
  of itOctant: "octant"
  of itBraille: "braille"
  of itAscii: "ascii"

func parseTierName*(name: string): (bool, ImageTier) =
  ## `--image-tier=<name>`'s argument, matched against the enum's own published
  ## spellings — read off the enum, for `capabilities.parseTheme`'s reason: a
  ## tier added here is nameable on the same edit rather than a release later.
  ##
  ## THE FAILURE VALUE IS THE WEAKEST TIER, not `itProtocol`. A caller that
  ## ignored the `bool` — the mistake this shape exists to survive — gets the
  ## answer that cannot put garbage on a screen. `ImageTier`'s zero value is
  ## `itProtocol` for the spec-numbering reason above, so this is the one place
  ## in the package where a defaulted tier would have been optimistic, and it
  ## is written out rather than left to the enum.
  for tier in ImageTier:
    if tierName(tier) == name:
      return (true, tier)
  (false, itAscii)

func tierNames*(): string =
  ## The seven names, for a usage message. Same source as `parseTierName`.
  var parts: seq[string] = @[]
  for tier in ImageTier:
    parts.add tierName(tier)
  var acc = ""
  for i, p in parts:
    if i > 0: acc.add ", "
    acc.add p
  acc
