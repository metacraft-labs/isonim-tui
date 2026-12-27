## fasthtml/ask/client.nim — `fasthtml-ask client`: one question in a
## terminal pane of its own, beside the running app.
##
##   fasthtml-ask client --question <id> [--url <server-url> | --dir <state-dir>]
##                       [--graphics MODE]
##
## The pane is a second terminal surface of the running app, locked to one
## question. It draws with the terminal surface's own renderer (`tui.nim`,
## through its `ClientLock`) over a **mirror** `AskCore` that holds that one
## question; the mirror's `remote` sends every action to the app's web API
## and the mirror is refreshed from the app's answers, so the app stays the
## only process that holds, writes and delivers answers:
##
## - Send → `POST api/questions/<id>/answer` with `"tab": true` and
##   `"keep_current": true`: held there for the undo window, the terminal's
##   `current` untouched; the countdown and **Cancel send** show here
##   (`POST api/questions/<id>/undo`, `"tab": true`).
## - Send message → `POST api/comment`; priority → `POST api/priority`.
## - Nothing here ever calls `api/select`, `api/next` or `api/prev`: no other
##   surface moves because this pane opened or acted.
## - Live: the app's Server-Sent Events (`api/events`). When this question's
##   entry changes (an edit in place, a message, a priority, a held send) or
##   leaves the queue (answered elsewhere, withdrawn), the pane fetches
##   `api/question/<id>` again and redraws.
##
## The question may not be pending. `api/question/<id>` answers for every
## state (`lookup.nim`): an answered question shows a prominent
## "✓ ALREADY ANSWERED · <time> (<surface>)" row, a **Recorded Answer** card
## (the choice, the other answer, the comments, the delivery) above the page
## drawn read-only with the recorded values, and its referenced files
## (`Ctrl+F`); there is no Send button. A withdrawn question shows
## "WITHDRAWN", an unknown id "QUESTION NOT FOUND: <id>".
##
## **Where the app is.** `--url` names it; otherwise `<dir>/url` (written by
## the app while it runs, with its token). When it cannot be reached the
## pane reads `<dir>` itself, read-only (`lookup.nim` without a core), says
## so in its status row, and tries the app again every two seconds.
##
## **Where the page comes from.** The question's own directory under
## `<dir>` when it is there (its images and assets too); otherwise (a
## `--url` to another host) a private copy of the page, `request.json`,
## thread and referenced files fetched from the app, in a temporary
## directory removed on exit.
##
## **Several questions.** With `--among <ids>` (a list that opened the pane)
## the pane goes through them: `Ctrl+N` / `Ctrl+P` (or the header's
## buttons) move to the next and previous one still open, a Send moves on
## at once, and the pane closes after the last. While the operator reads,
## the neighbours are fetched, parsed and their pictures drawn, so a move
## waits for nothing; a neighbour the app has changed since is fetched anew.
##
## `q` (outside a text field) or `Ctrl+Q` closes the pane. The app keeps
## running, and a send still held there is still sent when its window ends.

import std/[asyncdispatch, asyncnet, httpclient, json, math, os, options, posix, sequtils, sets,
            strutils, tables, uri]
import ../../drivers/posix_driver
import ../../events
import ../../testing/harness
from nim_termctl/posix_backend import terminalSize
import ../layout, ../graphics, ../capabilities
import ./store, ./core, ./question, ./lookup, ./tui, ./record_card

type
  HttpResult = object
    code: int                ## 0: no answer (the error is in `err`)
    body: string
    err: string

  ClientOptions* = object
    id*: string
    among*: seq[string]      ## the questions Prev / Next go through, in order (empty: only `id`)
    dir*: string             ## the state directory (its `url`, its files)
    url*: string             ## the app's URL; "" = read `<dir>/url`
    graphics*: GraphicsMode
    caps*: FastHtmlCapabilities  ## the add-ons the client registered (FHA-AREQ24)

  ClientConn* = enum
    ccConnecting = "connecting", ccLive = "live", ccOffline = "offline"

  Parked = object
    ## A question of `among` that is not on screen: fetched ahead, or left.
    record: JsonNode
    contentKey, entryKey: string
    q: Question
    sentHere: bool
    recordAt: float             ## when `record` was fetched (its countdown is relative to it)

  AskClient* = ref object
    id*: string
    among*: seq[string]
    parked: Table[string, Parked]
    entries: Table[string, string]  ## id -> `entryKey` of every pending question at the last state
    heldThere: HashSet[string]      ## the ones whose answer the app holds
    sawState: bool                  ## `entries` is known
    done: HashSet[string]           ## sent from here, or gone
    goOn: bool                      ## a Send went through: move on after this event
    ahead: Future[HttpResult]       ## the neighbour being fetched
    aheadId, aheadKey: string
    aheadAt: float
    recordAt: float                 ## when `record` was fetched
    lastSent: string                ## the last question sent from here (`Ctrl+Z`)
    backTo: string                  ## an undone Send: show that question after this event
    minVersion: int                 ## states older than the last Send say nothing about it
    unpainted: bool                 ## another question is shown, but not drawn yet
    drawnAt: float                  ## when it was first drawn
    leaving: bool                   ## the next close key closes although something is unsent
    lastEvent: float                ## when the operator last did something
    fetches*, preloads*: int        ## records waited for, and fetched ahead (tests)
    dir*: string
    store: Store
    url*: string             ## the app's base URL (ends with `/`), "" when unknown
    urlFromOption: bool
    core*: AskCore           ## the mirror (`remote` set)
    view*: AskTui
    lock*: ClientLock
    conn*: ClientConn
    connWhy*: string         ## why it is offline
    status*: string          ## pending | answered | withdrawn | triage | not_found
    record*: JsonNode        ## the last `api/question/<id>` (or the offline lookup)
    clock: proc(): float {.closure.}
    sseFut: Future[void]
    sseSock: AsyncSocket
    states: seq[string]      ## `event: state` payloads not applied yet
    ticks: seq[string]       ## `event: tick` payloads (the countdown) not applied yet
    entryKey: string         ## our `questions[]` entry at the last state
    serverError: int         ## the app's last error id mirrored here
    nextRetry: float
    nextDeliveryPoll: float
    answeredAt: float        ## when the pane saw it answered (delivery polling)
    contentKey: string       ## what the loaded page was built from
    mirrorRoot: string       ## temporary copies of a remote question ("" = none)
    sentHere*: bool          ## this pane's Send was written
    requestTimeoutMs*: int

const
  RetrySecs = 2.0
  DeliveryPollSecs = 2.0
  DeliveryPollWindow = 120.0
  OfflineBg = "#5c4a1e"
  Muted = "bright_black"
  ActiveSecs = 20.0          ## after a key, how long the pane looks for the next one often
  GraceSecs = 0.35           ## no Send, Enter or click counts this soon after a question came up
  AheadTimeoutSecs = 10.0
  IdleSecs = 0.12            ## nothing is preloaded sooner after a key

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------

proc baseUrl(u: string): string =
  result = u.strip
  if result.len > 0 and not result.endsWith("/"): result.add "/"

# ----------------------------------------------------------------------------
# HTTP
# ----------------------------------------------------------------------------

proc splitToken*(url: string): tuple[url, token: string] =
  ## `http://host/t/<token>/<rest>` as `http://host/<rest>` and the token,
  ## which goes in a header; any other URL as it is, with no token.
  result.url = url
  let host = url.find("://")
  if host < 0: return
  let path = url.find('/', host + 3)
  if path < 0 or not url.continuesWith("/t/", path): return
  let stop = url.find('/', path + 3)
  if stop < 0: return (url[0 .. path], url[path + 3 .. ^1])
  (url[0 ..< path] & url[stop .. ^1], url[path + 3 ..< stop])

proc sendRequest(client: AsyncHttpClient; url: string; meth: HttpMethod; body: JsonNode): Future[HttpResult] {.async.} =
  let to = splitToken(url)
  let headers = newHttpHeaders({"Content-Type": "application/json"})
  if to.token.len > 0: headers["Authorization"] = "Bearer " & to.token
  let r = await client.request(to.url, httpMethod = meth, body = (if body != nil: $body else: ""),
                               headers = headers)
  let b = await r.body
  return HttpResult(code: r.code.int, body: b)

proc httpRequest(base, path: string; meth = HttpGet; body: JsonNode = nil;
                 timeoutMs = 5000): HttpResult =
  ## A request to the app at `base`, waited for (at most `timeoutMs`). The
  ## loop's dispatcher runs meanwhile, so an app on the same loop (tests)
  ## answers it.
  if base.len == 0: return HttpResult(err: "no URL for the questions app")
  let client = newAsyncHttpClient(maxRedirects = 0)
  defer: client.close()
  let f = client.sendRequest(base & path, meth, body)
  try:
    if not waitFor f.withTimeout(timeoutMs):
      return HttpResult(err: "no answer in " & $(timeoutMs div 1000) & " s")
    if f.failed: return HttpResult(err: f.readError.msg)
    result = f.read
  except CatchableError as e:
    result = HttpResult(err: e.msg)

proc request(c: AskClient; path: string; meth = HttpGet; body: JsonNode = nil): HttpResult =
  httpRequest(c.url, path, meth, body, c.requestTimeoutMs)

proc jsonOf(r: HttpResult): JsonNode =
  try:
    result = parseJson(r.body)
  except CatchableError:
    result = nil
  if result != nil and result.kind != JObject: result = nil

proc errorOf(r: HttpResult; what: string): string =
  ## What a failed request says, for the error row.
  if r.code == 0: return what & " failed: could not reach the questions app (" & r.err & ")"
  let j = r.jsonOf
  let msg = if j != nil and j{"error"}.getStr.len > 0: j{"error"}.getStr
            else: r.body.strip[0 ..< min(120, r.body.strip.len)]
  what & " failed: " & msg & " (HTTP " & $r.code & ")"

# ----------------------------------------------------------------------------
# The page: the question's own directory, or a private copy
# ----------------------------------------------------------------------------

proc mirrorQuestion(c: AskClient; rec: JsonNode): QuestionDir =
  ## A private copy of a question the app serves but `<dir>` does not hold:
  ## its composed page as a `custom_form` (the app maps the answer), its
  ## thread and its referenced files. Raises `StoreError`.
  if c.mirrorRoot.len == 0:
    c.mirrorRoot = getTempDir() / ("fasthtml-ask-client-" & $getCurrentProcessId())
  let dir = c.mirrorRoot / c.id
  removeDir(dir)
  createDir(dir / "files")
  var req = rec{"request"}
  req = if req != nil and req.kind == JObject: req.copy else: %*{"id": c.id}
  req["id"] = %c.id
  req["type"] = %"custom_form"
  req["html_entry"] = %"index.html"
  writeFile(dir / "request.json", $req)
  writeFile(dir / "index.html", rec{"html"}.getStr)
  var thread = ""
  if rec{"comments"} != nil:
    for m in rec["comments"]: thread.add $m & "\n"
  writeFile(dir / "comments.jsonl", thread)
  if rec{"files"} != nil:
    for f in rec["files"]:
      if not f{"available"}.getBool: continue
      let src = f{"src"}.getStr
      if not isValidRefSrc(src): continue
      let r = c.request(f{"url"}.getStr)
      if r.code == 200: writeFile(dir / src, r.body)
  Store(root: c.mirrorRoot).loadQuestionAt(c.id, dir)

proc loadContent(c: AskClient; rec: JsonNode): Question =
  ## The question's page for `rec`, reloaded only when it changed.
  let (_, dir) = c.store.locateQuestion(c.id)
  let thread = rec{"comments"}
  let key = dir & "|" & rec{"page_key"}.getStr & "|" & $rec{"revision"}.getInt & "|" &
            (if dir.len > 0: statStamp(dir / "request.json") & statStamp(dir / "comments.jsonl")
             else: $(if thread != nil: thread.len else: 0) & ":" & $rec{"html"}.getStr.len)
  let old = c.core.find(c.id)
  if old != nil and key == c.contentKey: return old
  try:
    let qd = if dir.len > 0: c.store.loadQuestionAt(c.id, dir)
             elif rec{"html"} != nil: c.mirrorQuestion(rec)
             else: return nil
    result = loadPage(qd)
    if old != nil: result.reloads = old.reloads + 1
    c.contentKey = key
  except StoreError, OSError, IOError:
    c.core.sayError("Could not load " & c.id & ": " & getCurrentExceptionMsg())
    result = old

# ----------------------------------------------------------------------------
# What the pane shows
# ----------------------------------------------------------------------------

proc fullBanner(c: AskClient; text, bg: string): Line = fullBanner(text, bg, c.view.h.cols)

proc setOverrides(c: AskClient; rec: JsonNode; q: Question) =
  ## The mirror ranks nothing, but the title row shows the session's
  ## priority: take the app's resolution of it.
  var o = PriorityOverrides(raw: newJObject())
  let p = parsePriority(rec.jstr("session_priority"))
  if p.isSome:
    case rec.jstr("session_priority_source")
    of "by_session":
      if q.request.ahSessionId.len > 0: o.bySession[q.request.ahSessionId] = p.get
    of "by_asker":
      if q.request.asker.len > 0: o.byAsker[q.request.asker] = p.get
    else: discard
  c.core.overrides = o

proc touch(c: AskClient) =
  inc c.lock.epoch
  c.core.changed()

proc applyRecord*(c: AskClient; rec: JsonNode) =
  ## Show `rec` (`api/question/<id>`, or the offline lookup).
  c.record = rec
  let prev = c.status
  c.status = rec.jstr("status")
  let offline = c.conn == ccOffline
  let lk = c.lock
  lk.banner = @[]
  lk.lead = @[]
  lk.values = nil
  lk.readOnly = true
  lk.headerNote = case c.conn
                  of ccLive: "● live"
                  of ccConnecting: "● connecting…"
                  of ccOffline: "● offline (read from disk)"
  var q: Question = nil
  if c.status != "not_found": q = c.loadContent(rec)
  # The other questions of `among` stay: their half-filled forms with them.
  c.core.questions.keepItIf(it.id != c.id)
  if q != nil: c.core.questions.add q
  c.core.current = c.id
  if q != nil: c.setOverrides(rec, q)
  if offline: c.core.held.clear()
  elif c.status != "pending": c.core.held.del c.id
  case c.status
  of "pending":
    if offline:
      lk.banner = c.fullBanner("OFFLINE — the questions app is not reachable (" & c.connWhy &
                               "); showing " & c.dir & " read-only, retrying", OfflineBg)
      lk.readOnlyWhy = "Offline: the questions app is not running or not reachable; nothing can be sent from here now."
    else:
      lk.readOnly = false
      if rec{"held"}.getBool:
        let d = rec{"draft"}
        let rem = rec{"remaining_ms"}.getInt(int(c.core.undoWindow * 1000)) -
                  int((c.clock() - c.recordAt) * 1000)
        c.core.held[c.id] = HeldSend(id: c.id, values: (if d != nil: d{"values"} else: newJObject()),
                                     response: newJObject(), comment: (if d != nil: d{"comment"}.getStr else: ""),
                                     surface: sfTui, deadline: c.clock() + rem.float / 1000)
      else:
        c.core.held.del c.id
        let d = rec{"draft"}
        if d != nil and d.kind == JObject and d.hasKey("epoch"):
          c.core.drafts[c.id] = Draft(values: d{"values"}, comment: d{"comment"}.getStr,
                                      epoch: d{"epoch"}.getInt)
  of "answered", "withdrawn", "triage":
    let rv = recordView(rec, c.view.h.cols, mine = c.sentHere, hasPage = q != nil)
    lk.banner = rv.banner
    lk.lead = rv.lead
    lk.values = rv.values
    lk.readOnlyWhy = rv.why
    let d = rec{"delivery"}
    if c.status == "answered" and d != nil and d.jstr("status") == "failed" and prev == "pending":
      c.core.sayError("The answer to " & c.id & " is written, but its delivery failed: " & d.jstr("detail"))
  else:
    lk.banner = c.fullBanner("✗ QUESTION NOT FOUND: " & c.id, NotFoundBg)
    lk.lead = @[plainLine("")]
    for l in wrapText("No question " & c.id & " in " & c.dir &
                      " (queue, resolved, withdrawn, triage)" &
                      (if c.conn == ccOffline: "." else: " or on the questions app."),
                      c.view.h.cols - 4):
      lk.lead.add plainLine("  " & l, TextStyle(bold: true))
    if rec.jstr("problem").len > 0 and rec.jstr("problem") != "no such question":
      lk.lead.add plainLine("  " & rec.jstr("problem"), TextStyle(fg: Muted))
    lk.lead.add plainLine("")
    lk.lead.add plainLine("  [q / Ctrl+Q to close]", TextStyle(fg: "bright_cyan", bold: true))
    lk.readOnlyWhy = "There is no question " & c.id & "."
  if c.status == "answered" and prev != "answered":
    c.answeredAt = c.clock()
    c.nextDeliveryPoll = c.clock() + DeliveryPollSecs
  c.touch()

# ----------------------------------------------------------------------------
# Prev / Next within `among`
# ----------------------------------------------------------------------------

proc isOpen(c: AskClient; id: string): bool =
  ## Still a question to show: not answered from here and, once the app has
  ## said which are pending, among those.
  id notin c.done and (not c.sawState or c.entries.hasKey(id))

proc neighbour(c: AskClient; delta: int; unheld = false): string =
  ## The next (previous) open question of `among`, wrapping; "" when there
  ## is no other. `unheld`: skip the ones whose answer is being sent.
  let n = c.among.len
  let at = c.among.find(c.id)
  if n == 0 or at < 0: return ""
  for k in 1 ..< n:
    let id = c.among[floorMod(at + k * delta, n)]
    if c.isOpen(id) and not (unheld and (id in c.heldThere or c.core.held.hasKey(id))): return id

proc place(c: AskClient) =
  ## "3/17" in the header.
  if c.among.len == 0: return
  c.lock.total = 0
  c.lock.position = 0
  for id in c.among:
    if not c.isOpen(id): continue
    inc c.lock.total
    if id == c.id: c.lock.position = c.lock.total

proc park(c: AskClient): Parked =
  Parked(record: c.record, contentKey: c.contentKey, entryKey: c.entryKey, q: c.core.find(c.id),
         sentHere: c.sentHere, recordAt: c.recordAt)

proc unpark(c: AskClient; id: string; p: Parked) =
  c.id = id
  c.record = p.record
  c.contentKey = p.contentKey
  c.entryKey = p.entryKey
  c.sentHere = p.sentHere
  c.recordAt = p.recordAt

proc fresh(c: AskClient; id: string): bool =
  ## Whether the record held for `id` is what the app has now.
  c.parked.hasKey(id) and c.parked[id].record != nil and c.sawState and
    c.parked[id].entryKey.len > 0 and c.entries.getOrDefault(id) == c.parked[id].entryKey

# ----------------------------------------------------------------------------
# The connection
# ----------------------------------------------------------------------------

proc readUrlFile(c: AskClient): string =
  if c.urlFromOption: return c.url
  try: baseUrl(readFile(c.dir / "url").splitLines()[0])
  except IOError, OSError, IndexDefect: ""

proc goOffline(c: AskClient; why: string) =
  ## The app cannot be reached: read the directory itself, read-only.
  c.conn = ccOffline
  c.connWhy = why
  c.nextRetry = c.clock() + RetrySecs
  if c.sseSock != nil:
    try: c.sseSock.close() except CatchableError: discard
    c.sseSock = nil
  c.applyRecord(questionRecord(c.store, c.id))

proc refresh*(c: AskClient): bool =
  ## Fetch `api/question/<id>` and show it; false (and offline) when the app
  ## did not answer.
  inc c.fetches
  let r = c.request("api/question/" & encodeUrl(c.id, usePlus = false))
  let j = r.jsonOf
  if r.code == 0 or j == nil or j{"status"}.getStr.len == 0:
    c.goOffline(if r.code == 0: r.err elif r.code in [401, 403]: "the URL was refused (HTTP " & $r.code & ")"
                else: "HTTP " & $r.code)
    return false
  if c.conn == ccOffline: c.conn = ccConnecting
  c.recordAt = c.clock()
  c.applyRecord(j)
  true

proc showQuestion*(c: AskClient; id: string) =
  ## Put `id` on screen: at once when it was fetched ahead and the app has
  ## not changed it since, else as the app gives it now.
  if id == c.id: return
  c.parked[c.id] = c.park()
  let ready = c.conn == ccLive and c.fresh(id)
  c.unpark(id, c.parked.getOrDefault(id))
  c.lock.id = id
  c.status = ""
  c.unpainted = true
  c.view.leaveQuestion()
  if not ready: c.entryKey = c.entries.getOrDefault(id)
  if ready: c.applyRecord(c.record)
  elif c.conn == ccOffline: c.applyRecord(questionRecord(c.store, id))
  else: discard c.refresh()
  c.place()

proc step*(c: AskClient; delta: int) =
  let id = c.neighbour(delta)
  if id.len > 0: c.showQuestion(id)
  else: c.core.say("There is no other open question in this list (q: back to the list)")

proc moveOn(c: AskClient) =
  ## After a Send: the next question without an answer; the last one closes
  ## the pane.
  let title = (let q = c.core.find(c.id); if q != nil: q.title else: c.id)
  let id = c.neighbour(1, unheld = true)
  if id.len == 0:
    c.view.quitRequested = true
    return
  c.showQuestion(id)
  c.core.say("✓ Sent: " & title)

proc preload(c: AskClient) =
  ## One small step of getting the neighbours ready, while the operator does
  ## nothing: fetch a record, or parse its page and draw its pictures.
  if c.among.len < 2 or c.conn != ccLive or not c.sawState: return
  if c.ahead != nil:
    if not c.ahead.finished:
      if c.clock() - c.aheadAt > AheadTimeoutSecs: c.ahead = nil   # its reply is ignored
      return
    if c.clock() - c.lastEvent < IdleSecs: return    # parsing and drawing wait for a pause
    let f = c.ahead
    let id = c.aheadId
    c.ahead = nil
    if f.failed or id == c.id: return
    let j = f.read.jsonOf
    if f.read.code != 200 or j == nil or j{"status"}.getStr != "pending":
      # Not to be asked for again until the app says something new about it.
      c.parked[id] = Parked(entryKey: c.entries.getOrDefault(id))
      return
    # Parse and draw it as itself, then come back.
    let here = c.park()
    let me = c.id
    var p = c.parked.getOrDefault(id)
    p.record = j
    p.recordAt = c.aheadAt
    # A question whose files have to be fetched too is only parsed when shown.
    let (_, dir) = c.store.locateQuestion(id)
    if dir.len > 0 or j{"files"} == nil or j["files"].len == 0:
      c.unpark(id, p)
      try:
        let q = c.loadContent(j)
        if q != nil:
          c.core.questions.keepItIf(it.id != id)
          c.core.questions.add q
          c.view.warm(q)
        p = c.park()
      except CatchableError: discard     # said when it is shown
      finally: c.unpark(me, here)
    p.entryKey = c.aheadKey
    c.parked[id] = p
    inc c.preloads
    return
  if c.clock() - c.lastEvent < IdleSecs: return
  for id in [c.neighbour(1, unheld = true), c.neighbour(1), c.neighbour(-1)]:
    if id.len == 0 or c.fresh(id): continue
    let key = c.entries.getOrDefault(id)
    if key.len == 0 or c.parked.hasKey(id) and c.parked[id].entryKey == key: continue
    c.aheadId = id
    c.aheadKey = key
    c.aheadAt = c.clock()
    let client = newAsyncHttpClient(maxRedirects = 0)
    c.ahead = client.sendRequest(c.url & "api/question/" & encodeUrl(id, usePlus = false), HttpGet, nil)
    c.ahead.addCallback(proc() = client.close())
    return

proc readSse(c: AskClient; sock: AsyncSocket) {.async.} =
  ## The app's event stream: each `event: state` (and countdown `tick`)
  ## payload is queued for `pump` (nothing is applied from inside the
  ## dispatcher).
  let to = splitToken(c.url)
  let u = parseUri(to.url)
  let port = if u.port.len > 0: Port(parseInt(u.port)) else: Port(80)
  await sock.connect(u.hostname, port)
  let path = (if u.path.len > 0: u.path else: "/") & "api/events"
  await sock.send("GET " & path & " HTTP/1.1\r\nHost: " & u.hostname & ":" & $port.int &
                  "\r\nAccept: text/event-stream\r\nCache-Control: no-store\r\n" &
                  (if to.token.len > 0: "Authorization: Bearer " & to.token & "\r\n" else: "") & "\r\n")
  let status = await sock.recvLine(maxLength = 4096)
  if " 200 " notin status & " ":
    raise newException(IOError, "event stream refused: " & status.strip)
  while true:
    let h = await sock.recvLine(maxLength = 65536)
    if h.len == 0: raise newException(IOError, "event stream closed")
    if h == "\c\L": break
  var event = ""
  var data = ""
  while true:
    let l = await sock.recvLine(maxLength = 64 * 1024 * 1024)
    if l.len == 0: raise newException(IOError, "event stream closed")
    if l == "\c\L":
      if event == "state" and data.len > 0: c.states.add data
      elif event == "tick" and data.len > 0: c.ticks.add data
      event = ""
      data = ""
    elif l.startsWith("event:"): event = l[6 .. ^1].strip
    elif l.startsWith("data:"):
      var d = l[5 .. ^1]
      if d.startsWith(" "): d = d[1 .. ^1]
      if data.len > 0: data.add "\n"
      data.add d

proc openStream(c: AskClient) =
  c.sseSock = newAsyncSocket()
  c.sseFut = c.readSse(c.sseSock)

proc connect*(c: AskClient) =
  ## Find the app and show the question from it; offline when it is away.
  c.url = c.readUrlFile()
  if c.url.len == 0:
    c.goOffline("no " & c.dir / "url: the questions app is not running on this directory")
    return
  c.conn = ccConnecting
  c.minVersion = 0               # another run of the app counts from the start
  if c.refresh():
    c.conn = ccLive
    c.openStream()
    c.applyRecord(c.record)        # the header says live

proc entryKey(e: JsonNode): string =
  $(%*[e{"page_key"}, e{"comments_key"}, e{"held"}, e{"draft_epoch"}, e{"revision"}, e{"files"},
       e{"session_priority"}, e{"effective_priority"}, e{"boosted"}, e{"priority_explanation"}])

proc applyState(c: AskClient; s: JsonNode) =
  ## A state pushed by the app: errors are shown here too (FHA-AREQ15); the
  ## question is fetched again only when its entry changed or it left.
  if s{"version"}.getInt < c.minVersion: return
  let e = s{"error"}
  if e != nil and e.kind == JObject and e{"id"}.getInt > 0 and e{"id"}.getInt != c.serverError:
    c.serverError = e{"id"}.getInt
    c.core.sayError(e{"message"}.getStr)
  var mine: JsonNode = nil
  c.entries.clear()
  c.heldThere.clear()
  if s{"questions"} != nil:
    for q in s["questions"]:
      if q{"id"}.getStr == c.id: mine = q
      if c.among.len > 0:
        c.entries[q{"id"}.getStr] = entryKey(q)
        if q{"held"}.getBool: c.heldThere.incl q{"id"}.getStr
  c.sawState = s{"questions"} != nil
  if c.among.len > 0:
    # A Send of another question that was written, or cancelled elsewhere.
    var over: seq[string] = @[]
    for id in c.core.held.keys:
      if id != c.id and id notin c.heldThere: over.add id
    for id in over: c.core.held.del id
    let total = c.lock.total
    c.place()
    if c.lock.total != total: c.core.changed()
  if mine != nil:
    let key = entryKey(mine)
    if key != c.entryKey or c.status != "pending":
      c.entryKey = key
      discard c.refresh()
    if c.core.held.hasKey(c.id) and s{"held"} != nil:
      for h in s["held"]:
        if h{"id"}.getStr == c.id:
          c.core.held[c.id].deadline = c.clock() + h{"remaining_ms"}.getInt.float / 1000
  else:
    c.entryKey = ""
    if c.status == "pending": discard c.refresh()

proc pump*(c: AskClient) =
  ## Apply what the app pushed, notice a lost stream, retry the app while
  ## offline, and follow a fresh answer's delivery. Call from the loop.
  let now = c.clock()
  if c.sseFut != nil and c.sseFut.finished:
    let why = if c.sseFut.failed: c.sseFut.readError.msg else: "the event stream ended"
    c.sseFut = nil
    c.states.setLen(0)
    c.ticks.setLen(0)
    c.sawState = false
    c.parked.clear()
    c.goOffline(why)
  if c.conn == ccOffline and now >= c.nextRetry:
    c.nextRetry = now + RetrySecs
    c.connect()
  if c.ticks.len > 0:
    # The countdown of a held send: its remaining time, nothing else.
    let last = c.ticks[^1]
    c.ticks.setLen(0)
    try:
      let t = parseJson(last)
      if c.core.held.hasKey(c.id) and t{"held"} != nil:
        for h in t["held"]:
          if h{"id"}.getStr == c.id:
            c.core.held[c.id].deadline = c.clock() + h{"remaining_ms"}.getInt.float / 1000
    except CatchableError: discard
  if c.states.len > 0:
    let last = c.states[^1]
    c.states.setLen(0)
    try:
      let s = parseJson(last)
      if s.kind == JObject: c.applyState(s)
    except CatchableError:
      c.core.sayError("An update from the questions app could not be read")
  if c.conn == ccLive and c.status == "answered" and now >= c.nextDeliveryPoll and
     now - c.answeredAt < DeliveryPollWindow:
    c.nextDeliveryPoll = now + DeliveryPollSecs
    let d = if c.record != nil: c.record{"delivery"} else: nil
    if d == nil or d.jstr("status") == "pending": discard c.refresh()
  c.preload()

# ----------------------------------------------------------------------------
# Actions, sent to the app
# ----------------------------------------------------------------------------

proc remoteFor(c: AskClient): AskRemote =
  AskRemote(
    submit: proc(id: string; values: JsonNode; comment: string): SubmitResult =
      let body = %*{"response": values, "comment": comment, "tab": true, "current": id,
                    "seen": [id], "history": [], "keep_current": true, "surface": "tui"}
      if id == c.id and c.record != nil and c.record{"page_key"} != nil:
        body["page_key"] = c.record["page_key"]
        if c.record{"revision"} != nil: body["revision"] = c.record["revision"]
      let r = c.request("api/questions/" & encodeUrl(id, usePlus = false) & "/answer", HttpPost, body)
      let j = r.jsonOf
      case r.code
      of 202:
        let held = j != nil and j{"status"}.getStr == "held"
        c.sentHere = true
        c.lastSent = id
        if j != nil: c.minVersion = max(c.minVersion, j{"state", "version"}.getInt)
        if c.among.len > 0:
          c.goOn = true
          if not held:
            c.done.incl id
            c.core.drafts.del id
            return SubmitResult(status: ssCommitted)
        if held:
          var rem = c.core.undoWindow
          if j{"undo_window_secs"} != nil: rem = j{"undo_window_secs"}.getFloat(rem)
          c.core.undoWindow = rem
          c.core.held[id] = HeldSend(id: id, values: values, response: values, comment: comment,
                                     surface: sfTui, deadline: c.clock() + rem)
          c.core.drafts.del id
          c.core.changed()
          SubmitResult(status: ssHeld)
        else:
          discard c.refresh()
          SubmitResult(status: ssCommitted)
      of 400:
        if j != nil and j{"reason"}.getStr == "empty_choice":
          SubmitResult(status: ssEmptyChoice, message: j{"error"}.getStr)
        else:
          SubmitResult(status: ssBadValues, message: r.errorOf("Send"))
      of 422:
        var missing: seq[string] = @[]
        if j != nil and j{"missing"} != nil:
          for m in j["missing"]: missing.add m.getStr
        SubmitResult(status: ssMissingRequired, missing: missing, message: j{"error"}.getStr)
      of 409:
        if j != nil and j{"reason"}.getStr == "stale":
          discard c.refresh()
          return SubmitResult(status: ssBadValues,
            message: "The question was changed meanwhile; nothing was sent. This is the new version.")
        SubmitResult(status: ssAlreadyHeld, message: "an answer to this question is already being sent")
      else:
        let msg = r.errorOf("Send")
        c.core.sayError(msg)
        if r.code == 404: discard c.refresh()
        SubmitResult(status: ssBadValues, message: msg),
    undo: proc(id: string): Option[HeldSend] =
      let target = if id.len > 0: id
                   elif c.among.len > 0 and c.lastSent.len > 0: c.lastSent
                   else: c.id
      let r = c.request("api/questions/" & encodeUrl(target, usePlus = false) & "/undo", HttpPost,
                        %*{"tab": true})
      let j = r.jsonOf
      if r.code != 200 or j == nil:
        if r.code != 409: c.core.sayError(r.errorOf("Cancel send"))
        else: c.core.say("Nothing is being sent for " & target)
        return none(HeldSend)
      let d = j{"draft"}
      let h = HeldSend(id: target, values: (if d != nil: d{"values"} else: newJObject()),
                       comment: (if d != nil: d{"comment"}.getStr else: ""), surface: sfTui)
      c.core.held.del target
      c.core.drafts[target] = Draft(values: h.values, comment: h.comment, epoch: c.core.version + 1)
      c.sentHere = false
      if target != c.id:
        c.backTo = target
        c.parked.del target            # fetched again: it is not being sent any more
      c.core.say("Cancelled sending the answer to " & target)
      some(h),
    comment: proc(id, text: string): CommentResult =
      let r = c.request("api/comment", HttpPost, %*{"id": id, "text": text, "surface": "tui"})
      let j = r.jsonOf
      if r.code == 200 and j != nil:
        discard c.refresh()
        c.core.say("Sent a message about " & id)
        return CommentResult(ok: true, commentId: j{"comment_id"}.getStr)
      let msg = r.errorOf("Send message")
      c.core.sayError(msg)
      CommentResult(message: msg),
    setPriority: proc(id, level: string): PriorityResult =
      let r = c.request("api/priority", HttpPost, %*{"id": id, "priority": level, "surface": "tui"})
      if r.code == 200:
        discard c.refresh()
        return PriorityResult(status: psOk)
      let msg = r.errorOf("Priority")
      c.core.sayError(msg)
      PriorityResult(status: (if r.code == 404: psUnknownQuestion elif r.code == 409: psNoSession
                              elif r.code == 400: psBadLevel else: psWriteFailed), message: msg))

# ----------------------------------------------------------------------------
# A partial id on the command line (FHA-AREQ26)
# ----------------------------------------------------------------------------

type
  ClientIdResolution* = object
    id*: string                  ## the question to open ("" when ambiguous or invalid)
    query*: string               ## the id, or part of one, the argument names
    problem*: string             ## not an id at all
    candidates*: seq[ResolveMatch]  ## more than one question matches: these (at most 20)
    total*: int                  ## how many match
    fromApp*: bool               ## the app answered (else `<dir>` was read)

proc matchFromJson(j: JsonNode): ResolveMatch =
  ResolveMatch(id: jstr(j, "id"), status: jstr(j, "status"), title: jstr(j, "title"),
               originLabel: jstr(j, "origin_label"), createdAt: jstr(j, "created_at"),
               updatedAt: jstr(j, "updated_at"), effectivePriority: jstr(j, "effective_priority"))

proc resolveClientId*(opts: ClientOptions; timeoutMs = 5000): ClientIdResolution =
  ## What `fasthtml-ask client <id-or-partial>` opens: the one question the
  ## argument names — a whole id, a URL, or any part of an id (`2230a1`) —
  ## asked of the app (`GET api/questions/resolve`), else read from `<dir>`.
  ## A part no question has is opened as given (the pane says it is not
  ## found); a part several questions share is `candidates`.
  let (q, _) = idQuery(opts.id)
  result.query = q
  if not isValidId(q):
    result.problem = "not a question id: " & opts.id.strip
    return
  var base = baseUrl(opts.url)
  if base.len == 0 and opts.dir.len > 0:
    base = try: baseUrl(readFile(absolutePath(opts.dir) / "url").splitLines()[0])
           except IOError, OSError, IndexDefect: ""
  var matches: seq[ResolveMatch] = @[]
  var exact = false
  let r = httpRequest(base, "api/questions/resolve?q=" & encodeUrl(opts.id.strip, usePlus = false),
                      timeoutMs = timeoutMs)
  let j = r.jsonOf
  if r.code == 200 and j != nil and j{"matches"} != nil and j["matches"].kind == JArray:
    result.fromApp = true
    exact = j{"exact"}.getBool
    result.total = j{"total_matches"}.getInt
    for m in j["matches"]: matches.add matchFromJson(m)
  else:
    let local = resolveQuestionId(Store(root: absolutePath(opts.dir)), opts.id)
    exact = local.exact
    result.total = local.total
    matches = local.matches
  if exact or result.total == 1 and matches.len == 1: result.id = matches[0].id
  elif result.total == 0: result.id = q
  else: result.candidates = matches

proc ambiguityReport*(r: ClientIdResolution): string =
  ## What `client` prints (to stderr, exit 2) when the part names several
  ## questions: one line each, the id first.
  result = r.query & " matches " & $r.total & " questions; name one of them:"
  var w = 0
  for m in r.candidates: w = max(w, m.id.len)
  for m in r.candidates:
    result.add "\n  " & m.id & spaces(w - m.id.len) & "  " & m.status &
               spaces(max(0, 9 - m.status.len)) & "  " & m.title
  if r.total > r.candidates.len:
    result.add "\n  … and " & $(r.total - r.candidates.len) & " more"

# ----------------------------------------------------------------------------
# Construction and the loop
# ----------------------------------------------------------------------------

proc newAskClient*(h: TerminalTestHarness; opts: ClientOptions;
                   gfx = GraphicsConfig(tier: gtAsciiFallback, cellW: DefaultCellW, cellH: DefaultCellH);
                   clock: proc(): float {.closure.} = nil): AskClient =
  ## A client pane drawing into `h`. Call `connect`, then `pump`,
  ## `handleEvent` and `paint` from the loop.
  let root = absolutePath(opts.dir)
  result = AskClient(id: opts.id, dir: root, store: Store(root: root),
                     url: baseUrl(opts.url), urlFromOption: opts.url.strip.len > 0,
                     clock: (if clock != nil: clock else: monoSeconds),
                     requestTimeoutMs: 5000, conn: ccConnecting)
  let c = result
  result.drawnAt = -GraceSecs
  result.core = newAskCore(result.store, 15, nil, result.clock)
  result.core.remote = c.remoteFor()
  result.core.current = opts.id
  result.lock = ClientLock(id: opts.id, readOnly: true)
  result.view = newAskTui(h, result.core, "", root, gfx, opts.caps)
  result.view.lock = result.lock
  if opts.among.len > 0:
    result.among = opts.among.deduplicate
    if opts.id notin result.among: result.among.insert(opts.id, 0)
    result.lock.onStep = proc(delta: int) = c.step(delta)
    c.place()

proc isMove(ev: TerminalEvent): bool =
  let k = ev.key.key.toLowerAscii
  (modCtrl in ev.key.modifiers and k in ["n", "p", "q", "c"]) or k in ["ctrl+n", "ctrl+p", "ctrl+q", "ctrl+c"] or
    (modAlt in ev.key.modifiers and k in ["left", "right"]) or k in ["alt+left", "alt+right"]

proc tooEarly(c: AskClient; ev: TerminalEvent): bool =
  ## Input meant for the question that was on screen before this one: a
  ## second `Ctrl+S`, or what was typed while a Send was on its way, must
  ## never answer a question the operator has not seen. Nothing but moving on
  ## counts before it is drawn; no Send, Enter or click right after.
  if c.among.len == 0 or ev.kind notin {ekKey, ekMouseDown, ekPaste}: return false
  if ev.kind == ekKey and ev.isMove: return false
  if c.unpainted: return true
  if c.clock() - c.drawnAt >= GraceSecs: return false
  if ev.kind != ekKey: return true
  let k = ev.key.key.toLowerAscii
  k in ["enter", "return", "ctrl+s", "ctrl+o"] or (modCtrl in ev.key.modifiers and k in ["s", "o"])

proc handleEvent*(c: AskClient; ev: TerminalEvent) =
  c.lastEvent = c.clock()
  if c.tooEarly(ev): return
  let wasLeaving = c.leaving
  c.leaving = false
  c.view.handleEvent(ev)
  if c.backTo.len > 0:
    let id = c.backTo
    c.backTo = ""
    c.showQuestion(id)
  if c.goOn:
    c.goOn = false
    c.moveOn()
  elif c.view.quitRequested and c.among.len > 0 and not wasLeaving:
    let n = c.view.unsent
    if n > 0:
      c.view.quitRequested = false
      c.leaving = true
      c.view.message = "Not sent yet: what you typed or chose in " &
        (if n == 1: "1 question" else: $n & " questions") & ". Press the key again to leave without it."
  if ev.kind == ekResize and c.record != nil:
    c.applyRecord(c.record)        # the card is wrapped to the new width

proc paint*(c: AskClient) =
  c.view.paint()
  if c.unpainted:
    c.unpainted = false
    c.drawnAt = c.clock()

proc quitRequested*(c: AskClient): bool = c.view.quitRequested
proc screenText*(c: AskClient): seq[string] = c.view.screenText

proc close*(c: AskClient) =
  if c.sseSock != nil:
    try: c.sseSock.close() except CatchableError: discard
    c.sseSock = nil
  if c.mirrorRoot.len > 0:
    try: removeDir(c.mirrorRoot) except OSError: discard

var gClientQuit {.volatile.}: cint = 0

proc onClientSignal(sig: cint) {.noconv.} = gClientQuit = sig

proc runClient*(opts: ClientOptions; gfx: GraphicsConfig) =
  ## Run the pane until `q` / `Ctrl+Q` / a quit signal. The app is never
  ## stopped or told anything about it.
  let size = try: terminalSize() except OSError: (cols: 100, rows: 30)
  let h = newTerminalTestHarness(size.cols, size.rows)
  h.clearBytesEmitted()
  let drv = newPosixDriver(size.cols, size.rows)
  drv.start()
  var sa = Sigaction()
  sa.sa_handler = onClientSignal
  discard sigemptyset(sa.sa_mask)
  for s in [SIGINT, SIGTERM, SIGHUP]: discard sigaction(s, sa, nil)
  let c = newAskClient(h, opts, gfx)
  var lastPaint = 0.0
  try:
    c.connect()
    var dirty = true
    while gClientQuit == 0 and not c.quitRequested:
      # A key waits for this to return: short while the operator goes
      # through a list.
      let nap = if c.among.len == 0: 50 elif c.clock() - c.lastEvent < ActiveSecs: 10 else: 25
      try: poll(nap)
      except ValueError: sleep(nap)
      for ev in drv.readEvents():
        c.handleEvent(ev)
        dirty = true
        if ev.kind == ekResize: drv.resize(ev.resize.cols, ev.resize.rows)
        if c.view.pendingOutput.len > 0:
          drv.writeRaw(c.view.pendingOutput)
          c.view.pendingOutput = ""
      let v0 = c.core.version
      c.pump()
      if c.core.version != v0: dirty = true
      let now = monoSeconds()
      if c.view.playing.pid > 0 and now - lastPaint >= 0.5: dirty = true
      if dirty or (c.view.needsPaint and now - lastPaint >= 0.25):
        c.paint()
        let bytes = h.bytesEmitted
        h.clearBytesEmitted()
        if bytes.len > 0:
          drv.writeRaw(bytes)
          drv.flushPending()
        lastPaint = now
        dirty = false
  finally:
    c.view.shutdownMedia()
    drv.stop()
    c.close()
