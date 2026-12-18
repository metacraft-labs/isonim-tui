## fasthtml/portable.nim — the portable-subset validator.
##
## The portable subset is the HTML and CSS a client without a browser
## engine can render natively: the feedback kit plus static content, with
## no script of the page's own (the lists below; docs/fasthtml-ask.md
## describes them for authors). Tools that submit questions may carry a
## validator of their own; this one is the reference, and its lists and
## violation kinds are the ones such tools are expected to share, so that a
## page is portable for both or for neither. Violations carry the file
## (relative to the content directory), the line, a kind (`element`,
## `attribute`, `property`, `at-rule`, `selector`, `url`, `parse`) and the
## offending name.

import std/[json, os, strutils, algorithm]
import ./dom, ./css

const
  PortableElements* = [
    "div", "section", "header", "footer", "p", "h1", "h2", "h3", "h4", "h5",
    "h6", "span", "strong", "em", "code", "pre", "blockquote", "ul", "ol",
    "li", "dl", "dt", "dd", "hr", "br", "details", "summary", "figure",
    "figcaption", "table", "thead", "tbody", "tr", "th", "td", "img", "a",
    "form", "label", "fieldset", "legend", "input", "select", "option",
    "textarea", "button"]
  ## The document wrapper a page file needs; not content, so not violations.
  WrapperElements* = ["html", "head", "body", "title", "meta", "link", "style"]
  PortableAttributes* = [
    "name", "value", "type", "min", "max", "step", "checked", "selected",
    "multiple", "placeholder", "required", "data-ah-required", "data-ah-choice", "data-ah-other-for",
    "data-ah-submit", "data-ah-chart", "id", "for", "class", "alt", "src",
    "href", "colspan", "rowspan", "open", "style"]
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
    violations*: seq[Violation]

proc toJson*(v: Violation): JsonNode =
  %*{"file": v.file, "line": v.line, "kind": v.kind, "name": v.name}

proc toJson*(r: PortableReport): JsonNode =
  var vs = newJArray()
  for v in r.violations: vs.add v.toJson
  %*{"portable": r.portable, "violations": vs}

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
  for n in doc.root.descendants:
    if n.kind != fhElement: continue
    let tag = n.tag
    if tag == "script":
      let src = n.attr("src")
      if not (src.len > 0 and isKitRef(src) and not isExternalUrl(src)):
        result.addV(file, n.line, "element", "script")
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
    for (k, v) in n.attrs:
      if k notin PortableAttributes:
        result.addV(file, n.line, "attribute", tag & "[" & k & "]")
      elif k == "style":
        checkDecls(parseDecls(v, n.line), file, result)
      elif k == "src" and tag == "img" and isExternalUrl(v):
        result.addV(file, n.line, "url", v[0 ..< min(120, v.len)])
    if tag == "input":
      let t = n.attr("type", "text").toLowerAscii
      if t notin PortableInputTypes:
        result.addV(file, n.line, "attribute", "input[type=" & n.attr("type") & "]")
    if tag == "button" and not n.hasAttr("data-ah-submit"):
      result.addV(file, n.line, "attribute", "button without data-ah-submit")

proc validateHtml*(source, file: string): seq[Violation] =
  validateDocument(parseHtml(source), file)

proc validatePath*(path: string; skipDirs: openArray[string] = []): PortableReport =
  ## Validate a file, or every `.html`/`.htm` file under a directory (in
  ## sorted order, names relative to it), except under the top-level
  ## subdirectories named in `skipDirs` (a question's `files/` holds
  ## referenced source files, shown as text, never rendered). Raises
  ## `IOError`/`OSError` when `path` cannot be read.
  var vs: seq[Violation] = @[]
  if dirExists(path):
    var files: seq[string] = @[]
    for f in walkDirRec(path, relative = true):
      let top = f.replace('\\', '/').split('/')[0]
      if f.replace('\\', '/').contains('/') and top in skipDirs: continue
      let lower = f.toLowerAscii
      if lower.endsWith(".html") or lower.endsWith(".htm"):
        files.add f
    files.sort()
    for f in files:
      for v in validateHtml(readFile(path / f), f.replace('\\', '/')):
        vs.addV(v.file, v.line, v.kind, v.name)
  elif fileExists(path):
    for v in validateHtml(readFile(path), extractFilename(path)):
      vs.addV(v.file, v.line, v.kind, v.name)
  else:
    raise newException(IOError, "no such file or directory: " & path)
  PortableReport(portable: vs.len == 0, violations: vs)

proc allowlistJson*(): JsonNode =
  ## The machine-readable allowlist (`feedback-portable-subset.json`).
  %*{
    "elements": PortableElements, "wrapperElements": WrapperElements,
    "attributes": PortableAttributes, "inputTypes": PortableInputTypes,
    "cssProperties": PortableCssProperties,
    "displayValues": PortableDisplayValues, "kitFiles": KitFiles,
    "cssVariablePrefix": "--ah-",
    "selectors": "element, .class, #id, descendant and child combinators, comma groups"}
