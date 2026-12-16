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

import std/[json, os, posix, strutils, times, algorithm, options]

const
  IdChars = {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}
  MaxIdLen = 128
  MaxRequestBytes = 1024 * 1024
  QuestionTypes* = ["custom_form", "options", "question", "confirmation",
                    "information"]

type
  StoreError* = object of CatchableError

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
    raw*: JsonNode

  QuestionDir* = object
    id*: string
    dir*: string          ## absolute path of queue/<id>
    request*: Request

  ScanResult* = object
    pending*: seq[QuestionDir]  ## sorted by createdAt, then id
    invalid*: seq[(string, string)]  ## (entry name, reason)

  Store* = object
    root*: string

proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}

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
  ## served as portable.
  let lower = entry.toLowerAscii
  entry.len > 0 and not entry.startsWith("/") and '\\' notin entry and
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

proc isAnswered*(s: Store; id: string): bool = fileExists(s.answerPath(id))
proc isWithdrawn*(s: Store; id: string): bool = dirExists(s.withdrawnDir / id)

proc str(j: JsonNode; key: string): string =
  if j.kind == JObject and j.hasKey(key) and j[key].kind == JString: j[key].str
  else: ""

proc parseRequest*(text, dirName: string): Request =
  ## Parse and check a `request.json`. Raises `StoreError` naming the
  ## problem.
  var j: JsonNode
  try:
    j = parseJson(text)
  except CatchableError as e:
    raise newException(StoreError, "request.json is not JSON: " & e.msg)
  if j.kind != JObject:
    raise newException(StoreError, "request.json is not an object")
  result.raw = j
  result.id = j.str("id")
  if result.id.len == 0: result.id = dirName
  if result.id != dirName:
    raise newException(StoreError, "id " & result.id & " differs from its directory")
  if not isValidId(result.id):
    raise newException(StoreError, "invalid id")
  result.createdAt = j.str("created_at")
  result.title = j.str("title")
  result.qtype = j.str("type")
  if result.qtype.len == 0: result.qtype = "custom_form"
  if result.qtype notin QuestionTypes:
    raise newException(StoreError, "unknown type " & result.qtype)
  result.htmlEntry = j.str("html_entry")
  if result.htmlEntry.len == 0: result.htmlEntry = "index.html"
  if not isValidEntry(result.htmlEntry):
    raise newException(StoreError, "html_entry must be a relative .html file: " & result.htmlEntry)
  result.prompt = j.str("prompt")
  result.asker = j.str("asker")
  result.manager = j.str("manager")
  result.ahSessionId = j.str("ah_session_id")
  if result.title.len == 0: result.title = result.id

proc loadQuestion*(s: Store; id: string): QuestionDir =
  ## Load `queue/<id>`. Raises `StoreError` when it is not a valid question.
  if not isValidId(id):
    raise newException(StoreError, "invalid id")
  let dir = s.questionDir(id)
  let reqPath = dir / "request.json"
  if not fileExists(reqPath):
    raise newException(StoreError, "no request.json")
  if getFileSize(reqPath) > MaxRequestBytes:
    raise newException(StoreError, "request.json larger than 1 MiB")
  let text =
    try: readFile(reqPath)
    except IOError as e: raise newException(StoreError, "unreadable request.json: " & e.msg)
  QuestionDir(id: id, dir: dir, request: parseRequest(text, id))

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

proc readAnswer*(s: Store; id: string): Option[JsonNode] =
  if not s.isAnswered(id): return none(JsonNode)
  try: some(parseFile(s.answerPath(id)))
  except CatchableError: none(JsonNode)
