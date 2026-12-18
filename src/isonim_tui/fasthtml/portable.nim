## fasthtml/portable.nim — the portable-subset validator.
##
## The portable subset is the HTML and CSS a client without a browser
## engine can render natively: the feedback kit plus static content, media
## (`<audio>`, `<video>`, `<source>` from the content directory or `data:`)
## and the safe SVG subset of `svg.nim`, inline or as `.svg` files (the
## lists below; docs/fasthtml-ask.md describes them for authors). A page
## may carry script of its own, inline or a file of the content directory
## (never a remote URL); such a page is `scripted`: a browser runs it,
## sandboxed and with its proposals confirmed outside the page, while a
## client without a script engine shows the page static. Tools that submit questions may carry a
## validator of their own; this one is the reference, and its lists and
## violation kinds are the ones such tools are expected to share, so that a
## page is portable for both or for neither. Violations carry the file
## (relative to the content directory), the line, a kind (`element`,
## `attribute`, `property`, `at-rule`, `selector`, `url`, `parse`) and the
## offending name.

import std/[json, os, strutils, algorithm, sets]
import ./dom, ./css, ./svg

const
  PortableElements* = [
    "div", "section", "header", "footer", "p", "h1", "h2", "h3", "h4", "h5",
    "h6", "span", "strong", "em", "code", "pre", "blockquote", "ul", "ol",
    "li", "dl", "dt", "dd", "hr", "br", "details", "summary", "figure",
    "figcaption", "table", "thead", "tbody", "tr", "th", "td", "img", "a",
    "form", "label", "fieldset", "legend", "input", "select", "option",
    "textarea", "button", "audio", "video", "source"]
  ## The document wrapper a page file needs; not content, so not violations.
  WrapperElements* = ["html", "head", "body", "title", "meta", "link", "style"]
  PortableAttributes* = [
    "name", "value", "type", "min", "max", "step", "checked", "selected",
    "multiple", "placeholder", "required", "data-ah-required", "data-ah-choice", "data-ah-other-for",
    "data-ah-submit", "data-ah-chart", "id", "for", "class", "alt", "src",
    "href", "colspan", "rowspan", "open", "style"]
  ## The attributes of `<audio>`, `<video>` and `<source>` besides the
  ## portable ones.
  MediaAttributes* = ["controls", "poster", "preload", "muted", "loop", "playsinline",
                      "autoplay", "width", "height", "type", "title"]
  ## The attributes of a page's own `<script>`.
  ScriptAttributes* = ["src", "type", "defer", "async"]
  WrapperAttributes = ["lang", "charset", "rel", "href", "content", "name",
                       "http-equiv", "type"]
  PortableInputTypes* = ["text", "number", "range", "checkbox", "radio",
                         "email", "url", "date"]
  KitFiles* = ["feedback-kit.css", "feedback-client.js"]
  PortableCssProperties* = [
    "display", "flex", "flex-direction", "flex-wrap", "flex-flow",
    "flex-grow", "flex-shrink", "flex-basis", "align-items", "align-content",
    "align-self", "justify-content", "justify-items", "justify-self",
    "place-items", "place-content", "place-self", "order", "grid",
    "grid-template", "grid-template-columns", "grid-template-rows",
    "grid-template-areas", "grid-area", "grid-column", "grid-row",
    "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end",
    "grid-auto-flow", "grid-auto-columns", "grid-auto-rows", "gap", "row-gap",
    "column-gap", "margin", "margin-top", "margin-right", "margin-bottom",
    "margin-left", "padding", "padding-top", "padding-right",
    "padding-bottom", "padding-left", "border", "border-top", "border-right",
    "border-bottom", "border-left", "border-width", "border-style",
    "border-color", "width", "height", "min-width", "min-height", "max-width",
    "max-height", "color", "background-color", "border-radius", "font-size",
    "font-weight", "font-style", "text-align", "line-height"]
  PortableDisplayValues* = ["block", "inline", "flex", "grid", "none"]
  MaxReportedViolations* = 200

type
  Violation* = object
    file*: string
    line*: int
    kind*: string
    name*: string

  PortableReport* = object
    portable*: bool
    scripted*: bool          ## a page runs script of its own (not only the kit's)
    violations*: seq[Violation]

proc toJson*(v: Violation): JsonNode =
  %*{"file": v.file, "line": v.line, "kind": v.kind, "name": v.name}

proc toJson*(r: PortableReport): JsonNode =
  var vs = newJArray()
  for v in r.violations: vs.add v.toJson
  %*{"portable": r.portable, "scripted": r.scripted, "violations": vs}

proc isKitRef*(url: string): bool =
  ## `url` names one of the kit's files (relative or under any path).
  for k in KitFiles:
    if url == k or url.endsWith("/" & k): return true
  false

proc isExternalUrl*(url: string): bool =
  let u = url.strip.toLowerAscii
  u.startsWith("http:") or u.startsWith("https:") or u.startsWith("//") or
    u.startsWith("ftp:") or u.startsWith("javascript:")

proc addV(acc: var seq[Violation]; file: string; line: int; kind, name: string) =
  if acc.len < MaxReportedViolations:
    acc.add Violation(file: file, line: line, kind: kind, name: name)

proc isOwnScript*(n: FhNode): bool =
  ## `n` is a `<script>` of the page's own: inline, or a content-directory
  ## file other than the kit's client.
  n.kind == fhElement and n.tag == "script" and not isKitRef(n.attr("src"))

proc isScripted*(doc: FhDocument): bool =
  ## The page carries script of its own.
  for n in doc.root.descendants:
    if n.isOwnScript: return true
  false

proc addSvgIssues(acc: var seq[Violation]; file: string; issues: seq[SvgIssue]) =
  for i in issues: acc.addV(file, i.line, i.kind, i.name)

proc checkDecls*(decls: seq[CssDecl]; file: string; acc: var seq[Violation]) =
  ## Check declarations against the portable CSS properties and values.
  for d in decls:
    if d.malformed:
      acc.addV(file, d.line, "property", d.name[0 ..< min(60, d.name.len)])
      continue
    if d.name notin PortableCssProperties:
      acc.addV(file, d.line, "property", d.name)
      continue
    let v = d.value.toLowerAscii
    if d.name == "display" and v notin PortableDisplayValues:
      acc.addV(file, d.line, "property", "display: " & v)
    if "url(" in v:
      acc.addV(file, d.line, "property", d.name & ": url()")
    var i = v.find("var(")
    while i >= 0:
      var j = i + 4
      while j < v.len and v[j] in Whitespace: inc j
      var k = j
      while k < v.len and v[k] in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}: inc k
      let token = v[j ..< k]
      if token.startsWith("--") and not token.startsWith("--ah-"):
        acc.addV(file, d.line, "property", "var(" & token & ")")
      i = v.find("var(", k)

proc checkSheet*(sheet: CssSheet; file: string; acc: var seq[Violation]) =
  for a in sheet.atRules:
    acc.addV(file, a.line, "at-rule", a.name)
  for r in sheet.rules:
    if not isPortableSelector(r.selector):
      acc.addV(file, r.line, "selector", r.selector[0 ..< min(80, r.selector.len)])
    checkDecls(r.decls, file, acc)

proc validateDocument*(doc: FhDocument; file: string): seq[Violation] =
  ## The violations of one parsed page.
  for e in doc.errors:
    # Only failures that lose content are portability problems; a stray
    # end tag a browser ignores too is not.
    if e.message.startsWith("node limit") or e.message.startsWith("input larger") or
       e.message.startsWith("nesting deeper"):
      result.addV(file, e.line, "parse", e.message)
  var inSvg = initHashSet[int]()   # the nodes under an `svg`, checked by svg.nim
  for n in doc.root.descendants:
    if n.kind != fhElement: continue
    if cast[int](n) in inSvg: continue   # identity of a ref, stable for the doc's lifetime
    let tag = n.tag
    if tag == "script":
      # The kit's client, a script of the content directory, or inline
      # script; never a remote one (not even one named like the kit).
      let src = n.attr("src")
      if src.len > 0 and (isExternalUrl(src) or src.strip.toLowerAscii.startsWith("data:")):
        result.addV(file, n.line, "element", "script")
      for (k, _) in n.attrs:
        if k notin ScriptAttributes:
          result.addV(file, n.line, "attribute", "script[" & k & "]")
      continue
    if tag == "svg":
      # The safe SVG subset (svg.nim); its children are checked there.
      var issues: seq[SvgIssue] = @[]
      checkSvgNode(n, issues)
      result.addSvgIssues(file, issues)
      for d in n.descendants: inSvg.incl cast[int](d)
      continue
    if tag in WrapperElements:
      if tag == "link":
        let href = n.attr("href")
        if n.attr("rel").toLowerAscii == "stylesheet" and not isKitRef(href):
          result.addV(file, n.line, "element", "link " & href)
      if tag == "style":
        checkSheet(parseStylesheet(n.textContent, n.line), file, result)
      for (k, _) in n.attrs:
        if k notin WrapperAttributes and k notin PortableAttributes:
          result.addV(file, n.line, "attribute", tag & "[" & k & "]")
      continue
    if tag notin PortableElements:
      result.addV(file, n.line, "element", tag)
      continue
    let media = tag in ["audio", "video", "source"]
    for (k, v) in n.attrs:
      if k notin PortableAttributes and not (media and k in MediaAttributes):
        result.addV(file, n.line, "attribute", tag & "[" & k & "]")
      elif k == "style":
        checkDecls(parseDecls(v, n.line), file, result)
      elif k in ["src", "poster"] and tag in ["img", "audio", "video", "source"] and isExternalUrl(v):
        result.addV(file, n.line, "url", v[0 ..< min(120, v.len)])
    if tag == "input":
      let t = n.attr("type", "text").toLowerAscii
      if t notin PortableInputTypes:
        result.addV(file, n.line, "attribute", "input[type=" & n.attr("type") & "]")
    if tag == "button" and not n.hasAttr("data-ah-submit"):
      result.addV(file, n.line, "attribute", "button without data-ah-submit")

proc validateHtml*(source, file: string): seq[Violation] =
  validateDocument(parseHtml(source), file)

proc validateSvgFile*(source, file: string): seq[Violation] =
  ## The violations of a content-directory `.svg` file (the safe subset).
  result.addSvgIssues(file, checkSvgSource(source))

proc validatePath*(path: string; skipDirs: openArray[string] = []): PortableReport =
  ## Validate a file, or every `.html`/`.htm` file under a directory (in
  ## sorted order, names relative to it), except under the top-level
  ## subdirectories named in `skipDirs` (a question's `files/` holds
  ## referenced source files, shown as text, never rendered). Raises
  ## `IOError`/`OSError` when `path` cannot be read.
  var vs: seq[Violation] = @[]
  var scripted = false
  proc check(full, name: string) =
    let src = readFile(full)
    if name.toLowerAscii.endsWith(".svg"):
      for v in validateSvgFile(src, name): vs.addV(v.file, v.line, v.kind, v.name)
    else:
      let doc = parseHtml(src)
      if doc.isScripted: scripted = true
      for v in validateDocument(doc, name): vs.addV(v.file, v.line, v.kind, v.name)
  if dirExists(path):
    var files: seq[string] = @[]
    for f in walkDirRec(path, relative = true):
      let top = f.replace('\\', '/').split('/')[0]
      if f.replace('\\', '/').contains('/') and top in skipDirs: continue
      let lower = f.toLowerAscii
      if lower.endsWith(".html") or lower.endsWith(".htm") or lower.endsWith(".svg"):
        files.add f
    files.sort()
    for f in files:
      check(path / f, f.replace('\\', '/'))
  elif fileExists(path):
    check(path, extractFilename(path))
  else:
    raise newException(IOError, "no such file or directory: " & path)
  PortableReport(portable: vs.len == 0, scripted: scripted, violations: vs)

proc allowlistJson*(): JsonNode =
  ## The machine-readable allowlist (`feedback-portable-subset.json`).
  %*{
    "elements": PortableElements, "wrapperElements": WrapperElements,
    "attributes": PortableAttributes, "inputTypes": PortableInputTypes,
    "mediaAttributes": MediaAttributes, "scriptAttributes": ScriptAttributes,
    "svgElements": SvgElements, "svgAttributes": SvgAttributes,
    "svgForbiddenElements": SvgForbiddenElements,
    "scripts": "inline or a content-directory file; never a remote URL",
    "cssProperties": PortableCssProperties,
    "displayValues": PortableDisplayValues, "kitFiles": KitFiles,
    "cssVariablePrefix": "--ah-",
    "selectors": "element, .class, #id, descendant and child combinators, comma groups"}
