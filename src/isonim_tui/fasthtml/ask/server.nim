## fasthtml/ask/server.nim — the web surface of FastHTML Ask.
##
## An `std/asynchttpserver` server that runs on the same `asyncdispatch`
## loop, and the same thread, as the terminal surface: the app's loop calls
## `poll` and the server's handlers run inside it, so they read and change
## the one `AskCore` without locks.
##
## Every route except the static kit needs the token. The printed URL
## `/t/<token>/` hands it over: opening it sets a cookie (HttpOnly,
## SameSite=Lax, derived from the token) and redirects to `/`, so the
## token stays out of the address bar and of every later request. A
## program sends `Authorization: Bearer <token>`; `/t/<token>/api/…` works
## too. A request without a token gets 401, a wrong one 403.
##
## A question's page is under `/p/<key>/q/<id>/`, where `<key>` is derived
## from the token and opens that question's own files only: a sandboxed
## page sends no cookie, and its relative `assets/` URLs carry the key.
## A page that runs its own script is sandboxed by its CSP as well, so it
## never acts with the cookie, not even when opened outside the shell.
##
## A POST that relies on the cookie, or on no token at all, must be
## `application/json`: another site's page cannot send that without a CORS
## preflight, which is never granted.
##
## Live updates are Server-Sent Events
## (https://html.spec.whatwg.org/multipage/server-sent-events.html):
## `GET /api/events` streams `event: state` whenever the core's `version`
## changes.
##
## **Question URLs and tabs** (spec §5.1, §5.2, §8 Tabs): `?q=<id>` names
## a browser tab's question and `/question/<id>` redirects to it. A tab
## keeps its own Next / Prev state and sends it with `"tab": true`; the
## server runs the core's own `navNext` / `navPrev` / `navAfterSubmit` over
## that copy, so the terminal's `current` is never moved by a tab.

import std/[asyncdispatch, asynchttpserver, asyncnet, json, os, strutils, uri,
            mimetypes, sysrand, options, nativesockets, tables, posix, sets]

import ../portable, ../sha256
import ./core, ./question, ./lookup, ./tags
from std/net import isIpAddress, parseIpAddress, IpAddressFamily
from ./store import containedFile, isValidId

const
  KitCss* = staticRead("kit/feedback-kit.css")
  KitJs* = staticRead("kit/feedback-client.js")
  KitMd* = staticRead("kit/feedback-kit.md")
  ShellHtml = staticRead("kit/shell.html")
  MaxBodyBytes = 1024 * 1024
  MaxServedFileBytes = 32 * 1024 * 1024
  KeepAliveSecs = 15.0
  CookieMaxAgeSecs = 30 * 24 * 3600   ## renewed whenever the shell is opened

type
  SseClient = ref object
    socket: AsyncSocket
    done: Future[void]
    sending: bool         ## a send is in flight; the next push waits for it
    lastVersion: int
    lastPing: float

  AskServer* = ref object
    core*: AskCore
    http: AsyncHttpServer
    token*: string               ## "" with --no-token
    port*: Port
    bindHost*: string
    publicHost*: string
    reconnectHint*: string       ## shown by the shell's disconnect banner (`--reconnect-hint`)
    clients: seq[SseClient]
    mimes: MimeDB
    running: bool
    closed: bool                 ## `close` has already run
    serveStarted: bool           ## `serve` has been entered
    serveFinished: bool          ## `serve` has left its accept loop
    lookupCache: LookupCache     ## content of questions that are not pending (`GET /api/question/<id>`)
    resolveCache: ResolveCache   ## `request.json` metadata for `GET /api/questions/resolve`
    stateText: string            ## `shellState` serialized at `stateVersion` (`stateTextNow`)
    stateVersion: int            ## the core's version `stateText` is of; -1: none yet
    stateSerializations*: int    ## how many times the state was serialized for it (tests)
    closeOnNextRequest*: bool    ## tests: the next request handler calls `close`

proc newToken*(): string =
  ## 128 random bits, hex encoded.
  var bytes: array[16, byte]
  if not urandom(bytes):
    raise newException(OSError, "no system randomness for the URL token")
  for b in bytes: result.add toHex(int(b), 2).toLowerAscii

proc constantTimeEq(a, b: string): bool =
  if a.len != b.len: return false
  var acc = 0
  for i in 0 ..< a.len: acc = acc or (ord(a[i]) xor ord(b[i]))
  acc == 0

proc isLoopback*(host: string): bool =
  ## `localhost` or a loopback address; a name such as `127.example.org`
  ## is neither.
  if host == "localhost": return true
  if not isIpAddress(host): return false
  let ip = parseIpAddress(host)
  case ip.family
  of IpAddressFamily.IPv4: ip.address_v4[0] == 127
  of IpAddressFamily.IPv6: host == "::1"

proc derived(s: AskServer; purpose: string): string =
  ## A value only a holder of the token can compute, and from which the
  ## token cannot be found; the same after a restart with the same token.
  sha256Hex(s.token & ":" & sha256Hex(s.token & ":" & purpose))

proc cookieName*(s: AskServer): string =
  ## One name per token: a browser keeps apps on several ports of a host
  ## apart, and a restart on another port replaces the cookie.
  "fasthtml_ask_" & s.derived("cookie name")[0 ..< 12]

proc cookieValue*(s: AskServer): string = s.derived("cookie")

proc pageBase*(s: AskServer; id: string): string =
  ## Where the page of question `id` is served, with its key.
  "/p/" & s.derived("page:" & id) & "/q/" & id & "/"

proc baseUrl*(s: AskServer): string =
  ## The URL printed on the terminal's first row.
  var host = s.publicHost
  if host.len == 0:
    host = if s.bindHost in ["0.0.0.0", "::", ""]: getHostname() else: s.bindHost
  if ':' in host and not host.startsWith("["): host = "[" & host & "]"
  "http://" & host & ":" & $s.port.int & "/" & (if s.token.len > 0: "t/" & s.token & "/" else: "")

# ----------------------------------------------------------------------------
# Responses
# ----------------------------------------------------------------------------

proc securityHeaders(extra: openArray[(string, string)] = []): HttpHeaders =
  result = newHttpHeaders({"X-Content-Type-Options": "nosniff",
                           "Referrer-Policy": "no-referrer",
                           "Cache-Control": "no-store"})
  for (k, v) in extra: result[k] = v

proc sendJson(req: Request; code: HttpCode; j: JsonNode): Future[void] =
  req.respond(code, $j, securityHeaders({"Content-Type": "application/json"}))

proc sendText(req: Request; code: HttpCode; text: string;
              ctype = "text/plain; charset=utf-8"): Future[void] =
  req.respond(code, text, securityHeaders({"Content-Type": ctype}))

const SandboxCsp = "; sandbox allow-scripts"

proc questionCsp*(portable: bool; scripted = false): string =
  ## The CSP for question content: no form submissions, no base URL, fetches
  ## from the page's own origin only; audio and video from the question's
  ## directory or `data:` / `blob:` only (FHA-AREQ24); a portable page
  ## without script of its own may run only same-origin script (the kit's
  ## client), a scripted or non-portable one its inline script too, in an
  ## origin of its own.
  "default-src 'self' 'unsafe-inline' data: blob: https:; connect-src 'self'; " &
    "media-src 'self' blob: data:; " &
    "frame-src 'self' https:; form-action 'none'; base-uri 'none'; " &
    (if portable and not scripted: "script-src 'self'"
     else: "script-src 'self' 'unsafe-inline'" & SandboxCsp)

const
  ## Media and SVG types, explicit so playback never depends on the host's
  ## mime database (iOS Safari refuses audio served as octet-stream).
  MediaMimes* = [
    ("mp3", "audio/mpeg"), ("wav", "audio/wav"), ("ogg", "audio/ogg"), ("oga", "audio/ogg"),
    ("opus", "audio/ogg"), ("m4a", "audio/mp4"), ("aac", "audio/aac"), ("flac", "audio/flac"),
    ("webm", "video/webm"), ("mp4", "video/mp4"), ("m4v", "video/mp4"), ("ogv", "video/ogg"),
    ("mov", "video/quicktime"), ("svg", "image/svg+xml"), ("vtt", "text/vtt")]
  ## An SVG file opened on its own runs nothing and fetches nothing.
  SvgFileCsp = "default-src 'none'; img-src data:; style-src 'unsafe-inline'; sandbox"

proc mimeFor*(s: AskServer; ext: string): string =
  for (e, m) in MediaMimes:
    if e == ext: return m
  s.mimes.getMimetype(ext, "application/octet-stream")

type ByteRange* = object
  ## A parsed `Range` header: `ok` false when absent, malformed or for
  ## several ranges (the whole file is served); `satisfiable` false → 416.
  ok*, satisfiable*: bool
  first*, last*: int64

proc parseRange*(header: string; size: int64): ByteRange =
  ## One `bytes=` range (RFC 9110 §14.1.2): `a-b`, `a-` or `-n`.
  let h = header.strip
  if not h.toLowerAscii.startsWith("bytes="): return
  let spec = h[6 .. ^1].strip
  if ',' in spec or '-' notin spec: return
  let dash = spec.find('-')
  let a = spec[0 ..< dash].strip
  let b = spec[dash + 1 .. ^1].strip
  try:
    if a.len == 0:
      if b.len == 0: return
      let n = parseBiggestInt(b)
      if n <= 0: return ByteRange(ok: true, satisfiable: false)
      return ByteRange(ok: true, satisfiable: size > 0, first: max(0'i64, size - n), last: size - 1)
    let first = parseBiggestInt(a)
    var last = if b.len == 0: size - 1 else: parseBiggestInt(b)
    if first < 0 or (b.len > 0 and last < first): return
    if first >= size: return ByteRange(ok: true, satisfiable: false)
    last = min(last, size - 1)
    ByteRange(ok: true, satisfiable: true, first: first, last: last)
  except ValueError:
    ByteRange()

proc readSlice(path: string; first, last: int64): string =
  var f = open(path, fmRead)
  defer: f.close()
  f.setFilePos(first)
  result = newString(int(last - first + 1))
  if result.len > 0:
    let n = f.readBuffer(addr result[0], result.len)
    result.setLen(n)

proc serveFile*(s: AskServer; req: Request; path, csp: string) {.async.} =
  ## A file of a question's directory, with `Accept-Ranges: bytes` and one
  ## `Range` served as `206 Partial Content` (`416` when out of the file),
  ## so `<audio>` and `<video>` can seek (iOS Safari plays nothing
  ## without ranges).
  let ext = splitFile(path).ext.strip(chars = {'.'}).toLowerAscii
  let mime = s.mimeFor(ext)
  let size = getFileSize(path)
  let policy = if ext == "svg": SvgFileCsp else: csp
  # `HttpHeaders` splits a value at its commas: join them back, so several
  # ranges are seen as several (and answered with the whole file).
  let r = if req.headers.hasKey("range"):
            parseRange(seq[string](req.headers.getOrDefault("range")).join(","), size)
          else: ByteRange()
  if r.ok and not r.satisfiable:
    await req.respond(Http416, "", securityHeaders({
      "Content-Range": "bytes */" & $size, "Accept-Ranges": "bytes",
      "Content-Type": mime, "Content-Security-Policy": policy}))
  elif r.ok:
    await req.respond(Http206, readSlice(path, r.first, r.last), securityHeaders({
      "Content-Type": mime, "Content-Security-Policy": policy, "Accept-Ranges": "bytes",
      "Content-Range": "bytes " & $r.first & "-" & $r.last & "/" & $size}))
  else:
    await req.respond(Http200, readFile(path), securityHeaders({
      "Content-Type": mime, "Content-Security-Policy": policy, "Accept-Ranges": "bytes"}))

proc kitFile(name: string): Option[(string, string)] =
  case name
  of "feedback-kit.css": some((KitCss, "text/css; charset=utf-8"))
  of "feedback-client.js": some((KitJs, "text/javascript; charset=utf-8"))
  of "feedback-kit.md": some((KitMd, "text/markdown; charset=utf-8"))
  of "feedback-portable-subset.json": some(($allowlistJson(), "application/json"))
  else: none((string, string))

# ----------------------------------------------------------------------------
# SSE
# ----------------------------------------------------------------------------

proc pushTo(s: AskServer; c: SseClient; data: string): bool =
  ## Start sending `data`; false (nothing sent) while a previous send is
  ## still in flight, so a slow client never accumulates queued frames and
  ## frames never interleave. The caller retries on a later pump.
  if c.done.finished or c.sending: return false
  c.sending = true
  let f = c.socket.send(data)
  f.addCallback(proc() =
    c.sending = false
    if f.failed and not c.done.finished: c.done.complete())
  true

const DefaultReconnectHint* =
  "If it was restarted on another port, open the URL it prints."

proc shellState(s: AskServer): JsonNode =
  ## The core's state plus what only the shell needs.
  result = s.core.stateJson
  result["reconnect_hint"] = %(if s.reconnectHint.len > 0: s.reconnectHint else: DefaultReconnectHint)

proc stateTextNow(s: AskServer): string =
  ## The shell's state as JSON text, serialized once per core version: a
  ## Send's 202 and the event stream's push after it share one
  ## serialization (with hundreds of questions pending it is hundreds of
  ## KB). Every change to what the state says bumps the version.
  if s.stateVersion != s.core.version or s.stateText.len == 0:
    s.stateText = $s.shellState
    s.stateVersion = s.core.version
    inc s.stateSerializations
  s.stateText

proc stateEvent(s: AskServer): string =
  "event: state\ndata: " & s.stateTextNow & "\n\n"

proc tickEvent*(s: AskServer): string =
  ## The countdown between changes: `event: tick` with the version and the
  ## held sends only (well under 1 KB), never the questions list, which is
  ## hundreds of KB with hundreds of questions pending (2026-12-18:
  ## a 425 KB state pushed every second to every tab during a countdown).
  "event: tick\ndata: " & $(%*{"version": s.core.version, "held": s.core.heldJson,
                                "pending": s.core.pendingCount}) & "\n\n"

proc pingEvent(s: AskServer): string =
  ## Keep-alive as a named event (not a comment line): a browser tab that
  ## relays the stream to the other tabs (shell.html) sees it, so they know
  ## the stream is alive while nothing changes.
  "event: ping\ndata: {\"version\": " & $s.core.version & "}\n\n"

proc pump*(s: AskServer; now = monoSeconds()) =
  ## Push to every SSE client: the whole state when the core's version
  ## changed since its last one; otherwise, while sends are held, a `tick`
  ## once a second (the countdown); otherwise a `ping` every
  ## `KeepAliveSecs`, so dead connections are noticed. Call from the loop.
  var alive: seq[SseClient] = @[]
  var ev = ""
  var tick = ""
  for c in s.clients:
    if c.done.finished: continue
    if c.lastVersion != s.core.version:
      if ev.len == 0: ev = s.stateEvent
      if s.pushTo(c, ev):
        c.lastVersion = s.core.version
        c.lastPing = now
    elif s.core.held.len > 0 and now - c.lastPing >= 1.0:
      if tick.len == 0: tick = s.tickEvent
      if s.pushTo(c, tick):
        c.lastPing = now
    elif now - c.lastPing >= KeepAliveSecs:
      if s.pushTo(c, s.pingEvent):
        c.lastPing = now
    alive.add c
  s.clients = alive

proc serveEvents(s: AskServer; req: Request) {.async.} =
  let c = SseClient(socket: req.client, done: newFuture[void]("sse"),
                    lastVersion: s.core.version, lastPing: monoSeconds())
  await req.client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
                        "Cache-Control: no-store\r\nX-Accel-Buffering: no\r\n" &
                        "Connection: keep-alive\r\n\r\n" & s.stateEvent)
  s.clients.add c
  await c.done
  # The connection is finished; asynchttpserver must not read from it again.
  if not req.client.isClosed: req.client.close()

# ----------------------------------------------------------------------------
# Question files
# ----------------------------------------------------------------------------

proc serveRefFile(s: AskServer; req: Request; q: Question; name: string) {.async.} =
  ## A referenced file of `q` (`referenced_files`): only the entries the
  ## request lists, re-resolved now (a symlink swapped in since the load is
  ## caught), always as plain text that no browser may sniff into HTML or
  ## script.
  let idx = q.refFileIndex(name)
  if idx < 0:
    await req.sendText(Http404, "not a referenced file of this question")
    return
  let v = resolveRefFile(q.qd.dir, q.files[idx].meta)
  if v.path.len == 0:
    await req.sendText(Http404, "referenced file unavailable: " & v.problem)
    return
  var body = ""
  var readOk = true
  try:
    body = readFile(v.path)
  except IOError, OSError:
    readOk = false
  if not readOk:
    await req.sendText(Http404, "referenced file unreadable")
    return
  await req.respond(Http200, body, securityHeaders({
    "Content-Type": "text/plain; charset=utf-8",
    "Content-Security-Policy": "default-src 'none'; sandbox",
    "Content-Disposition": "inline"}))

proc anyQuestion(s: AskServer; id: string): Question =
  ## The pending question `id`, else the content of an answered, withdrawn
  ## or triaged one (read-only: the shell and the client show it with the
  ## recorded answer), else nil.
  result = s.core.find(id)
  if result == nil and isValidId(id):
    result = lookupQuestion(s.core.store, id, s.core, addr s.lookupCache).question

proc serveQuestion(s: AskServer; req: Request; id, rest: string) {.async.} =
  # A question that is no longer pending is still served, so its page and
  # files can be read beside its recorded answer; an answer to it is
  # refused by the core (`POST .../answer` → 404).
  let q = s.anyQuestion(id)
  if q == nil:
    await req.sendText(Http404, "no such question")
    return
  let csp = questionCsp(q.portable, q.scripted)
  let entry = q.request.htmlEntry
  if rest == "" and '/' in entry:
    # Serve the entry at its own path so its relative URLs resolve
    # against its directory.
    await req.respond(Http302, "", securityHeaders({"Location": entry}))
    return
  if rest == entry or (rest == "" and '/' notin entry):
    await req.respond(Http200, q.html, securityHeaders({
      "Content-Type": "text/html; charset=utf-8",
      "Content-Security-Policy": csp}))
    return
  if rest.startsWith("files/"):
    await s.serveRefFile(req, q, rest["files/".len .. ^1])
    return
  # The kit's own files always win over a file of the same name in the
  # question's directory: the validator accepts `feedback-client.js` as the
  # kit, so a question must not be able to substitute its own script.
  let kit = kitFile(rest.split('/')[^1])
  if kit.isSome:
    await req.sendText(Http200, kit.get[0], kit.get[1])
    return
  let path = containedFile(q.qd.dir, rest)
  if path.isNone:
    await req.sendText(Http404, "not found")
    return
  if rest == "request.json":
    await req.sendText(Http404, "not found")
    return
  if getFileSize(path.get) > MaxServedFileBytes:
    await req.sendText(Http413, "file too large")
    return
  # Any other document of the question gets an origin of its own.
  await s.serveFile(req, path.get, if csp.endsWith(SandboxCsp): csp else: csp & SandboxCsp)

# ----------------------------------------------------------------------------
# API
# ----------------------------------------------------------------------------

proc parseBody(req: Request): JsonNode =
  try:
    result = parseJson(req.body)
  except CatchableError:
    result = nil
  if result != nil and result.kind != JObject: result = nil

const MaxTabSeen = 4096

proc isTab(body: JsonNode): bool =
  body != nil and body.hasKey("tab") and body["tab"].kind == JBool and body["tab"].bval

proc strList(body: JsonNode; key: string; limit: int; ok: var bool): seq[string] =
  ## `body[key]` as a list of strings (missing: empty); `ok` false when it
  ## is anything else. Only the last `limit` entries are kept.
  if not body.hasKey(key) or body[key].kind == JNull: return
  if body[key].kind != JArray:
    ok = false
    return
  for e in body[key]:
    if e.kind != JString:
      ok = false
      return
    result.add e.str
  if result.len > limit: result = result[result.len - limit .. ^1]

proc tabNav(body: JsonNode; ok: var bool): NavState =
  ## A tab's `{"current", "seen", "history", "filter"?}` (FHA-REQ27: the
  ## filter scopes its Prev / Next / Send). A filter over 1 KiB is cut to
  ## its longest prefix of whole characters within that, never refused: a
  ## filter never blocks an answer.
  ok = true
  if body.hasKey("filter"):
    case body["filter"].kind
    of JString: result.filter = parseFilter(cutUtf8(body["filter"].str, MaxFilterBytes))
    of JNull: discard
    else: ok = false
  if body.hasKey("current"):
    case body["current"].kind
    of JString: result.current = body["current"].str
    of JNull: discard
    else: ok = false
  for id in strList(body, "seen", MaxTabSeen, ok): result.swept.incl id
  result.history = strList(body, "history", MaxHistory, ok)

proc tabNavJson(s: AskServer; n: NavState): JsonNode =
  ## The tab's state as it goes back: `seen` in rank order, pending ones
  ## only (a question that left the queue can no longer be picked), and
  ## how many pending questions its filter matches (`filter_count`).
  var seen = newJArray()
  for q in s.core.questions:
    if q.id in n.swept: seen.add %q.id
  %*{"seen": seen, "history": n.history, "filter_count": s.core.filterIds(n.filter).len}

const BadTabBody = "seen and history must be lists of question ids; filter a string of at most 1 KiB"


proc surfaceOf(body: JsonNode): Surface =
  ## `"surface": "tui"` from a terminal client (`fasthtml-ask client`);
  ## anything else is the web.
  if body != nil and body{"surface"}.getStr == "tui": sfTui else: sfWeb

proc keepCurrent(body: JsonNode): bool =
  ## `"keep_current": true`: a client pane's Send never moves the
  ## terminal's `current`, even when it shows this question.
  body != nil and body.hasKey("keep_current") and body["keep_current"].kind == JBool and
    body["keep_current"].bval

proc answer(s: AskServer; req: Request; id: string) {.async.} =
  let body = parseBody(req)
  if body == nil or not body.hasKey("response"):
    await req.sendJson(Http400, %*{"error": "body must be {\"response\": {...}, \"comment\": \"...\"}"})
    return
  let tab = isTab(body)
  var n: NavState
  if tab:
    var ok = true
    n = tabNav(body, ok)
    if not ok:
      await req.sendJson(Http400, %*{"error": BadTabBody})
      return
  let comment = if body.hasKey("comment") and body["comment"].kind == JString: body["comment"].str else: ""
  if body.hasKey("page_key") and body["page_key"].kind == JString:
    # The page the answer was given on, when the sender says: an answer to a
    # page the asker has replaced since is not taken (FHA-REQ29).
    let q = s.core.find(id)
    if q != nil and (q.pageKey != body["page_key"].str or
                     body{"revision"}.getInt(q.request.revision) != q.request.revision):
      await req.sendJson(Http409, %*{"error": "the question changed; nothing was sent", "reason": "stale"})
      return
  let r = s.core.submit(id, body["response"], comment, surfaceOf(body),
                        moveCurrent = not keepCurrent(body))
  case r.status
  of ssHeld, ssCommitted:
    let res = %*{"status": (if r.status == ssHeld: "held" else: "committed"),
                 "undo_window_secs": s.core.undoWindow}
    if tab:
      # The tab's own move after the Send (spec §8 Tabs): the same rule as
      # the terminal's, over the tab's copy.
      n.current = id
      n.swept.incl id
      discard s.core.navAfterSubmit(n)
      if s.core.find(n.current) == nil: n.current = s.core.topUnheld()
      res["next_id"] = %n.current
      # The question the tab moves to, as `GET /api/questions/<id>` gives
      # it: the tab shows it without a second round trip.
      let nq = s.core.find(n.current)
      if nq != nil: res["next_detail"] = s.core.questionDetailJson(nq)
      for k, v in s.tabNavJson(n): res[k] = v
    # The state is spliced in as text: the same serialization the event
    # stream pushes for this version.
    var body = $res
    body = body[0 ..< body.len - 1] & ",\"state\":" & s.stateTextNow & "}"
    await req.respond(Http202, body, securityHeaders({"Content-Type": "application/json"}))
  of ssUnknownQuestion:
    await req.sendJson(Http404, %*{"error": r.message})
  of ssAlreadyHeld:
    await req.sendJson(Http409, %*{"error": r.message})
  of ssMissingRequired:
    await req.sendJson(Http422, %*{"error": r.message, "missing": r.missing})
  of ssBadValues:
    await req.sendJson(Http400, %*{"error": r.message})
  of ssEmptyChoice:
    await req.sendJson(Http400, %*{"error": r.message, "reason": "empty_choice"})

proc undoRoute(s: AskServer; req: Request; id: string) {.async.} =
  # From a browser tab the draft is restored without moving the terminal.
  let h = s.core.undo(id, selectInCore = not isTab(parseBody(req)))
  if h.isNone:
    await req.sendJson(Http409, %*{"error": "no answer is being sent" &
                                   (if id.len > 0: " for " & id else: "")})
  else:
    await req.sendJson(Http200, %*{"id": h.get.id,
      "draft": {"values": h.get.values, "comment": h.get.comment},
      "state": s.core.stateJson})

proc commentRoute(s: AskServer; req: Request) {.async.} =
  let b = parseBody(req)
  if b == nil or not b.hasKey("id") or b["id"].kind != JString or
     not b.hasKey("text") or b["text"].kind != JString:
    await req.sendJson(Http400, %*{"error": "body must be {\"id\": \"...\", \"text\": \"...\"}"})
    return
  let id = b["id"].str
  if s.core.find(id) == nil:
    await req.sendJson(Http404, %*{"error": "no such pending question"})
    return
  let r = s.core.comment(id, b["text"].str, surfaceOf(b))
  if not r.ok:
    let code = if r.message.startsWith("could not write"): Http500
               elif "larger" in r.message: Http413
               elif r.message == BlockingNoMessages: Http409
               else: Http400
    await req.sendJson(code, %*{"error": r.message})
    return
  await req.sendJson(Http200, %*{"comment_id": r.commentId, "state": s.core.stateJson})

proc priorityRoute(s: AskServer; req: Request) {.async.} =
  ## `POST /api/priority {"id", "priority"}`: set the priority of the
  ## question's session (§3.5) → 200 with the state.
  let b = parseBody(req)
  if b == nil or not b.hasKey("id") or b["id"].kind != JString or
     not b.hasKey("priority") or b["priority"].kind != JString:
    await req.sendJson(Http400, %*{"error": "body must be {\"id\": \"...\", \"priority\": \"urgent|high|normal|low\"}"})
    return
  let r = s.core.setSessionPriority(b["id"].str, b["priority"].str, surfaceOf(b))
  case r.status
  of psOk: await req.sendJson(Http200, s.core.stateJson)
  of psUnknownQuestion: await req.sendJson(Http404, %*{"error": r.message})
  of psBadLevel: await req.sendJson(Http400, %*{"error": r.message})
  of psNoSession: await req.sendJson(Http409, %*{"error": r.message})
  of psWriteFailed: await req.sendJson(Http500, %*{"error": r.message})

proc questionRoute(s: AskServer; req: Request; id: string) {.async.} =
  ## `GET /api/questions/<id>`: the question as the state's `current`
  ## carries it; 404 with why when it is not pending.
  let q = s.core.find(id)
  if q != nil:
    await req.sendJson(Http200, s.core.questionDetailJson(q))
    return
  let j = s.core.questionStatusJson(id)
  j["error"] = %"no such pending question"
  await req.sendJson(Http404, j)

proc resolveRoute(s: AskServer; req: Request; text: string) {.async.} =
  ## `GET /api/questions/resolve?q=<query>` (FHA-AREQ26): the questions a
  ## whole or partial id names, in any state (`lookup.resolveQuestionId`);
  ## 400 when the query is empty or holds characters outside
  ## `[A-Za-z0-9._-]`. Moves nothing.
  let r = resolveQuestionId(s.core.store, text, s.core, addr s.resolveCache)
  if not r.valid:
    let shown = text.strip
    await req.sendJson(Http400, %*{"error": (if shown.len == 0: "empty query"
                                             else: "Not a question id: " & shown[0 ..< min(80, shown.len)]),
                                   "query": r.query})
    return
  await req.sendJson(Http200, r.resolveJson)

proc filterRoute(s: AskServer; req: Request; query: string) {.async.} =
  ## `GET /api/questions/filter?filter=<query>` (FHA-REQ27): the pending
  ## questions the filter matches, in queue order. Moves nothing.
  if query.len > MaxFilterBytes:
    await req.sendJson(Http400, %*{"error": "the filter is longer than 1 KiB"})
    return
  let f = parseFilter(query)
  let ids = s.core.filterIds(f)
  await req.sendJson(Http200, %*{"filter": query, "terms": f.termsJson, "ids": ids,
                                 "count": ids.len, "pending": s.core.questions.len})

proc recordRoute(s: AskServer; req: Request; rest: string) {.async.} =
  ## `GET /api/question/<id>`: the question in whatever state it is in
  ## (`lookup.recordJson`): 200 for pending, answered, withdrawn and
  ## triage, 404 with `"status": "not_found"` otherwise.
  ## `GET /api/question/<id>/files/<name>`: one of its referenced files,
  ## for any of those states.
  let slash = rest.find('/')
  let id = if slash < 0: rest else: rest[0 ..< slash]
  let tail = if slash < 0: "" else: rest[slash + 1 .. ^1]
  if tail.len > 0:
    if not tail.startsWith("files/") or not isValidId(id):
      await req.sendText(Http404, "not found")
      return
    let q = s.anyQuestion(id)
    if q == nil:
      await req.sendText(Http404, "no such question")
      return
    await s.serveRefFile(req, q, tail["files/".len .. ^1])
    return
  let l = lookupQuestion(s.core.store, id, s.core, addr s.lookupCache)
  let j = l.recordJson(s.core.store, s.core)
  if l.status == lsNotFound:
    j["error"] = %(if l.problem.len > 0: l.problem else: "no such question")
    await req.sendJson(Http404, j)
  else:
    await req.sendJson(Http200, j)

proc navRoute(s: AskServer; req: Request; forward: bool) {.async.} =
  ## `POST /api/next|prev`. `{}`: the terminal's Next / Prev (spec §8).
  ## `{"tab": true, "current", "seen", "history"}`: the same rules over the
  ## tab's copy, `current` untouched.
  let body = parseBody(req)
  if not isTab(body):
    if forward: s.core.next() else: s.core.prev()
    await req.sendJson(Http200, s.core.stateJson)
    return
  var ok = true
  var n = tabNav(body, ok)
  if not ok:
    await req.sendJson(Http400, %*{"error": BadTabBody})
    return
  discard (if forward: s.core.navNext(n) else: s.core.navPrev(n))
  if s.core.find(n.current) == nil and s.core.questions.len > 0:
    # A tab on a question that left the queue with nothing else to pick.
    n.current = s.core.topUnheld()
    if n.current.len == 0: n.current = s.core.questions[0].id
  let q = s.core.find(n.current)
  let res = %*{"id": (if q != nil: %q.id else: newJNull()),
               "question": (if q != nil: s.core.questionDetailJson(q) else: newJNull()),
               "state": s.shellState}
  for k, v in s.tabNavJson(n): res[k] = v
  await req.sendJson(Http200, res)

type Access = enum
  acOpen       ## `--no-token`
  acUrl        ## the token in the path
  acHeader     ## `Authorization: Bearer <token>`
  acCookie     ## the cookie the printed URL set

proc hasCookie(req: Request; name, value: string): bool =
  ## Whether a cookie `name` of the request has `value`; a browser may send
  ## several of one name.
  # `HttpHeaders` splits a value at its commas: join them back.
  let all = seq[string](req.headers.getOrDefault("cookie")).join(",")
  for part in all.split(';'):
    let eq = part.find('=')
    if eq > 0 and part[0 ..< eq].strip == name and
       constantTimeEq(part[eq + 1 .. ^1].strip, value): return true

proc bearerOf(req: Request): string =
  ## The token of `Authorization: Bearer <token>`, or "".
  let h = req.headers.getOrDefault("authorization").toString.strip
  if h.toLowerAscii.startsWith("bearer "): h[7 .. ^1].strip else: ""

proc withCookie(s: AskServer; headers: openArray[(string, string)]): HttpHeaders =
  ## `headers` with the cookie that carries the access from now on.
  result = securityHeaders(headers)
  result["Set-Cookie"] = s.cookieName & "=" & s.cookieValue & "; Path=/; Max-Age=" &
    $CookieMaxAgeSecs & "; HttpOnly; SameSite=Lax"

proc close*(s: AskServer)

proc handle(s: AskServer; req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    if s.closeOnNextRequest:
      # Tests call `close` from inside a handler. `acceptRequest` has
      # already returned and `serve` is waiting on the next accept, so
      # this is the re-entrant drain path.
      s.closeOnNextRequest = false
      s.close()
    var path = decodeUrl(req.url.path, decodePlus = false)
    var access = acOpen
    let meth = req.reqMethod
    # Static kit: no token (it holds no data).
    if path.startsWith("/api/v1/"):
      let kit = kitFile(path["/api/v1/".len .. ^1])
      if kit.isSome and meth == HttpGet:
        await req.sendText(Http200, kit.get[0], kit.get[1])
      else:
        await req.sendText(Http404, "not found")
      return
    # Token.
    # `?q=<id>` survives the bootstrap redirects (spec §5.1 Question URLs).
    var qParam = ""
    var hasQ = false
    var filterParam = ""
    var hasFilter = false
    if req.url.query.len > 0:
      for (k, v) in decodeQuery(req.url.query):
        if k == "q" and not hasQ:
          hasQ = true
          qParam = v
        elif k == "filter" and not hasFilter:
          hasFilter = true
          filterParam = v
    # `api/questions/resolve?q=` takes any part of an id, or a pasted URL
    # (FHA-AREQ26): its own route checks it.
    if hasQ and not isValidId(qParam) and not path.endsWith("/api/questions/resolve"):
      await req.sendText(Http404, "not a question id")
      return
    var qSuffix = if hasQ: "?q=" & encodeUrl(qParam, usePlus = false) else: ""
    # A tab's filter (`?filter=`, FHA-REQ27) survives them too.
    if hasFilter and filterParam.len <= MaxFilterBytes:
      qSuffix.add (if hasQ: "&" else: "?") & "filter=" & encodeUrl(filterParam, usePlus = false)
    if s.token.len > 0:
      if path == "/" and req.url.query.len > 0:
        for (k, v) in decodeQuery(req.url.query):
          if k == "t":
            if constantTimeEq(v, s.token):
              await req.respond(Http303, "", s.withCookie({"Location": "/" & qSuffix}))
            else:
              await req.sendText(Http403, "wrong token")
            return
      if path.startsWith("/p/"):
        # `/p/<key>/q/<id>/<file>`: that question's files, nothing else.
        let parts = path.split('/', maxsplit = 5)     # "", p, key, q, id, file
        if parts.len == 6 and parts[3] == "api" and parts[4] == "v1" and meth == HttpGet and
           kitFile(parts[5]).isSome:
          # A page's `../../api/v1/<kit file>`.
          let kit = kitFile(parts[5]).get
          await req.sendText(Http200, kit[0], kit[1])
        elif parts.len < 6 or parts[3] != "q" or meth != HttpGet:
          await req.sendText(Http404, "not found")
        elif not isValidId(parts[4]) or
             not constantTimeEq(path[0 ..< path.len - parts[5].len], s.pageBase(parts[4])):
          await req.sendText(Http403, "wrong key")
        else:
          await s.serveQuestion(req, parts[4], parts[5])
        return
      let bearer = req.bearerOf
      if path.startsWith("/t/"):
        let rest = path[3 .. ^1]
        let slash = rest.find('/')
        let tok = if slash < 0: rest else: rest[0 ..< slash]
        if not constantTimeEq(tok, s.token):
          await req.sendText(Http403, "wrong token")
          return
        access = acUrl
        path = if slash < 0: "/" else: rest[slash .. ^1]
      elif bearer.len > 0:
        if not constantTimeEq(bearer, s.token):
          await req.sendText(Http403, "wrong token")
          return
        access = acHeader
      elif req.hasCookie(s.cookieName, s.cookieValue):
        access = acCookie
      else:
        await req.sendText(Http401, "open the URL printed by the app: it carries the token")
        return
    else:
      # Without a token the server is reachable only on loopback, and a page
      # on another site could still reach it by rebinding its own host name
      # to 127.0.0.1 (DNS rebinding). Its requests carry that host name, so
      # only loopback names are served.
      let hostHeader = req.headers.getOrDefault("host").toString.toLowerAscii
      var hostName = hostHeader
      if hostName.startsWith("["): hostName = hostName[0 .. max(0, hostName.find(']'))]
      elif ':' in hostName: hostName = hostName[0 ..< hostName.rfind(':')]
      if not isLoopback(hostName.strip(chars = {'[', ']'})):
        await req.sendText(Http403, "without a token only loopback host names are served")
        return
    if s.token.len == 0 and path.startsWith("/t/"):
      let rest = path[3 .. ^1]
      let slash = rest.find('/')
      path = if slash < 0: "/" else: rest[slash .. ^1]
    if meth != HttpGet and access in {acOpen, acCookie}:
      let ctype = req.headers.getOrDefault("content-type").toString.split(';')[0]
      if cmpIgnoreCase(ctype.strip, "application/json") != 0:
        await req.sendText(Http415, "the body must be sent as application/json")
        return
    # Routes behind the token.
    if path == "/" and meth == HttpGet and access == acUrl:
      await req.respond(Http303, "", s.withCookie({"Location": "/" & qSuffix}))
    elif path == "/" and meth == HttpGet:
      let headers = {
        "Content-Type": "text/html; charset=utf-8",
        "Content-Security-Policy": "default-src 'self'; script-src 'self' 'unsafe-inline'; " &
          "style-src 'self' 'unsafe-inline'; frame-src 'self'; img-src 'self' data:; " &
          "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"}
      await req.respond(Http200, ShellHtml,
                        if access == acCookie: s.withCookie(headers) else: securityHeaders(headers))
    elif path.startsWith("/api/v1/"):
      let kit = kitFile(path["/api/v1/".len .. ^1])
      if kit.isSome: await req.sendText(Http200, kit.get[0], kit.get[1])
      else: await req.sendText(Http404, "not found")
    elif path.startsWith("/question/") and meth == HttpGet:
      # A link that cannot carry a query (a terminal's click-to-open): to
      # the shell on that question.
      let id = path["/question/".len .. ^1].strip(leading = false, chars = {'/'})
      if not isValidId(id):
        await req.sendText(Http404, "not a question id")
      else:
        let to = {"Location": "/?q=" & encodeUrl(id, usePlus = false)}
        await req.respond(Http302, "", if access == acUrl: s.withCookie(to) else: securityHeaders(to))
    elif path == "/api/state" and meth == HttpGet:
      await req.sendJson(Http200, s.shellState)
    elif path == "/api/events" and meth == HttpGet:
      await s.serveEvents(req)
    elif path == "/api/select" and meth == HttpPost:
      let b = parseBody(req)
      if b == nil or not b.hasKey("id") or b["id"].kind != JString or not s.core.select(b["id"].str):
        await req.sendJson(Http404, %*{"error": "no such pending question"})
      else:
        await req.sendJson(Http200, s.core.stateJson)
    elif path == "/api/comment" and meth == HttpPost:
      await s.commentRoute(req)
    elif path == "/api/priority" and meth == HttpPost:
      await s.priorityRoute(req)
    elif (path == "/api/next" or path == "/api/prev") and meth == HttpPost:
      # The core's Next / Prev (§8): priority order and the visit history
      # live there, so the terminal and every tab move by the same rules.
      await s.navRoute(req, forward = path == "/api/next")
    elif path == "/api/questions/resolve" and meth == HttpGet:
      await s.resolveRoute(req, qParam)
    elif path == "/api/questions/filter" and meth == HttpGet:
      await s.filterRoute(req, filterParam)
    elif path.startsWith("/api/questions/") and meth == HttpGet and
         '/' notin path["/api/questions/".len .. ^1]:
      await s.questionRoute(req, path["/api/questions/".len .. ^1])
    elif path.startsWith("/api/question/") and meth == HttpGet:
      await s.recordRoute(req, path["/api/question/".len .. ^1])
    elif path == "/api/undo" and meth == HttpPost:
      await s.undoRoute(req, "")
    elif path.startsWith("/api/questions/") and meth == HttpPost:
      let parts = path["/api/questions/".len .. ^1].split('/')
      if parts.len == 2 and parts[1] == "answer": await s.answer(req, parts[0])
      elif parts.len == 2 and parts[1] == "undo": await s.undoRoute(req, parts[0])
      else: await req.sendText(Http404, "not found")
    elif path.startsWith("/q/") and meth == HttpGet:
      let rest = path[3 .. ^1]
      let slash = rest.find('/')
      if slash < 0 and not isValidId(rest):
        await req.sendText(Http404, "not a question id")
      elif slash < 0:
        await req.respond(Http301, "", securityHeaders({"Location": rest & "/"}))
      else:
        let id = rest[0 ..< slash]
        let file = rest[slash + 1 .. ^1]
        if file.len == 0 and access in {acUrl, acCookie} and s.anyQuestion(id) != nil:
          # A browser: to the page at its own key.
          await req.respond(Http302, "", securityHeaders({"Location": s.pageBase(id)}))
        else:
          await s.serveQuestion(req, id, file)
    else:
      await req.sendText(Http404, "not found")

proc newAskServer*(core: AskCore; host = "127.0.0.1"; port = 0; token = "";
                   publicHost = ""; bindRetrySecs = 0.0): AskServer =
  ## Bind the server (the port is known once this returns). Raises
  ## `OSError` when the address cannot be bound. With a fixed `port`, a
  ## bind refused with EADDRINUSE is retried every 100 ms for up to
  ## `bindRetrySecs`: the process this one replaces releases the port as the
  ## first step of its shutdown (the restart handoff, spec §9).
  result = AskServer(core: core, token: token, bindHost: host,
                     publicHost: publicHost, mimes: newMimetypes())
  let deadline = monoSeconds() + bindRetrySecs
  while true:
    let http = newAsyncHttpServer(reuseAddr = true, maxBody = MaxBodyBytes)
    try:
      http.listen(Port(port), host,
                  domain = if ':' in host: Domain.AF_INET6 else: Domain.AF_INET)
      result.http = http
      break
    except OSError as e:
      try: http.close()
      except CatchableError: discard
      if port == 0 or e.errorCode != EADDRINUSE or monoSeconds() >= deadline: raise
      sleep(100)
  result.port = result.http.getPort
  result.running = true

proc serve*(s: AskServer) {.async.} =
  ## Accept connections until `close`. Run with `asyncCheck`.
  let srv = s
  srv.serveStarted = true
  defer: srv.serveFinished = true
  proc cb(req: Request) {.async, gcsafe.} =
    {.cast(gcsafe).}:
      if not srv.running:
        # `close` wakes a pending accept with a loopback connection, then
        # drops that client here so it is not handled as a request.
        if not req.client.isClosed: req.client.close()
        return
    try:
      await handle(srv, req)
    except CatchableError as e:
      try:
        await req.sendText(Http500, "internal error: " & e.msg)
      except CatchableError:
        discard
  while srv.running:
    if srv.http.shouldAcceptRequest():
      try:
        await srv.http.acceptRequest(cb)
      except CatchableError:
        if not srv.running: break
    else:
      await sleepAsync(10)

const ClosePollLimit = 32
  ## Bound on `poll` rounds `close` will run while waiting for `serve` to
  ## leave its accept loop. Each round is at most 10 ms, so the wait is
  ## finite even if the wake-up connection never completes.

proc acceptWakeHost(s: AskServer): string =
  ## Address a loopback wake-up connection can reach. A wildcard bind is
  ## not a destination.
  case s.bindHost
  of "", "0.0.0.0": "127.0.0.1"
  of "::", "[::]": "::1"
  else: s.bindHost

proc wakeAccept(s: AskServer) =
  ## Queue one loopback connection so a pending `accept` can complete
  ## successfully. Closing the listen fd first makes `accept` fail with a
  ## new `OSError`. Driving the failed future releases the callbacks, but
  ## under ORC that error is later collected without being freed and
  ## LeakSanitizer reports it. A successful accept allocates no such error.
  if s.http == nil: return
  let host = s.acceptWakeHost
  let domain = if ':' in host: Domain.AF_INET6 else: Domain.AF_INET
  var sock = osInvalidSocket
  try:
    sock = createNativeSocket(domain, SOCK_STREAM, IPPROTO_TCP)
    if sock == osInvalidSocket: return
    sock.setBlocking(true)
    let ai = getAddrInfo(host, s.port, domain)
    try:
      discard posix.connect(sock, ai.ai_addr, ai.ai_addrlen)
    finally:
      freeAddrInfo(ai)
  except CatchableError:
    discard
  finally:
    if sock != osInvalidSocket:
      try: sock.close()
      except CatchableError: discard

proc finishPendingAccept(s: AskServer) =
  ## Drive the dispatcher until `serve` has left its accept loop.
  ##
  ## `close` is synchronous, so a caller that never polls again (the app
  ## after its loop, a test fixture) would otherwise leave `serve` blocked
  ## on `acceptRequest`. The wait is bounded by `ClosePollLimit`.
  ##
  ## `close` may also run inside a request handler or another dispatcher
  ## callback. Nested `poll` is then unavoidable if the listen socket must
  ## be closed before `close` returns: the pending accept completes only
  ## when the dispatcher reads that socket, and closing the socket first
  ## is what produces the leaked `OSError`. `running` is already false and
  ## SSE clients are already completed, so the nested rounds only retire
  ## this server's accept and in-flight handlers. The same bound applies.
  var n = 0
  while not s.serveFinished and n < ClosePollLimit:
    try: poll(10)
    except ValueError: break
    inc n

proc close*(s: AskServer) =
  ## Stop accepting, drop SSE clients, finish a pending accept, and close
  ## the listen socket. Idempotent. Safe before `serve` has started: there
  ## is no accept to finish, and the listen socket is closed.
  if s.closed: return
  s.closed = true
  s.running = false
  for c in s.clients:
    if not c.done.finished: c.done.complete()
  s.clients = @[]
  if s.serveStarted and not s.serveFinished:
    s.wakeAccept()
    s.finishPendingAccept()
  if s.http != nil:
    try: s.http.close()
    except CatchableError: discard

