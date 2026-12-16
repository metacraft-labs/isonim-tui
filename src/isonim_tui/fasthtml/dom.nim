## fasthtml/dom.nim — a small, forgiving HTML parser for FastHTML pages.
##
## FastHTML pages are authored HTML5 (https://html.spec.whatwg.org/), but
## the portable subset this parser exists for is small: structure, text,
## tables, media and form controls. The parser therefore implements the
## parts of the WHATWG tokenizer and tree builder those pages exercise —
## start/end/self-closing tags, quoted and unquoted attributes, comments,
## doctypes, raw-text `<script>`/`<style>`, escapable raw text
## `<textarea>`/`<title>`, character references, void elements and the
## common implied end tags (`p`, `li`, `dt`/`dd`, `option`, table rows and
## cells) — and never raises on malformed input. Every node records the
## 1-based source line it started on, so the portable-subset validator can
## report `file:line`.
##
## Hard bounds keep a hostile page from exhausting memory: `MaxInputBytes`,
## `MaxNodes` and `MaxDepth`. Input beyond them is dropped and recorded in
## `FhDocument.errors`.

import std/strutils
from std/unicode import Rune, `$`

const
  MaxInputBytes* = 4 * 1024 * 1024
  MaxNodes* = 50_000
  MaxDepth* = 96

  VoidElements* = ["area", "base", "br", "col", "embed", "hr", "img",
                   "input", "link", "meta", "source", "track", "wbr"]
  RawTextElements = ["script", "style"]
  EscapableRawTextElements = ["textarea", "title"]

type
  FhNodeKind* = enum
    fhDocument, fhElement, fhText, fhComment

  FhNode* = ref object
    ## One node of the parsed tree. Elements carry a lower-case `tag` and
    ## their attributes in source order (names lower-cased, values with
    ## character references decoded). Text nodes carry decoded `text`.
    kind*: FhNodeKind
    tag*: string
    attrs*: seq[(string, string)]
    children*: seq[FhNode]
    text*: string
    line*: int

  FhParseError* = object
    line*: int
    message*: string

  FhDocument* = object
    root*: FhNode               ## kind `fhDocument`
    errors*: seq[FhParseError]  ## recoverable problems, never fatal
    nodeCount*: int

# ----------------------------------------------------------------------------
# Character references
# ----------------------------------------------------------------------------

const NamedRefs = [
  ("amp", "&"), ("lt", "<"), ("gt", ">"), ("quot", "\""), ("apos", "'"),
  ("nbsp", " "), ("mdash", "—"), ("ndash", "–"), ("hellip", "…"),
  ("rarr", "→"), ("larr", "←"), ("uarr", "↑"), ("darr", "↓"),
  ("times", "×"), ("divide", "÷"), ("copy", "©"), ("reg", "®"),
  ("trade", "™"), ("middot", "·"), ("bull", "•"), ("laquo", "«"),
  ("raquo", "»"), ("lsquo", "‘"), ("rsquo", "’"), ("ldquo", "“"),
  ("rdquo", "”"), ("deg", "°"), ("plusmn", "±"), ("le", "≤"), ("ge", "≥"),
  ("ne", "≠"), ("check", "✓"), ("cross", "✗"), ("euro", "€"),
  ("pound", "£"), ("sect", "\u00A7"), ("para", "¶"), ("hearts", "♥")]

proc decodeEntities*(s: string): string =
  ## Decode the character references in `s`: numeric (`&#65;`, `&#x41;`)
  ## and the named references in `NamedRefs`. An unknown or malformed
  ## reference is kept verbatim, as browsers do for most of them.
  if '&' notin s: return s
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] != '&':
      result.add s[i]
      inc i
      continue
    var j = i + 1
    while j < s.len and j - i <= 32 and s[j] notin {';', '&', '<', ' ', '\n', '\t', '"', '\''}:
      inc j
    let hasSemi = j < s.len and s[j] == ';'
    let body = s[i + 1 ..< j]
    var decoded = ""
    var ok = false
    if body.len > 1 and body[0] == '#':
      try:
        let code =
          if body[1] in {'x', 'X'}: parseHexInt(body[2 .. ^1])
          else: parseInt(body[1 .. ^1])
        if code > 0 and code <= 0x10FFFF and not (code >= 0xD800 and code <= 0xDFFF):
          decoded = $Rune(code)
          ok = true
      except ValueError:
        ok = false
    else:
      for (name, value) in NamedRefs:
        if name == body:
          decoded = value
          ok = true
          break
    if ok:
      result.add decoded
      i = if hasSemi: j + 1 else: j
    else:
      result.add '&'
      inc i

# ----------------------------------------------------------------------------
# Node helpers
# ----------------------------------------------------------------------------

proc attr*(n: FhNode; name: string; default = ""): string =
  ## The value of attribute `name` (lower-case), or `default`.
  if n == nil: return default
  for (k, v) in n.attrs:
    if k == name: return v
  default

proc hasAttr*(n: FhNode; name: string): bool =
  if n == nil: return false
  for (k, _) in n.attrs:
    if k == name: return true
  false

proc classes*(n: FhNode): seq[string] =
  ## The whitespace-separated tokens of the `class` attribute.
  for c in n.attr("class").splitWhitespace():
    result.add c

proc hasClass*(n: FhNode; cls: string): bool =
  cls in n.classes

proc isElement*(n: FhNode; tag: string): bool {.inline.} =
  n != nil and n.kind == fhElement and n.tag == tag

proc textContent*(n: FhNode): string =
  ## Concatenated text of `n` and its descendants (comments excluded).
  if n == nil: return ""
  case n.kind
  of fhText: n.text
  of fhComment: ""
  else:
    var s = ""
    for c in n.children: s.add textContent(c)
    s

iterator descendants*(n: FhNode): FhNode =
  ## Every descendant of `n` in document order (pre-order), `n` excluded.
  var stack: seq[(FhNode, int)] = @[(n, 0)]
  while stack.len > 0:
    let (node, idx) = stack[^1]
    if idx >= node.children.len:
      discard stack.pop()
      continue
    stack[^1][1] = idx + 1
    let child = node.children[idx]
    yield child
    if child.children.len > 0:
      stack.add (child, 0)

proc findFirst*(n: FhNode; tag: string): FhNode =
  for d in n.descendants:
    if d.kind == fhElement and d.tag == tag: return d
  nil

# ----------------------------------------------------------------------------
# Tree construction
# ----------------------------------------------------------------------------

proc impliedEndFor(newTag, openTag: string): bool =
  ## Whether opening `newTag` implicitly closes the open element `openTag`
  ## (a simplified form of the WHATWG "implied end tags" rules).
  case openTag
  of "p":
    newTag in ["address", "article", "aside", "blockquote", "details", "div",
               "dl", "fieldset", "figcaption", "figure", "footer", "form",
               "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "main",
               "nav", "ol", "p", "pre", "section", "table", "ul"]
  of "li": newTag == "li"
  of "dt", "dd": newTag in ["dt", "dd"]
  of "option": newTag in ["option", "optgroup"]
  of "tr": newTag == "tr"
  of "td", "th": newTag in ["td", "th", "tr"]
  of "thead", "tbody", "tfoot": newTag in ["thead", "tbody", "tfoot"]
  else: false

type Builder = object
  doc: FhDocument
  stack: seq[FhNode]
  truncated: bool

proc error(b: var Builder; line: int; msg: string) =
  if b.doc.errors.len < 200:
    b.doc.errors.add FhParseError(line: line, message: msg)

proc append(b: var Builder; n: FhNode): bool =
  ## Append `n` under the current open element; false when a bound is hit.
  if b.doc.nodeCount >= MaxNodes:
    if not b.truncated:
      b.truncated = true
      b.error(n.line, "node limit reached; the rest of the page is dropped")
    return false
  inc b.doc.nodeCount
  b.stack[^1].children.add n
  true

proc addText(b: var Builder; text: string; line: int) =
  if text.len == 0: return
  let top = b.stack[^1]
  if top.children.len > 0 and top.children[^1].kind == fhText:
    top.children[^1].text.add text
    return
  discard b.append(FhNode(kind: fhText, text: text, line: line))

proc openElement(b: var Builder; tag: string; attrs: seq[(string, string)];
                 line: int; selfClosing: bool): FhNode =
  # Implied end tags: close the innermost element(s) the new tag ends.
  while b.stack.len > 1 and impliedEndFor(tag, b.stack[^1].tag):
    discard b.stack.pop()
  let n = FhNode(kind: fhElement, tag: tag, attrs: attrs, line: line)
  if not b.append(n): return nil
  if tag notin VoidElements and not selfClosing:
    if b.stack.len >= MaxDepth:
      b.error(line, "nesting deeper than " & $MaxDepth & "; <" & tag & "> kept flat")
    else:
      b.stack.add n
  n

proc closeElement(b: var Builder; tag: string; line: int) =
  for i in countdown(b.stack.len - 1, 1):
    if b.stack[i].tag == tag:
      b.stack.setLen(i)
      return
  if tag notin VoidElements:
    b.error(line, "stray </" & tag & ">")

# ----------------------------------------------------------------------------
# Tokenizer
# ----------------------------------------------------------------------------

proc isNameChar(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', ':', '.'}

proc findEndTag(src, tag: string; start: int): int =
  ## Index of the first `</tag` at or after `start`, matched
  ## case-insensitively; -1 when there is none.
  var i = src.find("</", start)
  while i >= 0:
    if i + 2 + tag.len <= src.len and
       cmpIgnoreCase(src[i + 2 ..< i + 2 + tag.len], tag) == 0:
      return i
    i = src.find("</", i + 2)
  -1

proc parseHtml*(source: string): FhDocument =
  ## Parse `source` into a tree. Never raises; problems are recorded in
  ## `result.errors`.
  var b = Builder()
  b.doc.root = FhNode(kind: fhDocument, line: 1)
  b.stack = @[b.doc.root]
  var src = source
  if src.len > MaxInputBytes:
    b.error(1, "input larger than " & $MaxInputBytes & " bytes; truncated")
    src.setLen(MaxInputBytes)
  # Strip a UTF-8 byte-order mark.
  var i = if src.startsWith("\xEF\xBB\xBF"): 3 else: 0
  var line = 1
  var textStart = i
  var textLine = 1

  template advanceLines(fromIdx, toIdx: int) =
    for k in fromIdx ..< min(toIdx, src.len):
      if src[k] == '\n': inc line

  proc flushText(b: var Builder; src: string; a, z, ln: int) =
    if z > a:
      b.addText(decodeEntities(src[a ..< z]), ln)

  while i < src.len:
    if src[i] != '<':
      inc i
      continue
    # Candidate markup at i.
    let markupStart = i
    if src.continuesWith("<!--", i):
      flushText(b, src, textStart, i, textLine)
      advanceLines(textStart, i)
      let startLine = line
      var close = src.find("-->", i + 4)
      if close < 0:
        b.error(startLine, "unterminated comment")
        close = src.len
      let body = src[i + 4 ..< min(close, src.len)]
      discard b.append(FhNode(kind: fhComment, text: body, line: startLine))
      advanceLines(i, close + 3)
      i = min(src.len, close + 3)
      textStart = i
      textLine = line
      continue
    if i + 1 < src.len and src[i + 1] in {'!', '?'}:
      # Doctype, CDATA or processing instruction: skipped.
      flushText(b, src, textStart, i, textLine)
      advanceLines(textStart, i)
      var close = src.find('>', i + 2)
      if close < 0: close = src.len - 1
      advanceLines(i, close + 1)
      i = close + 1
      textStart = i
      textLine = line
      continue
    let isEnd = i + 1 < src.len and src[i + 1] == '/'
    let nameStart = i + (if isEnd: 2 else: 1)
    if nameStart >= src.len or src[nameStart] notin {'a'..'z', 'A'..'Z'}:
      inc i               # a literal '<'
      continue
    var j = nameStart
    while j < src.len and isNameChar(src[j]): inc j
    let tag = src[nameStart ..< j].toLowerAscii
    flushText(b, src, textStart, markupStart, textLine)
    advanceLines(textStart, markupStart)
    let tagLine = line
    # Attributes.
    var attrs: seq[(string, string)] = @[]
    var selfClosing = false
    var k = j
    while k < src.len and src[k] != '>':
      let c = src[k]
      if c in Whitespace:
        inc k
        continue
      if c == '/':
        selfClosing = true
        inc k
        continue
      selfClosing = false
      let ns = k
      while k < src.len and src[k] notin Whitespace + {'=', '>', '/'}:
        inc k
      if k == ns:          # a stray '=' where a name should start
        inc k
        continue
      let aname = src[ns ..< k].toLowerAscii
      while k < src.len and src[k] in Whitespace: inc k
      var aval = ""
      if k < src.len and src[k] == '=':
        inc k
        while k < src.len and src[k] in Whitespace: inc k
        if k < src.len and src[k] in {'"', '\''}:
          let q = src[k]
          let e = src.find(q, k + 1)
          let stop = if e < 0: src.len else: e
          aval = src[k + 1 ..< stop]
          k = stop + 1
        else:
          let vs = k
          while k < src.len and src[k] notin Whitespace + {'>'}: inc k
          aval = src[vs ..< k]
      if not isEnd:
        var dup = false
        for (n, _) in attrs:
          if n == aname: dup = true
        if not dup: attrs.add (aname, decodeEntities(aval))
    let tagEnd = min(k, src.len - 1)
    advanceLines(markupStart, tagEnd + 1)
    i = tagEnd + 1
    if k >= src.len:
      b.error(tagLine, "unterminated <" & tag & "> tag")
    if isEnd:
      b.closeElement(tag, tagLine)
      textStart = i
      textLine = line
      continue
    let el = b.openElement(tag, attrs, tagLine, selfClosing)
    if (tag in RawTextElements or tag in EscapableRawTextElements) and
       not selfClosing:
      # Raw text up to the matching end tag, case-insensitively.
      var stop = findEndTag(src, tag, i)
      if stop < 0:
        b.error(tagLine, "unterminated <" & tag & ">")
        stop = src.len
      let bodyLine = line
      var body = src[i ..< stop]
      if tag in EscapableRawTextElements:
        body = decodeEntities(body)
        # A leading newline right after <textarea> is not content.
        if tag == "textarea" and body.startsWith("\n"): body = body[1 .. ^1]
      if el != nil and body.len > 0:
        el.children.add FhNode(kind: fhText, text: body, line: bodyLine)
        inc b.doc.nodeCount
      advanceLines(i, stop)
      i = stop
      var close = src.find('>', stop)
      if close < 0: close = src.len - 1
      advanceLines(stop, close + 1)
      i = close + 1
      b.closeElement(tag, line)
    textStart = i
    textLine = line
  flushText(b, src, textStart, src.len, textLine)
  b.doc

proc body*(doc: FhDocument): FhNode =
  ## The `<body>` element, or the document root when the page has none.
  let found = doc.root.findFirst("body")
  if found != nil: found else: doc.root

proc title*(doc: FhDocument): string =
  let t = doc.root.findFirst("title")
  if t != nil: t.textContent.strip else: ""
