## fasthtml/ask/server.nim — the web surface of FastHTML Ask.
##
## An `std/asynchttpserver` server that runs on the same `asyncdispatch`
## loop, and the same thread, as the terminal surface: the app's loop calls
## `poll` and the server's handlers run inside it, so they read and change
## the one `AskCore` without locks.
##
## Every route except the static kit is under `/t/<token>/` (the token is
## in the path, not a cookie, so a question page's relative `assets/` URLs
## carry it). A request without a token gets 401, a wrong one 403.
## Live updates are Server-Sent Events
## (https://html.spec.whatwg.org/multipage/server-sent-events.html):
## `GET /t/<token>/api/events` streams `event: state` whenever the core's
## `version` changes.

import std/[asyncdispatch, asynchttpserver, asyncnet, json, os, strutils, uri,
            mimetypes, sysrand, options, nativesockets, tables, posix]

import ../portable
import ./core, ./question
from ./store import containedFile

const
  KitCss* = staticRead("kit/feedback-kit.css")
  KitJs* = staticRead("kit/feedback-client.js")
  KitMd* = staticRead("kit/feedback-kit.md")
  ShellHtml = staticRead("kit/shell.html")
  MaxBodyBytes = 1024 * 1024
  MaxServedFileBytes = 32 * 1024 * 1024
  KeepAliveSecs = 15.0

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
  host in ["127.0.0.1", "::1", "localhost"] or host.startsWith("127.")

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

proc questionCsp(portable: bool): string =
  ## The CSP for question content: no form submissions, no base URL, fetches
  ## from the page's own origin only; a portable page may run only
  ## same-origin script (the kit's client).
  "default-src 'self' 'unsafe-inline' data: blob: https:; connect-src 'self'; " &
    "frame-src 'self' https:; form-action 'none'; base-uri 'none'; " &
    (if portable: "script-src 'self'" else: "script-src 'self' 'unsafe-inline'")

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

proc stateEvent(s: AskServer): string =
  "event: state\ndata: " & $s.shellState & "\n\n"

proc pump*(s: AskServer; now = monoSeconds()) =
  ## Push the state to every SSE client whose view is stale, and a comment
  ## line now and then so dead connections are noticed. Call from the loop.
  var alive: seq[SseClient] = @[]
  var ev = ""
  for c in s.clients:
    if c.done.finished: continue
    if c.lastVersion != s.core.version or
       (s.core.held.len > 0 and now - c.lastPing >= 1.0):
      if ev.len == 0: ev = s.stateEvent
      if s.pushTo(c, ev):
        c.lastVersion = s.core.version
        c.lastPing = now
    elif now - c.lastPing >= KeepAliveSecs:
      if s.pushTo(c, ": keep-alive\n\n"):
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

proc serveQuestion(s: AskServer; req: Request; id, rest: string) {.async.} =
  let q = s.core.find(id)
  if q == nil:
    await req.sendText(Http404, "no such pending question")
    return
  let csp = questionCsp(q.portable)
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
  # Referenced files (`referenced_files`): only the entries the request
  # lists, re-resolved now (a symlink swapped in since the load is caught),
  # always as plain text that no browser may sniff into HTML or script.
  if rest.startsWith("files/"):
    let idx = q.refFileIndex(rest["files/".len .. ^1])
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
  let ext = splitFile(path.get).ext.strip(chars = {'.'}).toLowerAscii
  let mime = s.mimes.getMimetype(ext, "application/octet-stream")
  await req.respond(Http200, readFile(path.get), securityHeaders({
    "Content-Type": mime, "Content-Security-Policy": csp}))

# ----------------------------------------------------------------------------
# API
# ----------------------------------------------------------------------------

proc parseBody(req: Request): JsonNode =
  try:
    result = parseJson(req.body)
  except CatchableError:
    result = nil
  if result != nil and result.kind != JObject: result = nil

proc answer(s: AskServer; req: Request; id: string) {.async.} =
  let body = parseBody(req)
  if body == nil or not body.hasKey("response"):
    await req.sendJson(Http400, %*{"error": "body must be {\"response\": {...}, \"comment\": \"...\"}"})
    return
  let comment = if body.hasKey("comment") and body["comment"].kind == JString: body["comment"].str else: ""
  let r = s.core.submit(id, body["response"], comment, sfWeb)
  case r.status
  of ssHeld, ssCommitted:
    await req.sendJson(Http202, %*{"status": (if r.status == ssHeld: "held" else: "committed"),
                                   "undo_window_secs": s.core.undoWindow,
                                   "state": s.core.stateJson})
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
  let h = s.core.undo(id)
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
  let r = s.core.comment(id, b["text"].str, sfWeb)
  if not r.ok:
    let code = if r.message.startsWith("could not write"): Http500
               elif "larger" in r.message: Http413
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
  let r = s.core.setSessionPriority(b["id"].str, b["priority"].str, sfWeb)
  case r.status
  of psOk: await req.sendJson(Http200, s.core.stateJson)
  of psUnknownQuestion: await req.sendJson(Http404, %*{"error": r.message})
  of psBadLevel: await req.sendJson(Http400, %*{"error": r.message})
  of psNoSession: await req.sendJson(Http409, %*{"error": r.message})
  of psWriteFailed: await req.sendJson(Http500, %*{"error": r.message})

proc questionJson(s: AskServer; id: string): JsonNode =
  let q = s.core.find(id)
  if q == nil: return nil
  result = %*{"id": q.id, "title": q.title, "type": q.qtype, "portable": q.portable,
     "revision": q.request.revision, "updated_at": q.request.updatedAt,
     "held": s.core.isHeld(q.id), "page_key": q.id & ":" & $q.reloads,
     "referenced_files": q.referencedFilesJson,
     "referenced_files_rejected": q.rejectedFilesJson,
     "comments": q.commentsJson}
  s.core.addPriority(result, q)

proc handle(s: AskServer; req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    var path = decodeUrl(req.url.path, decodePlus = false)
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
    if s.token.len > 0:
      if path == "/" and req.url.query.len > 0:
        for (k, v) in decodeQuery(req.url.query):
          if k == "t":
            if constantTimeEq(v, s.token):
              await req.respond(Http303, "", securityHeaders({"Location": "/t/" & s.token & "/"}))
            else:
              await req.sendText(Http403, "wrong token")
            return
      if not path.startsWith("/t/"):
        await req.sendText(Http401, "this URL needs the token printed by the app")
        return
      let rest = path[3 .. ^1]
      let slash = rest.find('/')
      let tok = if slash < 0: rest else: rest[0 ..< slash]
      if not constantTimeEq(tok, s.token):
        await req.sendText(Http403, "wrong token")
        return
      if slash < 0:
        await req.respond(Http301, "", securityHeaders({"Location": "/t/" & s.token & "/"}))
        return
      path = rest[slash .. ^1]
    else:
      # Without a token the server is reachable only on loopback, and a page
      # on another site could still reach it by rebinding its own host name
      # to 127.0.0.1 (DNS rebinding). Its requests carry that host name, so
      # only loopback names are served.
      let hostHeader = req.headers.getOrDefault("host").toString.toLowerAscii
      var hostName = hostHeader
      if hostName.startsWith("["): hostName = hostName[0 .. max(0, hostName.find(']'))]
      elif ':' in hostName: hostName = hostName[0 ..< hostName.rfind(':')]
      if hostName notin ["127.0.0.1", "localhost", "[::1]"] and not hostName.startsWith("127."):
        await req.sendText(Http403, "without a token only loopback host names are served")
        return
    if s.token.len == 0 and path.startsWith("/t/"):
      let rest = path[3 .. ^1]
      let slash = rest.find('/')
      path = if slash < 0: "/" else: rest[slash .. ^1]
    # Routes under the token.
    if path == "/" and meth == HttpGet:
      await req.respond(Http200, ShellHtml, securityHeaders({
        "Content-Type": "text/html; charset=utf-8",
        "Content-Security-Policy": "default-src 'self'; script-src 'self' 'unsafe-inline'; " &
          "style-src 'self' 'unsafe-inline'; frame-src 'self'; img-src 'self' data:; " &
          "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"}))
    elif path.startsWith("/api/v1/"):
      let kit = kitFile(path["/api/v1/".len .. ^1])
      if kit.isSome: await req.sendText(Http200, kit.get[0], kit.get[1])
      else: await req.sendText(Http404, "not found")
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
      # live there, so both surfaces move the same way.
      if path == "/api/next": s.core.next() else: s.core.prev()
      await req.sendJson(Http200, s.core.stateJson)
    elif path.startsWith("/api/questions/") and meth == HttpGet and
         '/' notin path["/api/questions/".len .. ^1]:
      let j = s.questionJson(path["/api/questions/".len .. ^1])
      if j == nil: await req.sendJson(Http404, %*{"error": "no such pending question"})
      else: await req.sendJson(Http200, j)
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
      if slash < 0:
        await req.respond(Http301, "", securityHeaders({"Location": rest & "/"}))
      else:
        await s.serveQuestion(req, rest[0 ..< slash], rest[slash + 1 .. ^1])
    else:
      await req.sendText(Http404, "not found")

proc newAskServer*(core: AskCore; host = "0.0.0.0"; port = 0; token = "";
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
  proc cb(req: Request) {.async, gcsafe.} =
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

proc close*(s: AskServer) =
  s.running = false
  for c in s.clients:
    if not c.done.finished: c.done.complete()
  s.clients = @[]
  try: s.http.close()
  except CatchableError: discard
