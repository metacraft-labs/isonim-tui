## fasthtml/svg.nim — the safe SVG subset (FastHTML Standard §5) and the
## markup an SVG rasterizer is given.
##
## Core, dependency-free: the portable-subset validator checks inline
## `<svg>` and the content directory's `.svg` files with `checkSvgNode` /
## `checkSvgSource`, and the SVG add-on (`addons/svg_resvg.nim`) refuses
## the same things before it rasterizes. Static drawing only: shapes,
## paths, text, groups, gradients and clip paths. Refused: `<script>`,
## `<foreignObject>`, animation (`<animate*>`, `<set>`), `<filter>`, any
## element outside the list, `on*` handlers, and every reference that
## leaves the document (`href` / `xlink:href` / `url(…)` to anything but a
## `#fragment` or a `data:` URI on `<image>`).
##
## The HTML parser lower-cases names, so `svgMarkup` restores SVG's
## camelCase ones (`viewBox`, `clipPath`, …) when it writes an element out.

import std/[strutils, xmltree]
import ./dom

const
  SvgElements* = [
    "svg", "g", "rect", "line", "polyline", "polygon", "circle", "ellipse", "path",
    "text", "tspan", "defs", "clippath", "title", "desc", "lineargradient",
    "radialgradient", "stop", "image"]
  ## Named because each is refused for a reason of its own (script,
  ## arbitrary HTML, animation, unbounded filter cost).
  SvgForbiddenElements* = [
    "script", "foreignobject", "animate", "animatemotion", "animatetransform",
    "animatecolor", "set", "filter", "iframe", "use", "style"]
  SvgAttributes* = [
    "id", "class", "style", "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry",
    "fx", "fy", "width", "height", "d", "points", "viewbox", "preserveaspectratio",
    "transform", "fill", "fill-opacity", "fill-rule", "stroke", "stroke-width",
    "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-dasharray",
    "stroke-dashoffset", "stroke-miterlimit", "opacity", "color", "visibility", "display",
    "font-family", "font-size", "font-weight", "font-style", "text-anchor",
    "dominant-baseline", "alignment-baseline", "letter-spacing", "word-spacing", "dx", "dy",
    "rotate", "textlength", "lengthadjust", "clip-path", "clip-rule", "clippathunits",
    "offset", "stop-color", "stop-opacity", "gradientunits", "gradienttransform",
    "spreadmethod", "href", "xlink:href", "xmlns", "xmlns:xlink", "version", "role",
    "aria-label", "vector-effect", "shape-rendering", "text-rendering", "paint-order"]
  ## Lower-case name → the name SVG spells it with.
  CamelNames = [
    ("viewbox", "viewBox"), ("preserveaspectratio", "preserveAspectRatio"),
    ("clippath", "clipPath"), ("clippathunits", "clipPathUnits"),
    ("lineargradient", "linearGradient"), ("radialgradient", "radialGradient"),
    ("gradientunits", "gradientUnits"), ("gradienttransform", "gradientTransform"),
    ("spreadmethod", "spreadMethod"), ("textlength", "textLength"),
    ("lengthadjust", "lengthAdjust"), ("foreignobject", "foreignObject")]
  SvgNs* = "http://www.w3.org/2000/svg"

type
  SvgIssue* = object
    line*: int
    kind*: string            ## `element`, `attribute`, `url`, `parse`
    name*: string

proc svgName*(lower: string): string =
  ## SVG's spelling of a lower-cased element or attribute name.
  for (a, b) in CamelNames:
    if a == lower: return b
  lower

proc isLocalRef(v: string): bool =
  ## A reference that stays inside the document.
  let u = v.strip
  u.startsWith("#")

proc externalUrls(v: string): seq[string] =
  ## The `url(…)` references of a value that leave the document.
  var i = v.toLowerAscii.find("url(")
  while i >= 0:
    var j = i + 4
    let close = v.find(')', j)
    if close < 0:
      result.add v[i .. ^1]
      return
    let inner = v[j ..< close].strip(chars = Whitespace + {'"', '\''})
    if not inner.startsWith("#"): result.add inner
    i = v.toLowerAscii.find("url(", close)

proc checkSvgNode*(n: FhNode; issues: var seq[SvgIssue]) =
  ## Every issue of the SVG subtree rooted at `n` (an `svg` element).
  if n.kind != fhElement: return
  let tag = n.tag
  if tag in SvgForbiddenElements or tag notin SvgElements:
    issues.add SvgIssue(line: n.line, kind: "element", name: "svg " & svgName(tag))
    return
  for (k, v) in n.attrs:
    if k.startsWith("on"):
      issues.add SvgIssue(line: n.line, kind: "attribute", name: "svg " & tag & "[" & k & "]")
    elif k notin SvgAttributes:
      issues.add SvgIssue(line: n.line, kind: "attribute", name: "svg " & tag & "[" & k & "]")
    elif k in ["href", "xlink:href"]:
      let local = isLocalRef(v) or (tag == "image" and v.strip.toLowerAscii.startsWith("data:image/"))
      if not local:
        issues.add SvgIssue(line: n.line, kind: "url", name: v[0 ..< min(120, v.len)])
    for u in externalUrls(v):
      issues.add SvgIssue(line: n.line, kind: "url", name: u[0 ..< min(120, u.len)])
  for c in n.children:
    if c.kind == fhElement: checkSvgNode(c, issues)

proc checkSvgSource*(source: string): seq[SvgIssue] =
  ## Every issue of an SVG document's text (a `.svg` file, or markup an
  ## add-on is asked to draw). An empty result means it may be drawn.
  if source.len > 1024 * 1024:
    return @[SvgIssue(line: 0, kind: "parse", name: "SVG larger than 1 MiB")]
  let lower = source.toLowerAscii
  # Entity declarations can expand without bound or name outside files.
  if "<!entity" in lower or "<!doctype" in lower:
    result.add SvgIssue(line: 0, kind: "parse", name: "SVG with a DOCTYPE or entity declaration")
  let doc = parseHtml(source)
  for e in doc.errors:
    if e.message.startsWith("node limit") or e.message.startsWith("input larger") or
       e.message.startsWith("nesting deeper"):
      result.add SvgIssue(line: e.line, kind: "parse", name: e.message)
  var root: FhNode = nil
  for n in doc.root.children:
    if n.kind == fhElement:
      if root == nil and n.tag == "svg": root = n
      elif n.tag notin ["html", "head", "body"]:
        result.add SvgIssue(line: n.line, kind: "element", name: "svg " & n.tag)
  if root == nil:
    # The parser may have wrapped it; look one level down.
    let svg = doc.root.findFirst("svg")
    if svg == nil:
      result.add SvgIssue(line: 0, kind: "parse", name: "no <svg> element")
      return
    root = svg
  checkSvgNode(root, result)

proc svgRoot*(source: string): FhNode =
  ## The `svg` element of an SVG document's text (nil when none).
  parseHtml(source).root.findFirst("svg")

proc writeSvg(n: FhNode; res: var string; root: bool) =
  case n.kind
  of fhText:
    res.add xmltree.escape(n.text)
  of fhElement:
    let name = svgName(n.tag)
    res.add "<" & name
    var hasNs = false
    for (k, v) in n.attrs:
      if k == "xmlns": hasNs = true
      res.add " " & svgName(k) & "=\"" & xmltree.escape(v) & "\""
    if root and not hasNs: res.add " xmlns=\"" & SvgNs & "\""
    if n.children.len == 0:
      res.add "/>"
    else:
      res.add ">"
      for c in n.children: writeSvg(c, res, false)
      res.add "</" & name & ">"
  else: discard

proc svgMarkup*(n: FhNode): string =
  ## The `svg` element `n` as a standalone SVG document, names in SVG's
  ## own spelling and the SVG namespace declared.
  writeSvg(n, result, true)

proc svgLabel*(n: FhNode; fallback = "image"): string =
  ## What a fallback card calls an SVG: its `aria-label`, its `<title>`,
  ## else `fallback`.
  let aria = n.attr("aria-label").strip
  if aria.len > 0: return aria
  for c in n.children:
    if c.kind == fhElement and c.tag == "title":
      let t = c.textContent.splitWhitespace.join(" ")
      if t.len > 0: return t
  fallback

proc svgWidthHint*(n: FhNode): int =
  ## The `width` attribute in pixels, at most a million (0 when absent or not a
  ## plain number).
  let w = n.attr("width").strip.replace("px", "")
  let px = try: parseFloat(w) except ValueError: 0.0
  if px != px: 0 else: int(clamp(px, 0.0, 1e6))
