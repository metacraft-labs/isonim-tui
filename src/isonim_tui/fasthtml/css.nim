## fasthtml/css.nim — the slice of CSS a FastHTML page's author styles use.
##
## Two consumers: the portable-subset validator (`portable.nim`), which
## needs every rule, at-rule and declaration with its source line, and the
## terminal layout (`layout.nim`), which honours the few properties that
## change a terminal rendering (`display`, `color`, `font-weight`,
## `font-style`, `text-align`). Selectors are the portable subset's:
## element, `.class`, `#id`, and their descendant and child combinations
## (https://www.w3.org/TR/selectors-3/), grouped with commas.

import std/[strutils]
import ./dom

type
  CssDecl* = object
    name*: string   ## lower-case property name
    value*: string  ## trimmed value, case preserved
    line*: int
    malformed*: bool  ## no colon: not a declaration at all

  CssRule* = object
    selector*: string     ## the raw selector group text
    decls*: seq[CssDecl]
    line*: int

  CssAtRule* = object
    name*: string         ## e.g. "@import"
    line*: int

  CssSheet* = object
    rules*: seq[CssRule]
    atRules*: seq[CssAtRule]

proc stripComments(css: string): string =
  ## Replace `/* … */` with spaces, keeping newlines so lines stay right.
  result = newStringOfCap(css.len)
  var i = 0
  while i < css.len:
    if i + 1 < css.len and css[i] == '/' and css[i + 1] == '*':
      var e = css.find("*/", i + 2)
      if e < 0: e = css.len - 2
      for k in i ..< min(css.len, e + 2):
        result.add(if css[k] == '\n': '\n' else: ' ')
      i = e + 2
    else:
      result.add css[i]
      inc i

proc parseDecls*(text: string; line: int): seq[CssDecl] =
  ## Parse a declaration list (`a: b; c: d`). A declaration without a
  ## colon is kept with an empty value so the validator can report it.
  var ln = line
  for part in text.split(';'):
    let lineOfPart = ln
    ln.inc part.count('\n')
    let d = part.strip
    if d.len == 0: continue
    let colon = d.find(':')
    if colon < 0:
      result.add CssDecl(name: d.toLowerAscii, value: "", line: lineOfPart,
                         malformed: true)
    else:
      var value = d[colon + 1 .. ^1].strip
      if value.endsWith("!important"):
        value = value[0 ..< value.len - "!important".len].strip
      result.add CssDecl(name: d[0 ..< colon].strip.toLowerAscii,
                         value: value, line: lineOfPart)

proc parseStylesheet*(css: string; firstLine = 1): CssSheet =
  ## Parse a style sheet into rules and at-rules. Nested blocks of
  ## at-rules (`@media { … }`) are recorded as the at-rule only; their
  ## inner rules are not applied.
  let src = stripComments(css)
  var i = 0
  var line = firstLine
  while i < src.len:
    let c = src[i]
    if c == '\n':
      inc line
      inc i
    elif c in Whitespace:
      inc i
    elif c == '@':
      var j = i + 1
      while j < src.len and src[j] in {'a'..'z', 'A'..'Z', '-'}: inc j
      result.atRules.add CssAtRule(name: src[i ..< j].toLowerAscii, line: line)
      # Skip to ';' or over a balanced block.
      var depth = 0
      while j < src.len:
        if src[j] == '\n': inc line
        if src[j] == '{': inc depth
        elif src[j] == '}':
          dec depth
          if depth <= 0:
            inc j
            break
        elif src[j] == ';' and depth == 0:
          inc j
          break
        inc j
      i = j
    else:
      let open = src.find('{', i)
      if open < 0: break
      let selText = src[i ..< open]
      # The loop has skipped leading whitespace, so the selector starts here.
      let selLine = line
      var close = src.find('}', open + 1)
      if close < 0: close = src.len
      let body = src[open + 1 ..< close]
      let bodyLine = line + selText.count('\n')
      result.rules.add CssRule(selector: selText.strip,
                               decls: parseDecls(body, bodyLine),
                               line: selLine)
      line = bodyLine + body.count('\n')
      i = close + 1

# ----------------------------------------------------------------------------
# Selector matching (portable subset only)
# ----------------------------------------------------------------------------

type
  SimpleSel = object
    tag: string
    id: string
    classes: seq[string]
  Combinator = enum cDescendant, cChild
  ComplexSel = object
    parts: seq[SimpleSel]
    combinators: seq[Combinator]   ## combinators[i] joins parts[i] and parts[i+1]

proc isPortableSelector*(s: string): bool =
  ## Element, class, id, descendant, child and grouping only — the
  ## character set the portable subset allows.
  if s.strip.len == 0: return false
  for c in s:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '#', '>', ',',
                ' ', '\t', '\n', '\r'}:
      return false
  true

proc parseSimple(tok: string): SimpleSel =
  var i = 0
  var cur = ""
  var mode = 't'
  template flush() =
    case mode
    of 't': result.tag = cur.toLowerAscii
    of '.': (if cur.len > 0: result.classes.add cur)
    of '#': result.id = cur
    else: discard
    cur = ""
  while i < tok.len:
    let c = tok[i]
    if c in {'.', '#'}:
      flush()
      mode = c
    else:
      cur.add c
    inc i
  flush()

proc parseComplex(s: string): ComplexSel =
  let spaced = s.replace(">", " > ")
  var pendingChild = false
  for tok in spaced.splitWhitespace():
    if tok == ">":
      pendingChild = true
      continue
    if result.parts.len > 0:
      result.combinators.add(if pendingChild: cChild else: cDescendant)
    result.parts.add parseSimple(tok)
    pendingChild = false

proc matchesSimple(n: FhNode; s: SimpleSel): bool =
  if n == nil or n.kind != fhElement: return false
  if s.tag.len > 0 and s.tag != "*" and s.tag != n.tag: return false
  if s.id.len > 0 and n.attr("id") != s.id: return false
  if s.classes.len > 0:
    let cls = n.classes
    for c in s.classes:
      if c notin cls: return false
  true

proc matches*(selectorGroup: string; node: FhNode;
              ancestors: openArray[FhNode]): bool =
  ## Whether `node`, with `ancestors` (outermost first), matches any
  ## selector of `selectorGroup`. Selectors outside the portable subset
  ## never match.
  if not isPortableSelector(selectorGroup): return false
  for one in selectorGroup.split(','):
    let cs = parseComplex(one)
    if cs.parts.len == 0: continue
    if not matchesSimple(node, cs.parts[^1]): continue
    # Walk right-to-left through the ancestors.
    var ok = true
    var anc = ancestors.len - 1
    var p = cs.parts.len - 2
    while p >= 0 and ok:
      let comb = cs.combinators[p]
      case comb
      of cChild:
        if anc < 0 or not matchesSimple(ancestors[anc], cs.parts[p]): ok = false
        else: dec anc
      of cDescendant:
        while anc >= 0 and not matchesSimple(ancestors[anc], cs.parts[p]): dec anc
        if anc < 0: ok = false
        else: dec anc
      dec p
    if ok: return true
  false
