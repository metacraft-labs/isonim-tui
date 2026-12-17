## rich_html/oklab.nim — the Oklab colour space.
##
## The cell tiers choose glyph colours by perceptual distance; Oklab
## (Björn Ottosson, 2020) is close enough to perceptually uniform that a
## squared Euclidean distance in it ranks candidates the way an eye does.
##
## Provenance: ported from Metacraft Labs' CodeTracer rich HTML renderer and
## terminal graphics modules, relicensed by Metacraft Labs under this
## repository's MIT license (2026-12-17).

import std/math

import ./raster

type
  Oklab* = object
    l*: float
    a*: float
    b*: float

func srgbToLinear(channel: uint8): float =
  ## The sRGB electro-optical transfer function, on 0..1.
  let c = float(channel) / 255.0
  if c <= 0.04045: c / 12.92
  else: pow((c + 0.055) / 1.055, 2.4)

func toOklab*(c: Rgb): Oklab =
  ## sRGB bytes to Oklab. Ottosson's `linear_srgb_to_oklab`.
  let r = srgbToLinear(c.r)
  let g = srgbToLinear(c.g)
  let b = srgbToLinear(c.b)

  let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
  let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
  let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b

  let lc = cbrt(l)
  let mc = cbrt(m)
  let sc = cbrt(s)

  Oklab(
    l: 0.2104542553 * lc + 0.7936177850 * mc - 0.0040720468 * sc,
    a: 1.9779984951 * lc - 2.4285922050 * mc + 0.4505937099 * sc,
    b: 0.0259040371 * lc + 0.7827717662 * mc - 0.8086757660 * sc)

func oklabDistanceSq*(a, b: Oklab): float =
  ## Squared Euclidean distance in Oklab. See the header for why it is squared.
  let dl = a.l - b.l
  let da = a.a - b.a
  let db = a.b - b.b
  dl * dl + da * da + db * db

func oklabDistanceSq*(a, b: Rgb): float {.inline.} =
  oklabDistanceSq(toOklab(a), toOklab(b))
