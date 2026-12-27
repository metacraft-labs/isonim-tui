## fasthtml/ask/tags.nim — free-form question tags and the tag / session
## filter (FHA-REQ27).
##
## `request.json` may carry `"tags": ["...", ...]`. `normalizeTags` is the
## one reading of it, shared with whatever writes questions: non-strings
## ignored; ASCII whitespace and Unicode space separators (Zs) trimmed from
## both ends; empty strings dropped; a string that is not well-formed UTF-8
## (RFC 3629: an overlong form, a surrogate or a code point above U+10FFFF),
## that holds a character of Unicode category Cc (U+0000..U+001F, U+007F..U+009F,
## NEL included), Cf (format: bidi marks, embeddings, overrides and isolates,
## zero-width characters, U+FEFF, the soft hyphen, …), Zl (U+2028) or Zp
## (U+2029), or a `#` right after whitespace (`a #b` would read as two tags)
## dropped; a string longer than `MaxTagBytes` cut to its longest prefix of
## whole UTF-8 characters; case-insensitive duplicates dropped (the first
## spelling is kept); at most `MaxTags`. The asking side (`fleet-ask`) and
## agent-harbor's inbox apply the same rules.
##
## A filter is a query string (`parseFilter`): terms split at whitespace
## outside double quotes (`\"` and `\\` escape inside them), each an optional
## prefix — `tag:` or `#`, `session:` or `from:` — and a value, all of which
## must match (`matches`), ignoring case:
##
## - `tag:<v>` / `#<v>`: a tag equals `<v>`;
## - `session:<v>` / `from:<v>`: `<v>` occurs as a whole name (not inside a
##   longer run of letters, digits, `_` and `-`) in a session field;
## - `<v>`: `<v>` occurs anywhere in a tag, a session field or the title.
##
## The browser shell's script (kit/shell.html) implements the same rules;
## `GET /api/questions/filter` answers what this module finds.

import std/[json, sets, strutils]
from std/unicode import nil

const
  MaxTags* = 32
  MaxTagBytes* = 128
  MaxFilterBytes* = 1024
  WordChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}
  FilterSpaces = {' ', '\t', '\n', '\r', '\f', '\v'}

type
  FilterTermKind* = enum
    ftTag = "tag", ftSession = "session", ftAny = "any"

  FilterTerm* = object
    kind*: FilterTermKind
    value*: string        ## as typed (quotes and escapes removed)
    lower: string         ## `value` lower-cased, what is compared

  QuestionFilter* = object
    ## A parsed filter; no terms: no filter (everything matches).
    query*: string
    terms*: seq[FilterTerm]

const CfRanges = [(0x00AD, 0x00AD), (0x0600, 0x0605), (0x061C, 0x061C), (0x06DD, 0x06DD),
                  (0x070F, 0x070F), (0x0890, 0x0891), (0x08E2, 0x08E2), (0x180E, 0x180E),
                  (0x200B, 0x200F), (0x202A, 0x202E), (0x2060, 0x2064), (0x2066, 0x206F),
                  (0xFEFF, 0xFEFF), (0xFFF9, 0xFFFB), (0x110BD, 0x110BD), (0x110CD, 0x110CD),
                  (0x13430, 0x1343F), (0x1BCA0, 0x1BCA3), (0x1D173, 0x1D17A), (0xE0001, 0xE0001),
                  (0xE0020, 0xE007F)]
  ## Unicode general category Cf (format characters), Unicode 16.

proc isFormatChar*(r: int): bool =
  ## Unicode general category Cf: bidi marks, embeddings, overrides and
  ## isolates, zero-width characters, U+FEFF, the soft hyphen, …
  for (a, b) in CfRanges:
    if r >= a and r <= b: return true
  false

proc isControlChar*(r: int): bool {.inline.} =
  ## Cc (C0, DEL, C1 with NEL), Zl (U+2028) or Zp (U+2029).
  r <= 0x1F or (r >= 0x7F and r <= 0x9F) or r == 0x2028 or r == 0x2029

proc isForbidden*(r: int): bool {.inline.} =
  ## Cc, Cf, Zl or Zp: never in a tag, never typed into a filter, never
  ## drawn by a terminal from question metadata.
  r.isControlChar or r.isFormatChar

proc isStrictUtf8*(s: string): bool =
  ## Whether `s` is well-formed UTF-8 (RFC 3629): no overlong form (C0, C1,
  ## E0 80..9F, F0 80..8F), no surrogate (ED A0..BF), nothing above U+10FFFF
  ## (F4 90.., F5..FF), no stray or missing continuation byte. (The
  ## standard library's `validateUtf8` accepts overlongs and surrogates.)
  var i = 0
  let n = s.len
  while i < n:
    let b = ord(s[i])
    if b < 0x80:
      inc i
      continue
    # The sequence length and the allowed range of its second byte.
    let (need, lo, hi) =
      case b
      of 0xC2..0xDF: (1, 0x80, 0xBF)
      of 0xE0: (2, 0xA0, 0xBF)              # no overlong 3-byte form
      of 0xE1..0xEC, 0xEE..0xEF: (2, 0x80, 0xBF)
      of 0xED: (2, 0x80, 0x9F)              # no surrogate U+D800..U+DFFF
      of 0xF0: (3, 0x90, 0xBF)              # no overlong 4-byte form
      of 0xF1..0xF3: (3, 0x80, 0xBF)
      of 0xF4: (3, 0x80, 0x8F)              # nothing above U+10FFFF
      else: return false                    # 80..C1 (stray / overlong), F5..FF
    if i + need >= n: return false            # truncated sequence
    let c1 = ord(s[i + 1])
    if c1 < lo or c1 > hi: return false
    for k in 2 .. need:
      if (ord(s[i + k]) and 0xC0) != 0x80: return false
    i += need + 1
  true

proc safeText*(s: string; control = " "): string =
  ## `s` made safe to draw on a terminal (FHA-REQ27): bytes that are not
  ## well-formed UTF-8 become `?`, each Cc / Zl / Zp character (ESC and the
  ## C1 controls CSI, OSC, … above all) becomes `control`, and Cf characters
  ## (bidi overrides and isolates, zero-width characters) are dropped.
  var src = s
  if not isStrictUtf8(src):
    src = newStringOfCap(s.len)
    for c in s: src.add(if ord(c) >= 0x80: '?' else: c)
  result = newStringOfCap(src.len)
  for r in unicode.runes(src):
    let c = int(r)
    if c.isControlChar: result.add control
    elif c.isFormatChar: discard
    else: result.add unicode.`$`(r)

proc cutUtf8*(s: string; maxBytes: int): string =
  ## The longest prefix of `s` of whole UTF-8 characters within `maxBytes`.
  if s.len <= maxBytes: return s
  var n = maxBytes
  # Back off continuation bytes so the cut never splits a character.
  while n > 0 and (ord(s[n]) and 0xC0) == 0x80: dec n
  s[0 ..< n]

const TagSpaces = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002,
                   0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
                   0x202F, 0x205F, 0x3000]
  ## What is trimmed from a tag's ends, and what counts as whitespace before
  ## a `#`: ASCII whitespace and the space separators (Zs). NEL, U+2028,
  ## U+2029 and U+FEFF are not trimmed: they make the tag invalid.

proc invalidTag(s: string): bool =
  ## A forbidden character, or `#` right after whitespace (in the trimmed
  ## tag, so a leading `#` stays allowed).
  var prevSpace = false
  for r in unicode.runes(s):
    let c = int(r)
    if c.isForbidden: return true
    if c == ord('#') and prevSpace: return true
    prevSpace = c in TagSpaces
  false

proc trimSpaces(s: string): string =
  ## `s` without `TagSpaces` at either end. (`unicode.strip` keeps a
  ## trailing multi-byte space in Nim 2.2.)
  var runes = unicode.toRunes(s)
  var a = 0
  var b = runes.len
  while a < b and int(runes[a]) in TagSpaces: inc a
  while b > a and int(runes[b - 1]) in TagSpaces: dec b
  unicode.`$`(runes[a ..< b])

proc foldCase*(s: string): string =
  ## What tags and filters are compared as: lower case (Unicode).
  unicode.toLower(s)

proc normalizeTags*(j: JsonNode): seq[string] =
  ## The question's tags from `request.json`'s `tags` (module doc). Never
  ## raises: `tags` absent, null or not an array is no tags.
  if j == nil or j.kind != JArray: return
  var seen = initHashSet[string]()
  for e in j:
    if result.len >= MaxTags: break
    if e.kind != JString: continue
    if not isStrictUtf8(e.str): continue
    var t = trimSpaces(e.str)
    if t.len == 0 or t.invalidTag: continue
    if t.len > MaxTagBytes: t = trimSpaces(cutUtf8(t, MaxTagBytes))
    if t.len == 0: continue
    let k = t.foldCase
    if k in seen: continue
    seen.incl k
    result.add t

# ----------------------------------------------------------------------------
# The filter
# ----------------------------------------------------------------------------

proc parseFilter*(query: string): QuestionFilter =
  ## The terms of `query` (module doc). A term whose value is empty is left
  ## out; a quote never closed runs to the end of the query.
  result.query = query
  var i = 0
  let n = query.len
  while i < n:
    while i < n and query[i] in FilterSpaces: inc i
    if i >= n: break
    var text = ""
    var firstQuote = -1        # where in `text` the first quoted part began
    while i < n and query[i] notin FilterSpaces:
      if query[i] == '"':
        if firstQuote < 0: firstQuote = text.len
        inc i
        while i < n and query[i] != '"':
          if query[i] == '\\' and i + 1 < n and query[i + 1] in {'"', '\\'}: inc i
          text.add query[i]
          inc i
        if i < n: inc i          # the closing quote
      else:
        text.add query[i]
        inc i
    # A prefix counts only when it is typed outside quotes.
    let plain = if firstQuote < 0: text else: text[0 ..< firstQuote]
    let lp = plain.toLowerAscii
    var term = FilterTerm(kind: ftAny, value: text)
    for (p, k) in [("tag:", ftTag), ("#", ftTag), ("session:", ftSession), ("from:", ftSession)]:
      if lp.startsWith(p):
        term = FilterTerm(kind: k, value: text[p.len .. ^1])
        break
    if term.value.len == 0: continue
    term.lower = term.value.foldCase
    result.terms.add term

proc active*(f: QuestionFilter): bool {.inline.} = f.terms.len > 0

proc hasWholeName*(hay, needle: string): bool =
  ## `needle` occurs in `hay` not inside a longer run of `WordChars`.
  if needle.len == 0: return false
  var i = hay.find(needle)
  while i >= 0:
    let e = i + needle.len
    let leadOk = needle[0] notin WordChars or i == 0 or hay[i - 1] notin WordChars
    let tailOk = needle[^1] notin WordChars or e >= hay.len or hay[e] notin WordChars
    if leadOk and tailOk: return true
    i = hay.find(needle, i + 1)
  false

proc hasPrefixTerm*(f: QuestionFilter): bool =
  ## Whether a term names what it looks in (`#x`, `tag:x`, `session:x`, …):
  ## such a text can only be a filter, never a question's id.
  for t in f.terms:
    if t.kind != ftAny: return true
  false

proc matches*(f: QuestionFilter; tags, sessionFields: openArray[string]; title = ""): bool =
  ## Whether a question with `title`, `tags` and `sessionFields` (`origin.label`,
  ## `asker`, `manager`, `ah_session_id`, `origin.host`, `origin.window`)
  ## matches every term of `f`. No terms: true.
  var lt, ls: seq[string]
  for t in tags: lt.add t.foldCase
  for s in sessionFields:
    if s.len > 0: ls.add s.foldCase
  let lowTitle = title.foldCase
  for term in f.terms:
    var ok = false
    case term.kind
    of ftTag:
      for t in lt:
        if t == term.lower: ok = true; break
    of ftSession:
      for s in ls:
        if s.hasWholeName(term.lower): ok = true; break
    of ftAny:
      for t in lt:
        if term.lower in t: ok = true; break
      if not ok:
        for s in ls:
          if term.lower in s: ok = true; break
      if not ok: ok = term.lower in lowTitle
    if not ok: return false
  true

proc quoteFilterValue*(v: string): string =
  ## `v` as a filter value: bare when it holds no whitespace, quote or
  ## backslash, else quoted with `\"` and `\\` escaped.
  var needs = v.len == 0
  for c in v:
    if c in FilterSpaces or c in {'"', '\\'}: needs = true
  if not needs: return v
  result = "\""
  for c in v:
    if c in {'"', '\\'}: result.add '\\'
    result.add c
  result.add '"'

proc tagFilter*(tag: string): string = "tag:" & quoteFilterValue(tag)
  ## The filter a tag pill sets.

proc sessionFilter*(key: string): string = "session:" & quoteFilterValue(key)
  ## The filter the session pill sets.

proc termsJson*(f: QuestionFilter): JsonNode =
  result = newJArray()
  for t in f.terms: result.add %*{"kind": $t.kind, "value": t.value}
