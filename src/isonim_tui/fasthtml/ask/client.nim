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
## `q` (outside a text field) or `Ctrl+Q` closes the pane. The app keeps
## running, and a send still held there is still sent when its window ends.

import std/[asyncdispatch, asyncnet, httpclient, json, os, options, posix, strutils,
            tables, times, uri, sets]
from std/unicode import runes, `$`
import ../../drivers/posix_driver
import ../../events
import ../../testing/harness
import ../../text/width
from nim_termctl/posix_backend import terminalSize
import ../layout, ../graphics, ../capabilities
import ./store, ./core, ./question, ./lookup, ./tui

type
  ClientOptions* = object
    id*: string
    dir*: string             ## the state directory (its `url`, its files)
    url*: string             ## the app's URL; "" = read `<dir>/url`
    graphics*: GraphicsMode
    caps*: FastHtmlCapabilities  ## the add-ons the client registered (FHA-AREQ24)

  ClientConn* = enum
    ccConnecting = "connecting", ccLive = "live", ccOffline = "offline"

  AskClient* = ref object
    id*: string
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
  AnsweredBg = "#1f6b35"
  WithdrawnBg = "#7a5a12"
  NotFoundBg = "#a3283a"
  OfflineBg = "#5c4a1e"
  Muted = "bright_black"

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------

proc localTime*(ts: string): string =
  ## An RFC 3339 time as local `yyyy-MM-dd HH:mm`; the text itself when it
  ## cannot be read.
  if ts.len < 19: return ts
  var s = ts
  let dot = s.find('.', 19)
  if dot == 19:
    var e = dot + 1
    while e < s.len and s[e] in Digits: inc e
    s = s[0 ..< dot] & s[e .. ^1]
  if s.endsWith("Z"): s = s[0 ..< ^1] & "+00:00"
  try:
    let t = parse(s, "yyyy-MM-dd'T'HH:mm:sszzz")
    t.toTime.local.format("yyyy-MM-dd HH:mm")
  except CatchableError:
    ts

proc jstr(j: JsonNode; k: string): string =
  if j != nil and j.kind == JObject and j.hasKey(k) and j[k].kind == JString: j[k].str else: ""

proc valueText(v: JsonNode): string =
  ## A recorded value as the card shows it.
  if v == nil: return ""
  case v.kind
  of JString: v.str
  of JNull: ""
  of JBool: (if v.bval: "yes" else: "no")
  of JInt, JFloat: $v
  of JArray:
    var parts: seq[string] = @[]
    for e in v: parts.add valueText(e)
    parts.join(", ")
  of JObject: $v

proc wrapText(text: string; width: int): seq[string] =
  ## `text` cut into rows of at most `width` cells (paragraphs kept).
  let w = max(8, width)
  for para in text.replace("\t", "    ").splitLines:
    var row = ""
    var used = 0
    for ch in para.runes:
      let s = $ch
      let cw = displayWidth(s)
      if used + cw > w:
        result.add row
        row = ""
        used = 0
      row.add s
      used += cw
    result.add row
  if result.len == 0: result.add ""

proc baseUrl(u: string): string =
  result = u.strip
  if result.len > 0 and not result.endsWith("/"): result.add "/"

# ----------------------------------------------------------------------------
# HTTP
# ----------------------------------------------------------------------------

type HttpResult = object
  code: int                  ## 0: no answer (the error is in `err`)
  body: string
  err: string

proc request(c: AskClient; path: string; meth = HttpGet; body: JsonNode = nil): HttpResult =
  ## A request to the app, waited for (at most `requestTimeoutMs`). The
  ## loop's dispatcher runs meanwhile, so an app on the same loop (tests)
  ## answers it.
  if c.url.len == 0: return HttpResult(err: "no URL for the questions app")
  let client = newAsyncHttpClient(maxRedirects = 0)
  defer: client.close()
  proc go(): Future[HttpResult] {.async.} =
    let r = await client.request(c.url & path, httpMethod = meth,
                                 body = (if body != nil: $body else: ""),
                                 headers = newHttpHeaders({"Content-Type": "application/json"}))
    let b = await r.body
    return HttpResult(code: r.code.int, body: b)
  let f = go()
  try:
    if not waitFor f.withTimeout(c.requestTimeoutMs):
      return HttpResult(err: "no answer in " & $(c.requestTimeoutMs div 1000) & " s")
    if f.failed: return HttpResult(err: f.readError.msg)
    result = f.read
  except CatchableError as e:
    result = HttpResult(err: e.msg)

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

proc banner(text: string; bg: string): Line =
  @[Seg(text: " " & text & " ", style: TextStyle(bg: bg, fg: "bright_white", bold: true))]

proc fullBanner(c: AskClient; text, bg: string): Line =
  let w = max(10, c.view.h.cols)
  var t = " " & text
  if displayWidth(t) < w: t.add spaces(w - displayWidth(t))
  @[Seg(text: t, style: TextStyle(bg: bg, fg: "bright_white", bold: true))]

proc cardLines(c: AskClient; title: string; rows: seq[(string, string)]): seq[Line] =
  ## A framed card: `┏━ title`, one `┃ label  value` row per value (wrapped),
  ## `┗━`.
  let w = max(30, c.view.h.cols - 2)
  let frame = TextStyle(fg: "bright_green", bold: true)
  result.add @[Seg(text: " ┏━ ", style: frame), Seg(text: title, style: TextStyle(fg: "bright_white", bold: true)),
               Seg(text: " " & repeat("━", max(2, w - displayWidth(title) - 5)), style: frame)]
  var labelW = 0
  for (l, _) in rows: labelW = max(labelW, displayWidth(l))
  for (label, value) in rows:
    let shown = if value.strip.len > 0: value else: "—"
    let lines = wrapText(shown, w - labelW - 6)
    for i, l in lines:
      let lab = if i == 0: label & spaces(labelW - displayWidth(label)) else: spaces(labelW)
      result.add @[Seg(text: " ┃ ", style: frame), Seg(text: lab, style: TextStyle(fg: Muted, bold: true)),
                   Seg(text: "  " & l, style: TextStyle(fg: "bright_white"))]
  result.add @[Seg(text: " ┗" & repeat("━", max(2, w - 2)), style: frame)]
  result.add @[]

proc answerRows(rec: JsonNode): seq[(string, string)] =
  ## The Recorded Answer card's rows: the choice, the other answer, the
  ## comments, any other field, then who, when and the delivery.
  let a = rec{"answer"}
  let resp = if a != nil and a.kind == JObject: a{"response"} else: nil
  var seen = initHashSet[string]()
  if resp != nil and resp.kind == JObject:
    for (key, label) in [("answer", "Choice"), ("selectedOptions", "Choice"), ("text", "Answer"),
                         ("confirmed", "Confirmed"), ("acknowledged", "Acknowledged"),
                         ("answer_other", "Other answer"), ("comment", "Page comment")]:
      if resp.hasKey(key):
        result.add (label, valueText(resp[key]))
        seen.incl key
    for k, v in resp:
      if k notin seen: result.add (k, valueText(v))
  elif resp != nil and resp.kind != JNull:
    result.add ("Answer", valueText(resp))
  let comment = if a != nil and a.kind == JObject: a{"comment"}.getStr else: ""
  if comment.strip.len > 0: result.add ("Comment", comment)
  if result.len == 0: result.add ("Answer", "(no answer recorded)")
  var who = rec.jstr("surface")
  if rec.jstr("answered_by").len > 0: who = rec.jstr("answered_by") & (if who.len > 0: " · " & who else: "")
  result.add ("Answered", localTime(rec.jstr("answered_at")) & (if who.len > 0: "  (" & who & ")" else: ""))
  let d = rec{"delivery"}
  if d != nil and d.kind == JObject:
    let st = d.jstr("status")
    let text = case st
               of "delivered": "✓ delivered " & localTime(d.jstr("at"))
               of "failed": "⚠ FAILED " & localTime(d.jstr("at"))
               else: "not recorded yet"
    result.add ("Delivery", text & (if d.jstr("detail").len > 0: " — " & d.jstr("detail") else: ""))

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
  c.core.questions = (if q != nil: @[q] else: @[])
  c.core.current = c.id
  if q != nil: c.setOverrides(rec, q)
  if c.status != "pending" or offline:
    c.core.held.clear()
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
        let rem = rec{"remaining_ms"}.getInt(int(c.core.undoWindow * 1000))
        c.core.held[c.id] = HeldSend(id: c.id, values: (if d != nil: d{"values"} else: newJObject()),
                                     response: newJObject(), comment: (if d != nil: d{"comment"}.getStr else: ""),
                                     surface: sfTui, deadline: c.clock() + rem.float / 1000)
      else:
        c.core.held.del c.id
        let d = rec{"draft"}
        if d != nil and d.kind == JObject and d.hasKey("epoch"):
          c.core.drafts[c.id] = Draft(values: d{"values"}, comment: d{"comment"}.getStr,
                                      epoch: d{"epoch"}.getInt)
  of "answered":
    let mine = c.sentHere
    let surface = rec.jstr("surface")
    let head = (if mine: "✓ ANSWERED from this pane" else: "✓ ALREADY ANSWERED") & " · " &
               localTime(rec.jstr("answered_at")) & (if surface.len > 0: " (" & surface & ")" else: "")
    lk.banner = c.fullBanner(head, AnsweredBg)
    lk.lead = c.cardLines("Recorded Answer", answerRows(rec))
    let d = rec{"delivery"}
    if d != nil and d.jstr("status") == "failed" and prev == "pending":
      c.core.sayError("The answer to " & c.id & " is written, but its delivery failed: " & d.jstr("detail"))
    let a = rec{"answer"}
    if a != nil and a.kind == JObject:
      lk.values = (if a{"values"} != nil and a["values"].kind == JObject: a["values"]
                   elif a{"response"} != nil and a["response"].kind == JObject: a["response"]
                   else: nil)
    lk.readOnlyWhy = "This question is already answered; the recorded answer is above."
    if q != nil:
      lk.lead.add plainLine(" The question, as it was answered:", TextStyle(fg: Muted, bold: true))
      lk.lead.add @[]
  of "withdrawn":
    lk.banner = c.fullBanner("⊘ WITHDRAWN" & (if rec.jstr("withdrawn_at").len > 0:
                               " · " & localTime(rec.jstr("withdrawn_at")) else: "") &
                             " — its asker took it back; nothing can be sent", WithdrawnBg)
    var rows = @[("Withdrawn", localTime(rec.jstr("withdrawn_at")))]
    if rec.jstr("withdrawn_note").len > 0: rows.add ("Note", rec.jstr("withdrawn_note"))
    if rec.jstr("asker").len > 0: rows.add ("Asker", rec.jstr("asker"))
    lk.lead = c.cardLines("Withdrawn", rows)
    lk.readOnlyWhy = "This question was withdrawn by its asker; nothing can be sent."
  of "triage":
    lk.banner = c.fullBanner("IN TRIAGE — with its manager, not in the operator's queue", WithdrawnBg)
    lk.readOnlyWhy = "This question is with its manager (triage), not in your queue."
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
  let r = c.request("api/question/" & encodeUrl(c.id, usePlus = false))
  let j = r.jsonOf
  if r.code == 0 or j == nil or j{"status"}.getStr.len == 0:
    c.goOffline(if r.code == 0: r.err elif r.code in [401, 403]: "the URL was refused (HTTP " & $r.code & ")"
                else: "HTTP " & $r.code)
    return false
  if c.conn == ccOffline: c.conn = ccConnecting
  c.applyRecord(j)
  true

proc readSse(c: AskClient; sock: AsyncSocket) {.async.} =
  ## The app's event stream: each `event: state` (and countdown `tick`)
  ## payload is queued for `pump` (nothing is applied from inside the
  ## dispatcher).
  let u = parseUri(c.url)
  let port = if u.port.len > 0: Port(parseInt(u.port)) else: Port(80)
  await sock.connect(u.hostname, port)
  let path = (if u.path.len > 0: u.path else: "/") & "api/events"
  await sock.send("GET " & path & " HTTP/1.1\r\nHost: " & u.hostname & ":" & $port.int &
                  "\r\nAccept: text/event-stream\r\nCache-Control: no-store\r\n\r\n")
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
  let e = s{"error"}
  if e != nil and e.kind == JObject and e{"id"}.getInt > 0 and e{"id"}.getInt != c.serverError:
    c.serverError = e{"id"}.getInt
    c.core.sayError(e{"message"}.getStr)
  var mine: JsonNode = nil
  if s{"questions"} != nil:
    for q in s["questions"]:
      if q{"id"}.getStr == c.id: mine = q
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

# ----------------------------------------------------------------------------
# Actions, sent to the app
# ----------------------------------------------------------------------------

proc remoteFor(c: AskClient): AskRemote =
  AskRemote(
    submit: proc(id: string; values: JsonNode; comment: string): SubmitResult =
      let body = %*{"response": values, "comment": comment, "tab": true, "current": id,
                    "seen": [id], "history": [], "keep_current": true, "surface": "tui"}
      let r = c.request("api/questions/" & encodeUrl(id, usePlus = false) & "/answer", HttpPost, body)
      let j = r.jsonOf
      case r.code
      of 202:
        let held = j != nil and j{"status"}.getStr == "held"
        c.sentHere = true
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
        SubmitResult(status: ssAlreadyHeld, message: "an answer to this question is already being sent")
      else:
        let msg = r.errorOf("Send")
        c.core.sayError(msg)
        if r.code == 404: discard c.refresh()
        SubmitResult(status: ssBadValues, message: msg),
    undo: proc(id: string): Option[HeldSend] =
      let target = if id.len > 0: id else: c.id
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
  result.core = newAskCore(result.store, 15, nil, result.clock)
  result.core.remote = c.remoteFor()
  result.core.current = opts.id
  result.lock = ClientLock(id: opts.id, readOnly: true)
  result.view = newAskTui(h, result.core, "", root, gfx, opts.caps)
  result.view.lock = result.lock

proc handleEvent*(c: AskClient; ev: TerminalEvent) =
  c.view.handleEvent(ev)
  if ev.kind == ekResize and c.record != nil:
    c.applyRecord(c.record)        # the card is wrapped to the new width

proc paint*(c: AskClient) = c.view.paint()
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
      try: poll(50)
      except ValueError: sleep(50)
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
