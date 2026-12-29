## fasthtml/ask/store.nim — the on-disk protocol of FastHTML Ask.
##
## Layout of a state directory (shared with whatever submits questions):
##
## ```
## queue/<id>/request.json   the question's metadata (read-only here)
## queue/<id>/index.html     its page, with optional assets/ and data/
## withdrawn/<id>/           a question withdrawn by its asker
## answers/<id>.json         the answer, written atomically by this app
## events.jsonl              append-only log, one JSON object per line
## session-priorities.json   live session priority overrides (both sides)
## ```
##
## A question is pending while `queue/<id>/request.json` exists and
## `answers/<id>.json` does not. This module never moves or deletes
## anything in `queue/` or `withdrawn/`.
##
## The answer file is written to a temporary name, flushed to disk with
## `fsync`, and linked into place with `link(2)`, which fails when the
## target exists — so an answer is never overwritten, even by a second
## instance of the app (POSIX `link`:
## https://pubs.opengroup.org/onlinepubs/9799919799/functions/link.html).
## Events are appended with `O_APPEND` and one `write(2)` per line, so
## concurrent writers never interleave inside a line.

import std/[json, os, posix, strutils, times, algorithm, options, tables]
from std/unicode import runes, `$`
import ./tags

const
  IdChars = {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}
  MaxIdLen = 128
  MaxRequestBytes* = 1024 * 1024
  QuestionTypes* = ["custom_form", "options", "question", "confirmation",
                    "information"]

type
  StoreError* = object of CatchableError

  RefKind* = enum rkFile = "file", rkDiff = "diff"

  Priority* = enum
    ## A session's priority, one of four levels.
    ## The ordinal is the rank: higher sorts first.
    prLow = "low", prNormal = "normal", prHigh = "high", prUrgent = "urgent"

  ReferencedFile* = object
    ## One entry of `referenced_files`: a file the question mentions,
    ## packaged by the asker under `queue/<id>/files/`. The file holds the
    ## content from its first line; `lines` (and a link's `#L<a>-L<b>`) is
    ## the range to show highlighted, in that file's own numbering.
    id*: string           ## unique within the question
    label*: string        ## what the drawer lists, e.g. a repository path
    origin*: string       ## where the asker took it from (free text)
    rev*: string          ## optional revision
    lineStart*, lineEnd*: int  ## 0 when absent
    kind*: RefKind
    src*: string          ## `files/<name>`, relative to the question's directory
    size*: int            ## as declared; -1 when absent
    truncated*: bool

  Request* = object
    ## A question's `request.json`. `raw` keeps every field, known or not.
    id*: string
    createdAt*: string
    title*: string
    qtype*: string
    htmlEntry*: string
    prompt*: string
    asker*: string
    manager*: string
    ahSessionId*: string
    revision*: int        ## `revision`, default 1; the asker bumps it on an edit
    updatedAt*: string
    referencedFiles*: seq[ReferencedFile]
    refRejected*: seq[(string, string)]  ## (entry id or index, reason)
    sessionPriority*: Priority  ## `session_priority`, `prNormal` when absent or invalid
    hasSessionPriority*: bool   ## `session_priority` was present and valid
    priorityBoost*: bool        ## `priority_boost` (`true` or `1`)
    boostReason*: string        ## `boost_reason`, trimmed, at most 160 characters
    priorityProblems*: seq[string]  ## invalid priority fields, ignored
    nativeBlocking*: bool       ## `session_priority: "blocking"` with a `native_question`
                                ## object: a live native question (FHA-AREQ20)
    nativeSource*: string       ## `native_question.source` ("ah", "tmux", "ah+tmux")
    nativeTool*: string         ## `native_question.tool_name`
    submittedFrom*: string      ## `submitted_from`: the host the question was submitted from
    nativeHost*: string         ## `native_question.host` (any native question, blocking or not)
    nativeWindow*: string       ## `native_question.window`
    nativePaneId*: string       ## `native_question.pane_id`
    tags*: seq[string]          ## `tags`, normalized (`tags.normalizeTags`, FHA-REQ27)
    raw*: JsonNode

  QuestionDir* = object
    id*: string
    dir*: string          ## absolute path of queue/<id>
    request*: Request
    requestStamp*: string ## `statStamp` of request.json taken before it was read

  ScanResult* = object
    pending*: seq[QuestionDir]  ## sorted by createdAt, then id
    invalid*: seq[(string, string)]  ## (entry name, reason)

  Store* = object
    root*: string

proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}
proc c_rename(a, b: cstring): cint {.importc: "rename", header: "<stdio.h>".}
var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  ## POSIX 2008; Linux and macOS both define it.

proc realPath*(p: string): string =
  ## `realpath(3)`: the canonical path with every symlink resolved; "" when
  ## it does not exist or cannot be resolved.
  let r = posix.realpath(p.cstring, nil)
  if r == nil: return ""
  result = $r
  c_free(r)

proc containedFile*(base, rel: string): Option[string] =
  ## `base/rel` when `rel` is a relative path without `.`/`..` segments that
  ## names a regular file inside `base` after every symlink is resolved
  ## (a symlink that leads out of `base` is refused).
  if rel.len == 0 or rel.startsWith("/") or '\0' in rel or '\\' in rel: return
  for part in rel.split('/'):
    if part in ["..", "."]: return
  let full = base / rel
  if not fileExists(full): return
  let realBase = realPath(base)
  let realFull = realPath(full)
  if realBase.len == 0 or realFull.len == 0 or
     not realFull.startsWith(realBase & "/"): return
  some(full)

proc isValidEntry*(entry: string): bool =
  ## `html_entry`: a relative `.html`/`.htm` path inside the question's
  ## directory. Other extensions are refused because the portable-subset
  ## validator reads only HTML files: a page it never read must not be
  ## served as portable. `files/` is refused too: it holds referenced
  ## files, which are served as plain text and skipped by the validator.
  let lower = entry.toLowerAscii
  entry.len > 0 and not entry.startsWith("/") and '\\' notin entry and
    entry.split('/')[0] != "files" and
    ".." notin entry.split('/') and (lower.endsWith(".html") or lower.endsWith(".htm"))

proc isValidId*(id: string): bool =
  ## The question-id pattern `[A-Za-z0-9._-]{1,128}`, without `.`/`..`.
  if id.len == 0 or id.len > MaxIdLen or id == "." or id == "..": return false
  for c in id:
    if c notin IdChars: return false
  true

proc initStore*(root: string): Store =
  ## A store over `root`, creating `queue/` and `answers/` when missing.
  result = Store(root: absolutePath(root))
  createDir(result.root / "queue")
  createDir(result.root / "answers")

proc queueDir*(s: Store): string = s.root / "queue"
proc answersDir*(s: Store): string = s.root / "answers"
proc withdrawnDir*(s: Store): string = s.root / "withdrawn"
proc eventsPath*(s: Store): string = s.root / "events.jsonl"
proc answerPath*(s: Store; id: string): string = s.answersDir / (id & ".json")
proc questionDir*(s: Store; id: string): string = s.queueDir / id

proc statStamp*(path: string): string =
  ## Size and modification time (ns) of `path`; "-" when it does not exist.
  ## Two stamps differ when the file was rewritten in between.
  try:
    let info = getFileInfo(path, followSymlink = true)
    $info.size & "@" & $info.lastWriteTime.toUnix & "." & $info.lastWriteTime.nanosecond
  except OSError:
    "-"

proc isAnswered*(s: Store; id: string): bool = fileExists(s.answerPath(id))
proc isWithdrawn*(s: Store; id: string): bool = dirExists(s.withdrawnDir / id)

proc str(j: JsonNode; key: string): string =
  if j.kind == JObject and j.hasKey(key) and j[key].kind == JString: j[key].str
  else: ""

const MaxReferencedFiles* = 200

proc isSafeFileName(name: string): bool =
  ## One path segment of `files/`: no separators, no `.`/`..`, no NUL or
  ## control characters, no leading dot (hidden and temporary files).
  if name.len == 0 or name.len > 255 or name[0] == '.': return false
  for c in name:
    if c in {'/', '\\', '\0'} or ord(c) < 0x20 or ord(c) == 0x7f: return false
  true

proc isValidRefSrc*(src: string): bool =
  ## `src` of a referenced file: `files/<name>` with `<name>` one safe path
  ## segment (`isSafeFileName`), so it can only name a direct child of the
  ## question's `files/` directory.
  src.startsWith("files/") and isSafeFileName(src["files/".len .. ^1])

proc parseReferencedFiles*(j: JsonNode; rejected: var seq[(string, string)]): seq[ReferencedFile] =
  ## The valid entries of a `referenced_files` array. An entry that is not
  ## an object, lacks `id`/`src`, has a `src` outside `files/`, an unknown
  ## `kind`, a malformed `lines` or a duplicate `id` is left out and named
  ## in `rejected`; the question itself stays answerable.
  if j == nil or j.kind == JNull: return
  if j.kind != JArray:
    rejected.add ("referenced_files", "is not an array")
    return
  var seen: seq[string] = @[]
  for i, e in j.elems:
    let where = "#" & $i
    if result.len >= MaxReferencedFiles:
      rejected.add (where, "more than " & $MaxReferencedFiles & " referenced files")
      continue
    if e.kind != JObject:
      rejected.add (where, "is not an object")
      continue
    var f = ReferencedFile(id: e.str("id"), label: e.str("label"), origin: e.str("origin"),
                           rev: e.str("rev"), src: e.str("src"), size: -1)
    let name = if f.id.len > 0: f.id else: where
    if f.id.len == 0 or not isValidId(f.id):
      rejected.add (name, "id must match [A-Za-z0-9._-]{1,128}")
      continue
    if f.id in seen:
      rejected.add (name, "duplicate id")
      continue
    if not isValidRefSrc(f.src):
      rejected.add (name, "src must be files/<name> inside the question's files/ directory")
      continue
    case e.str("kind")
    of "", "file": f.kind = rkFile
    of "diff": f.kind = rkDiff
    else:
      rejected.add (name, "kind must be file or diff")
      continue
    if e.hasKey("lines") and e["lines"].kind != JNull:
      let l = e["lines"]
      if l.kind != JArray or l.len != 2 or l[0].kind != JInt or l[1].kind != JInt or
         l[0].num < 1 or l[1].num < l[0].num:
        rejected.add (name, "lines must be [start, end] with 1 <= start <= end")
        continue
      f.lineStart = int(l[0].num)
      f.lineEnd = int(l[1].num)
    if e.hasKey("size") and e["size"].kind == JInt and e["size"].num >= 0:
      f.size = int(e["size"].num)
    if e.hasKey("truncated") and e["truncated"].kind == JBool:
      f.truncated = e["truncated"].bval
    if f.label.len == 0: f.label = f.src["files/".len .. ^1]
    seen.add f.id
    result.add f

proc refFileJson*(f: ReferencedFile): JsonNode =
  ## The entry as `request.json` spells it (absent optional fields left out).
  result = %*{"id": f.id, "label": f.label, "origin": f.origin, "kind": $f.kind,
              "src": f.src, "truncated": f.truncated}
  if f.rev.len > 0: result["rev"] = %f.rev
  if f.lineStart > 0: result["lines"] = %*[f.lineStart, f.lineEnd]
  if f.size >= 0: result["size"] = %f.size

const MaxBoostReasonChars* = 160

proc parsePriority*(s: string): Option[Priority] =
  ## `"urgent" | "high" | "normal" | "low"` (exactly, lower case).
  case s
  of "urgent": some(prUrgent)
  of "high": some(prHigh)
  of "normal": some(prNormal)
  of "low": some(prLow)
  else: none(Priority)

proc clipChars(s: string; n: int): string =
  ## The first `n` UTF-8 characters of `s`.
  var count = 0
  var i = 0
  while i < s.len:
    if count == n: return s[0 ..< i]
    let c = ord(s[i])
    i += (if c < 0x80: 1 elif c < 0xE0: 2 elif c < 0xF0: 3 else: 4)
    inc count
  s

proc parsePriorityFields*(j: JsonNode; r: var Request) =
  ## `session_priority`, `priority_boost` and `boost_reason` (all optional).
  ## An invalid value is ignored (the default applies) and named in
  ## `priorityProblems`; it never makes the question unloadable.
  r.sessionPriority = prNormal
  if j.hasKey("session_priority") and j["session_priority"].kind != JNull:
    let v = j["session_priority"]
    let p = if v.kind == JString: parsePriority(v.str) else: none(Priority)
    if p.isSome:
      r.sessionPriority = p.get
      r.hasSessionPriority = true
    elif v.kind == JString and v.str == "blocking":
      # The blocking layer (FHA-AREQ20) is a question's, not a session's:
      # only a live native question the asking side found carries it.
      let nq = j{"native_question"}
      if nq != nil and nq.kind == JObject:
        r.nativeBlocking = true
        r.nativeSource = nq{"source"}.getStr
        r.nativeTool = nq{"tool_name"}.getStr
      else:
        r.priorityProblems.add "session_priority \"blocking\" is reserved for live native questions (no native_question)"
    else:
      r.priorityProblems.add "session_priority " & $v & " is not urgent, high, normal or low"
  if j.hasKey("priority_boost") and j["priority_boost"].kind != JNull:
    let v = j["priority_boost"]
    if v.kind == JBool: r.priorityBoost = v.bval
    elif v.kind == JInt and v.num in [0'i64, 1]: r.priorityBoost = v.num == 1
    else: r.priorityProblems.add "priority_boost " & $v & " is not a boolean"
  if j.hasKey("boost_reason") and j["boost_reason"].kind != JNull:
    let v = j["boost_reason"]
    if v.kind == JString: r.boostReason = clipChars(v.str.strip, MaxBoostReasonChars).strip
    else: r.priorityProblems.add "boost_reason is not a string"

# ----------------------------------------------------------------------------
# The originating session (FHA-AREQ25)
# ----------------------------------------------------------------------------
#
# Every surface names the session a question comes from with one label and
# one tooltip text, computed here from `request.json` so the browser, the
# terminal and the client pane can never disagree.

const
  OriginWordChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}
  ShortSessionIdLen* = 8

proc originField*(s: string): string =
  ## A metadata value as a surface may show it: control characters (C0,
  ## DEL and the C1 controls, which could drive a terminal; U+2028 and
  ## U+2029) become spaces, format characters (bidi overrides, zero-width
  ## characters) are dropped, bytes that are not UTF-8 become `?`, then the
  ## ends are trimmed (`tags.safeText`).
  safeText(s).strip

proc fieldText(j: JsonNode; key: string): string =
  ## A string (or an integer, as some tools write pane ids) field; "" else.
  if j == nil or j.kind != JObject or not j.hasKey(key): return ""
  let v = j[key]
  case v.kind
  of JString: originField(v.str)
  of JInt: $v.num
  else: ""

proc parseOriginFields*(j: JsonNode; r: var Request) =
  ## `submitted_from` and `native_question.{host, window, pane_id}`; absent,
  ## null or not a string, each is "".
  r.submittedFrom = fieldText(j, "submitted_from")
  let nq = j{"native_question"}
  r.nativeHost = fieldText(nq, "host")
  r.nativeWindow = fieldText(nq, "window")
  r.nativePaneId = fieldText(nq, "pane_id")

proc hasToken*(hay, needle: string): bool =
  ## `needle` occurs in `hay` as a whole name: not inside a longer word
  ## (`%1` is not in `w (%12)`, `:mgr` is not in `h:mgr-2`).
  if needle.len == 0: return false
  var i = hay.find(needle)
  while i >= 0:
    let e = i + needle.len
    let leadOk = needle[0] notin OriginWordChars or i == 0 or hay[i - 1] notin OriginWordChars
    let tailOk = needle[^1] notin OriginWordChars or e >= hay.len or hay[e] notin OriginWordChars
    if leadOk and tailOk: return true
    i = hay.find(needle, i + 1)
  false

proc shortSessionId*(id: string): string =
  ## The first eight characters of an `ah_session_id`.
  var n = 0
  for ch in id.runes:
    if n == ShortSessionIdLen: break
    result.add $ch
    inc n

proc nativeWhere(r: Request): string =
  ## `native_question`'s `host:window` (or whichever is set).
  let host = originField(r.nativeHost)
  let win = originField(r.nativeWindow)
  if host.len > 0 and win.len > 0: host & ":" & win else: host & win

proc originLabel*(r: Request): string =
  ## The originating session in a few words (FHA-AREQ25), first that applies:
  ## 1. `asker`, plus ` (<pane_id>)` when `native_question.pane_id` is set and
  ##    not already in it, plus ` · via <manager>` when `manager` is set, is
  ##    not the asker itself and is not already in it as `@<manager>` or
  ##    `:<manager>`;
  ## 2. `native_question.host:window` (either alone when only one is set),
  ##    plus ` (<pane_id>)`;
  ## 3. `submitted_from · <first 8 of ah_session_id>`, or `session <8>` alone;
  ## 4. `manager`; 5. `submitted_from`; 6. "" (nothing to show).
  let asker = originField(r.asker)
  let manager = originField(r.manager)
  let sid = originField(r.ahSessionId)
  let sub = originField(r.submittedFrom)
  let pane = originField(r.nativePaneId)
  let where = r.nativeWhere
  if asker.len > 0:
    result = asker
    if pane.len > 0 and not asker.hasToken(pane):
      result.add " (" & pane & ")"
    if manager.len > 0 and manager != asker and not asker.hasToken("@" & manager) and
       not asker.hasToken(":" & manager):
      result.add " · via " & manager
  elif where.len > 0:
    result = where
    if pane.len > 0: result.add " (" & pane & ")"
  elif sid.len > 0:
    result = (if sub.len > 0: sub & " · " else: "session ") & shortSessionId(sid)
  elif manager.len > 0:
    result = manager
  else:
    result = sub

proc originDetail*(r: Request): string =
  ## Every origin field that is set, in full, for a tooltip: `From: <asker>`
  ## (else the native `host:window`), `Pane`, `Manager`, `Session` (the whole
  ## `ah_session_id`) and `Host` (`submitted_from`, when it says something the
  ## others do not), joined with ` · `. "" when none is set.
  let asker = originField(r.asker)
  let src = if asker.len > 0: asker else: r.nativeWhere
  let manager = originField(r.manager)
  let sid = originField(r.ahSessionId)
  let sub = originField(r.submittedFrom)
  let pane = originField(r.nativePaneId)
  var parts: seq[string] = @[]
  if src.len > 0: parts.add "From: " & src
  if pane.len > 0: parts.add "Pane: " & pane
  if manager.len > 0: parts.add "Manager: " & manager
  if sid.len > 0: parts.add "Session: " & sid
  if sub.len > 0 and sub != src and sub != originField(r.nativeHost) and
     not src.startsWith(sub & ":"):
    parts.add "Host: " & sub
  parts.join(" · ")

proc originJson*(r: Request): JsonNode =
  ## The `origin` object of the surfaces' JSON (spec §5.2).
  %*{"label": r.originLabel, "detail": r.originDetail,
     "asker": originField(r.asker), "manager": originField(r.manager),
     "ah_session_id": originField(r.ahSessionId),
     "host": originField(r.nativeHost), "window": originField(r.nativeWindow),
     "pane_id": originField(r.nativePaneId), "submitted_from": originField(r.submittedFrom)}

proc addOrigin*(j: JsonNode; r: Request) =
  ## `asker`, `manager`, `ah_session_id` and `origin` on a question's JSON:
  ## the same four fields wherever a surface reads a question (FHA-AREQ25),
  ## and its `tags` (FHA-REQ27).
  j["asker"] = %r.asker
  j["manager"] = %r.manager
  j["ah_session_id"] = %r.ahSessionId
  j["origin"] = r.originJson
  j["tags"] = %r.tags

proc sessionFields*(r: Request): seq[string] =
  ## What a `session:` filter term looks in (FHA-REQ27, `tags.matches`):
  ## `origin.label`, `asker`, `manager`, `ah_session_id`, `origin.host`,
  ## `origin.window`.
  @[r.originLabel, originField(r.asker), originField(r.manager), originField(r.ahSessionId),
    originField(r.nativeHost), originField(r.nativeWindow)]

proc filterMatches*(f: QuestionFilter; r: Request): bool =
  ## Whether the question of `r` matches `f` (no terms: every question).
  not f.active or f.matches(r.tags, r.sessionFields, r.title)

proc sessionKey*(r: Request): string =
  ## The session a session pill filters on: `asker`, else `ah_session_id`,
  ## else `origin.label`.
  let a = originField(r.asker)
  if a.len > 0: return a
  let sid = originField(r.ahSessionId)
  if sid.len > 0: return sid
  r.originLabel

proc parseRequest*(text, dirName: string): Request =
  ## Parse and check a `request.json`. Raises `StoreError` naming the
  ## problem.
  # Built in a local: an exception that leaves a proc does not destroy what
  # `result` holds, and a caller that passes the call on as an argument leaks
  # it. Every refused queue entry is parsed again on each scan.
  var r: Request
  var j: JsonNode
  try:
    j = parseJson(text)
  except CatchableError as e:
    raise newException(StoreError, "request.json is not JSON: " & e.msg)
  if j.kind != JObject:
    raise newException(StoreError, "request.json is not an object")
  r.raw = j
  r.id = j.str("id")
  if r.id.len == 0: r.id = dirName
  if r.id != dirName:
    raise newException(StoreError, "id " & r.id & " differs from its directory")
  if not isValidId(r.id):
    raise newException(StoreError, "invalid id")
  r.createdAt = j.str("created_at")
  r.title = j.str("title")
  r.qtype = j.str("type")
  if r.qtype.len == 0: r.qtype = "custom_form"
  if r.qtype notin QuestionTypes:
    raise newException(StoreError, "unknown type " & r.qtype)
  r.htmlEntry = j.str("html_entry")
  if r.htmlEntry.len == 0: r.htmlEntry = "index.html"
  if not isValidEntry(r.htmlEntry):
    raise newException(StoreError, "html_entry must be a relative .html file: " & r.htmlEntry)
  r.prompt = j.str("prompt")
  r.asker = j.str("asker")
  r.manager = j.str("manager")
  r.ahSessionId = j.str("ah_session_id")
  parseOriginFields(j, r)
  r.tags = normalizeTags(j.getOrDefault("tags"))
  r.revision = 1
  if j.hasKey("revision") and j["revision"].kind == JInt: r.revision = int(j["revision"].num)
  r.updatedAt = j.str("updated_at")
  r.referencedFiles = parseReferencedFiles(j.getOrDefault("referenced_files"), r.refRejected)
  parsePriorityFields(j, r)
  if r.title.len == 0: r.title = r.id
  r

proc resolvedDir*(s: Store): string = s.root / "resolved"
proc triageDir*(s: Store): string = s.root / "triage"

const QuestionLocations* = ["queue", "resolved", "withdrawn", "triage"]
  ## Where a question's directory can be, in lookup order: the operator's
  ## queue (pending, or answered by this app, which never moves it), the
  ## asking side's `resolved/` (a triage question its manager answered),
  ## `withdrawn/` and the manager's `triage/` (never listed by the app).

proc locateQuestion*(s: Store; id: string): tuple[location, dir: string] =
  ## The first of `QuestionLocations` whose `<location>/<id>/request.json`
  ## exists; ("", "") when none does or `id` is not a question id.
  if not isValidId(id): return
  for sub in QuestionLocations:
    let d = s.root / sub / id
    if fileExists(d / "request.json"): return (sub, d)

proc loadQuestionAt*(s: Store; id, dir: string): QuestionDir =
  ## Load the question directory `dir` (any of `QuestionLocations`) of
  ## `id`. Raises `StoreError` when it is not a valid question.
  if not isValidId(id):
    raise newException(StoreError, "invalid id")
  let reqPath = dir / "request.json"
  if not fileExists(reqPath):
    raise newException(StoreError, "no request.json")
  if getFileSize(reqPath) > MaxRequestBytes:
    raise newException(StoreError, "request.json larger than 1 MiB")
  # Stamped before the read: an edit racing the read changes the file after
  # the stamp, so the next scan sees a different stamp and reloads.
  let stamp = statStamp(reqPath)
  let text =
    try: readFile(reqPath)
    except IOError as e: raise newException(StoreError, "unreadable request.json: " & e.msg)
  # Parsed first: raising inside the constructor would leak the `id` and `dir`
  # that it has already copied.
  let request = parseRequest(text, id)
  QuestionDir(id: id, dir: dir, request: request, requestStamp: stamp)

proc loadQuestion*(s: Store; id: string): QuestionDir =
  ## Load `queue/<id>`. Raises `StoreError` when it is not a valid question.
  s.loadQuestionAt(id, s.questionDir(id))

proc scan*(s: Store; known: proc(id: string): bool = nil): ScanResult =
  ## The pending questions, ordered by `created_at` then id, and the queue
  ## entries that could not be loaded. An id for which `known` answers true
  ## is listed with only its `id` filled (its request.json is not read
  ## again: the caller has it).
  if not dirExists(s.queueDir): return
  for kind, path in walkDir(s.queueDir):
    if kind notin {pcDir, pcLinkToDir}: continue
    let name = extractFilename(path)
    if name.startsWith("."): continue           # in-progress writes
    if not isValidId(name):
      result.invalid.add (name, "invalid id")
      continue
    if s.isAnswered(name) or s.isWithdrawn(name): continue
    if known != nil and known(name):
      result.pending.add QuestionDir(id: name, dir: s.questionDir(name))
      continue
    try:
      result.pending.add s.loadQuestion(name)
    except StoreError as e:
      result.invalid.add (name, e.msg)
  result.pending.sort(proc(a, b: QuestionDir): int =
    result = cmp(a.request.createdAt, b.request.createdAt)
    if result == 0: result = cmp(a.id, b.id))

# ----------------------------------------------------------------------------
# Writing
# ----------------------------------------------------------------------------

proc rfc3339Utc*(t: times.Time): string =
  t.utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

proc fsyncPath(path: string; directory: bool) =
  let fd = posix.open(path.cstring, if directory: O_RDONLY else: O_WRONLY)
  if fd < 0: return
  discard fsync(fd)
  discard posix.close(fd)

proc writeAll(fd: cint; data: string) =
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n < 0:
      if errno == EINTR: continue
      raise newException(StoreError, "write failed: " & $strerror(errno))
    off += n

proc writeAnswerAtomically*(s: Store; id: string; answer: JsonNode): bool =
  ## Write `answers/<id>.json` atomically. Returns false, writing nothing,
  ## when an answer already exists. Raises `StoreError` on I/O failure.
  if not isValidId(id): raise newException(StoreError, "invalid id")
  createDir(s.answersDir)
  let target = s.answerPath(id)
  let tmp = s.answersDir / ("." & id & ".json.tmp-" & $getCurrentProcessId())
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC, 0o644)
  if fd < 0:
    raise newException(StoreError, "cannot create " & tmp & ": " & $strerror(errno))
  try:
    writeAll(fd, pretty(answer) & "\n")
    if fsync(fd) != 0:
      raise newException(StoreError, "fsync failed: " & $strerror(errno))
  finally:
    discard posix.close(fd)
  # link(2) refuses an existing target: no answer is ever overwritten.
  if posix.link(tmp.cstring, target.cstring) != 0:
    let err = errno
    discard posix.unlink(tmp.cstring)
    if err == EEXIST: return false
    raise newException(StoreError, "cannot link " & target & ": " & $strerror(err))
  discard posix.unlink(tmp.cstring)
  fsyncPath(s.answersDir, directory = true)
  true

proc appendEvent*(s: Store; event: JsonNode) =
  ## Append one event line to `events.jsonl` (one `write(2)` with
  ## `O_APPEND`). Raises `StoreError` on failure.
  let line = $event & "\n"
  let path = s.eventsPath
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC, 0o644)
  if fd < 0:
    raise newException(StoreError, "cannot open " & path & ": " & $strerror(errno))
  try:
    writeAll(fd, line)
  finally:
    discard posix.close(fd)

proc makeEvent*(event: string; req: Request; answerPath = "";
                detail = ""; ts: times.Time = getTime()): JsonNode =
  ## An `events.jsonl` record with the protocol's fields, absent ones `""`.
  %*{"ts": rfc3339Utc(ts), "event": event, "id": req.id,
     "asker": req.asker, "manager": req.manager,
     "ah_session_id": req.ahSessionId, "answer_path": answerPath,
     "detail": detail}

const MaxEventsTailBytes* = 8 * 1024 * 1024
  ## How much of the end of `events.jsonl` a lookup reads.

proc questionEvents*(s: Store; id: string; maxBytes = MaxEventsTailBytes): seq[JsonNode] =
  ## The `events.jsonl` records about `id`, oldest first, read from the last
  ## `maxBytes` of the log (it only grows; a question's own events are near
  ## its end). Lines that are not JSON objects are skipped. Missing or
  ## unreadable log → empty.
  if not isValidId(id): return
  let path = s.eventsPath
  var f: File
  if not open(f, path, fmRead): return
  defer: f.close()
  var text = ""
  try:
    let size = f.getFileSize
    let start = max(0'i64, size - maxBytes.int64)
    f.setFilePos(start)
    text = f.readAll()
    if start > 0:
      let nl = text.find('\n')
      text = if nl < 0: "" else: text[nl + 1 .. ^1]
  except IOError, OSError:
    return
  let needle = "\"" & id & "\""
  for line in text.splitLines():
    if needle notin line: continue
    try:
      let j = parseJson(line)
      if j.kind == JObject and j.hasKey("id") and j["id"].kind == JString and j["id"].str == id:
        result.add j
    except CatchableError: discard

proc readAnswer*(s: Store; id: string): Option[JsonNode] =
  if not s.isAnswered(id): return none(JsonNode)
  try: some(parseFile(s.answerPath(id)))
  except CatchableError: none(JsonNode)

# ----------------------------------------------------------------------------
# Messages about a question (`queue/<id>/comments.jsonl`)
# ----------------------------------------------------------------------------
#
# The operator can message the asker without answering: the line goes to
# the question's own `comments.jsonl` (the asker appends its replies there
# too, with `"author": "agent"`), and the question stays pending. Lines are
# appended like events: `O_APPEND`, one `write(2)` each.

const
  MaxCommentBytes* = 64 * 1024
  MaxCommentsFileBytes = 4 * 1024 * 1024
  MaxCommentsShown* = 500

proc commentsPath*(s: Store; id: string): string = s.questionDir(id) / "comments.jsonl"

proc newCommentId*(t: times.Time): string =
  ## `c-<UTC yyyymmddTHHMMSSfffZ>-<8 hex>`: sortable, unique in practice.
  var bytes: array[4, byte]
  let fd = posix.open("/dev/urandom", O_RDONLY or O_CLOEXEC)
  if fd >= 0:
    discard posix.read(fd, addr bytes[0], bytes.len)
    discard posix.close(fd)
  var hex = ""
  for b in bytes: hex.add toHex(int(b), 2).toLowerAscii
  if hex == "00000000": hex = toHex(int(t.toUnix and 0xffffffff), 8).toLowerAscii
  "c-" & t.utc.format("yyyyMMdd'T'HHmmssfff'Z'") & "-" & hex

proc appendComment*(s: Store; id: string; comment: JsonNode) =
  ## Append one line to `queue/<id>/comments.jsonl`. Raises `StoreError`.
  if not isValidId(id): raise newException(StoreError, "invalid id")
  if not dirExists(s.questionDir(id)): raise newException(StoreError, "no such question")
  let line = $comment & "\n"
  let path = s.commentsPath(id)
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC or oNoFollow, 0o644)
  if fd < 0:
    raise newException(StoreError, "cannot open " & path & ": " & $strerror(errno))
  try:
    writeAll(fd, line)
  finally:
    discard posix.close(fd)

proc readComments*(dir: string): seq[JsonNode] =
  ## The thread in `<dir>/comments.jsonl`: each line that is a JSON object
  ## with a string `text`, in file order (the last `MaxCommentsShown`).
  ## Missing file → empty; unreadable lines are skipped. A symlink is not
  ## followed.
  let path = dir / "comments.jsonl"
  try:
    if symlinkExists(path) or not fileExists(path): return
    if getFileSize(path) > MaxCommentsFileBytes: return
    for line in readFile(path).splitLines():
      if line.strip.len == 0: continue
      try:
        let j = parseJson(line)
        if j.kind == JObject and j.hasKey("text") and j["text"].kind == JString:
          result.add j
      except CatchableError: discard
  except IOError, OSError: return
  if result.len > MaxCommentsShown: result = result[result.len - MaxCommentsShown .. ^1]

# ----------------------------------------------------------------------------
# Session priorities (`session-priorities.json`)
# ----------------------------------------------------------------------------
#
# Live overrides of a session's priority, shared with the asking side:
#
#   {"by_session": {"<ah_session_id>": "high"},
#    "by_asker":   {"<host>:<window>": "urgent"}}
#
# Either side may rewrite it; both write it atomically (a temporary file in
# the same directory, `fsync`, `rename`), so a reader sees the old file or
# the new one, never a torn one.

type
  PriorityOverrides* = object
    bySession*: Table[string, Priority]
    byAsker*: Table[string, Priority]
    raw*: JsonNode        ## the whole file, so unknown keys survive a rewrite

  OverridesRead* = object
    ok*: bool             ## false: the file exists but is not a valid table
    overrides*: PriorityOverrides
    error*: string
    ignored*: seq[string] ## entries with an invalid level, left out

proc sessionPrioritiesPath*(s: Store): string = s.root / "session-priorities.json"

proc parseOverrides*(text: string): OverridesRead =
  ## Parse the file's text. Entries whose level is not one of the four are
  ## left out (named in `ignored`); a file that is not a JSON object, or
  ## whose tables are not objects, is `ok: false`.
  var j: JsonNode
  try:
    j = parseJson(text)
  except CatchableError as e:
    return OverridesRead(error: "not JSON: " & e.msg)
  if j.kind != JObject:
    return OverridesRead(error: "not a JSON object")
  result.overrides.raw = j
  for key in ["by_session", "by_asker"]:
    if not j.hasKey(key) or j[key].kind == JNull: continue
    if j[key].kind != JObject:
      return OverridesRead(error: key & " is not an object")
    for k, v in j[key]:
      let p = if v.kind == JString: parsePriority(v.str) else: none(Priority)
      if k.len == 0 or p.isNone:
        result.ignored.add key & "[" & k & "]"
        continue
      if key == "by_session": result.overrides.bySession[k] = p.get
      else: result.overrides.byAsker[k] = p.get
  result.ok = true

proc readOverrides*(s: Store): OverridesRead =
  ## `session-priorities.json`; a missing file is an empty, valid table.
  let path = s.sessionPrioritiesPath
  if not fileExists(path):
    return OverridesRead(ok: true, overrides: PriorityOverrides(raw: newJObject()))
  let text =
    try: readFile(path)
    except IOError, OSError: return OverridesRead(error: "unreadable: " & getCurrentExceptionMsg())
  parseOverrides(text)

proc overridesJson*(o: PriorityOverrides): JsonNode =
  ## The file's JSON: the tables as they are now, other keys as they were.
  result = if o.raw != nil and o.raw.kind == JObject: o.raw.copy else: newJObject()
  var bs = newJObject()
  var keys: seq[string] = @[]
  for k in o.bySession.keys: keys.add k
  keys.sort()
  for k in keys: bs[k] = %($o.bySession[k])
  var ba = newJObject()
  keys.setLen(0)
  for k in o.byAsker.keys: keys.add k
  keys.sort()
  for k in keys: ba[k] = %($o.byAsker[k])
  result["by_session"] = bs
  result["by_asker"] = ba

proc writeOverridesAtomically*(s: Store; o: PriorityOverrides) =
  ## Replace `session-priorities.json`: a temporary file (0600) in the state
  ## directory, `fsync`, `rename` over the target, `fsync` of the directory.
  ## Raises `StoreError`.
  let target = s.sessionPrioritiesPath
  let tmp = s.root / (".session-priorities.json.tmp-" & $getCurrentProcessId())
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC or oNoFollow, 0o600)
  if fd < 0:
    raise newException(StoreError, "cannot create " & tmp & ": " & $strerror(errno))
  try:
    discard fchmod(fd, 0o600)
    writeAll(fd, pretty(overridesJson(o)) & "\n")
    if fsync(fd) != 0:
      raise newException(StoreError, "fsync failed: " & $strerror(errno))
  except StoreError:
    discard posix.close(fd)
    discard posix.unlink(tmp.cstring)
    raise
  discard posix.close(fd)
  if c_rename(tmp.cstring, target.cstring) != 0:
    let err = errno
    discard posix.unlink(tmp.cstring)
    raise newException(StoreError, "cannot rename onto " & target & ": " & $strerror(err))
  fsyncPath(s.root, directory = true)
