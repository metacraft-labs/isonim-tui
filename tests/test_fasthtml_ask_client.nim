## test_fasthtml_ask_client — `GET /api/question/<id>` for every state and
## `fasthtml-ask client`, one question in a terminal pane beside the app
## (docs/fasthtml-ask.md, "One question in a pane of its own"; spec
## FHA-AREQ19).
##
## One process: the app's core and server run on this test's asyncdispatch
## loop, and the client — its mirror core, its real `AskTui` drawing into a
## headless harness — talks to that server over real loopback sockets
## (HTTP requests and the Server-Sent Events stream) after reading the URL
## from `<dir>/url`, as the real pane does. The state directories, question
## files, answers and events are real. Only the clock is the `FakeClock`
## stand-in (fasthtml_ask_fixtures.nim), shared by the app and the pane.
##
## falsifying_mutation: in `server.answer`, ignore `keep_current` (always
##   `moveCurrent = true`) — "a Send from the pane keeps the terminal's
##   current" fails (current moves to the next question).
## falsifying_mutation: in `lookup.lookupQuestion`, drop the `answered`
##   branch (an answered question reads as not_found) — "an answered
##   question: the record" and "the pane on an answered question" fail.
## falsifying_mutation: in `tui.build`, keep the page's submit buttons on a
##   recorded (read-only) view — "no Send button on an answered question"
##   fails.
## falsifying_mutation: in `client.applyState`, do not refresh when the
##   question leaves the state's list — "answered elsewhere shows live"
##   fails (the pane keeps the pending form).
## falsifying_mutation: in `server.recordRoute`, serve files of pending
##   questions only (`s.core.find`) — "the files of an answered question are
##   served" fails.
## falsifying_mutation: in `client.showQuestion`, take `ready = false`
##   always (fetch on every move) — "Ctrl+N shows the neighbour that was
##   loaded ahead, without a request" fails (`fetches` grows).
## falsifying_mutation: in `client.preload`, drop `c.view.warm(q)` — the
##   same case fails (`buildCount` grows with the key).
## falsifying_mutation: in `client.fresh`, do not compare the entry keys —
##   "a neighbour changed on the app is fetched anew" fails.
## falsifying_mutation: in `client.handleEvent`, drop the `moveOn` — "a Send
##   goes on to the next question at once" fails.
## falsifying_mutation: in `client.tooEarly`, return false — "a second
##   Ctrl+S before the next question was seen" fails (D is answered).
## falsifying_mutation: in `tui.currentView`, do not fill `kept` — "the app
##   away and back: what was typed is still there" fails.
## falsifying_mutation: in `client.applyState`, do not drop the held entries
##   of other questions — "a Send cancelled elsewhere" fails (the pane quits).
## falsifying_mutation: in `server.answer`, ignore `page_key` and `revision` — "a page
##   replaced under the operator" fails (the answer is written).
## falsifying_mutation: in `client.sendRequest` or `client.readSse`, request
##   the URL as given — "the token is sent in a header, never in the request
##   line" fails.
## vacuity_guard: every "stays" check first asserts the action happened
##   (the answer is held on the app, the file is written, the banner is
##   drawn), and the pane's screen is checked to show the pending form
##   before it is checked to show the answered card.
## negative_control: the same Send without `keep_current` (the browser
##   shell's body) still moves `current` off the question it sent, so the
##   flag is what keeps it.

import std/[unittest, asyncdispatch, asynchttpserver, httpclient, json, os, strutils, sequtils, options]
import isonim_tui/fasthtml/ask/[store, core, server, question, tui, client, lookup]
import isonim_tui/testing/harness
import isonim_tui/events
import ./fasthtml_ask_fixtures

const
  OptionsHtml = """<!doctype html><html><head><meta charset="utf-8"><title>Rollout</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Rollout</h1><p>Which rollout for the importer? See
<a class="ah-file-ref" href="files/plan.md#L2-L3">the plan</a>.</p>
<form class="ah-stack">
<fieldset data-ah-choice>
<label><input type="radio" name="answer" value="rolling"> Rolling</label>
<label><input type="radio" name="answer" value="blue-green"> Blue-green</label>
<label for="other">Other answer</label><input id="other" type="text" name="answer_other">
</fieldset>
<div class="ah-actions"><button data-ah-submit>Send</button></div>
</form></body></html>
"""
  A = "q-20261218T050000-aaaaaa"   ## pending, with a referenced file
  B = "q-20261218T050100-bbbbbb"   ## pending, the terminal's current
  C = "q-20261218T040000-cccccc"   ## answered
  W = "q-20261218T030000-dddddd"   ## withdrawn
  Unknown = "q-20991231T000000-ffffff"

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  t: string               ## the app's base URL, token included

proc withFile(dir, id: string) =
  createDir(dir / "files")
  writeFile(dir / "files" / "plan.md", "# Plan\nline two of the plan\nline three\n")
  let req = parseJson(readFile(dir / "request.json"))
  req["referenced_files"] = %*[{"id": "f-plan", "label": "docs/plan.md", "src": "files/plan.md",
                                "lines": [2, 3]}]
  writeFile(dir / "request.json", $req)

proc setup(dir: string) =
  withFile(addQuestion(dir, A, "Rollout for the importer", html = OptionsHtml,
                       createdAt = "2026-12-18T05:00:00Z"), A)
  discard addQuestion(dir, B, "Cache size", createdAt = "2026-12-18T05:01:00Z",
                      extra = %*{"session_priority": "high", "ah_session_id": "s-b", "asker": "h:b"})
  # C: answered by the app (its directory stays in queue/).
  withFile(addQuestion(dir, C, "Old question", html = OptionsHtml,
                       createdAt = "2026-12-18T04:00:00Z"), C)
  createDir(dir / "answers")
  writeFile(dir / "answers" / (C & ".json"), $(%*{"id": C, "answered_at": "2026-12-18T03:26:00.000Z",
    "surface": "tui", "response": {"answer": "blue-green", "answer_other": "after the freeze"},
    "values": {"answer": "blue-green", "answer_other": "after the freeze"},
    "comment": "ship it friday", "revision": 1}))
  # W: withdrawn by its asker (the asker moves the directory).
  let wdir = addQuestion(dir, W, "Withdrawn one", createdAt = "2026-12-18T03:00:00Z")
  createDir(dir / "withdrawn")
  moveDir(wdir, dir / "withdrawn" / W)
  writeFile(dir / "events.jsonl",
    $(%*{"ts": "2026-12-18T03:30:00Z", "event": "question.withdrawn", "id": W, "asker": "h:w",
         "manager": "", "ah_session_id": "", "answer_path": "",
         "detail": {"note": "asked the wrong team", "from": "queue"}}) & "\n")

proc start(name: string): Fixture =
  result.dir = freshDir(name)
  setup(result.dir)
  result.clock = newFakeClock()
  result.core = newAskCore(initStore(result.dir), 15, nil, result.clock.fn)
  result.core.rescan()
  discard result.core.select(B)              # the terminal shows B
  result.server = newAskServer(result.core, "127.0.0.1", 0, "tok-777")
  asyncCheck result.server.serve()
  result.t = "http://127.0.0.1:" & $result.server.port.int & "/t/tok-777/"
  writeFile(result.dir / "url", result.t & "\n")

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

type Resp = object
  code: int
  body: string

proc call(url: string; meth = HttpGet; body = ""): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = meth, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  Resp(code: r.code.int, body: waitFor r.body)

proc json(r: Resp): JsonNode = parseJson(r.body)

proc pane(f: Fixture; id: string; cols = 100; rows = 40): AskClient =
  let h = newTerminalTestHarness(cols, rows)
  result = newAskClient(h, ClientOptions(id: id, dir: f.dir), clock = f.clock.fn)
  result.connect()

proc settle(f: Fixture; c: AskClient; rounds = 30) =
  ## Run the loop: the server's handlers and pushes, the pane's stream.
  for _ in 0 ..< rounds:
    try: poll(5) except ValueError: discard
    f.core.tick()
    f.server.pump()
    if c != nil: c.pump()
  if c != nil: c.paint()

proc screen(c: AskClient): string =
  c.paint()
  c.screenText.join("\n")

proc waitScreen(f: Fixture; c: AskClient; needle: string; rounds = 200): bool =
  for _ in 0 ..< rounds:
    f.settle(c, 3)
    if needle in c.screen: return true
  false

proc key(c: AskClient; name: string; mods: set[Modifier] = {}) =
  c.handleEvent(keyEvent(name, mods))

suite "GET /api/question/<id>: every state":
  test "a pending question: the record, its page and its files":
    let f = start("rec-pending")
    defer: f.stop()
    let r = call(f.t & "api/question/" & A)
    check r.code == 200
    let j = r.json
    check j["status"].getStr == "pending"
    check j["title"].getStr == "Rollout for the importer"
    check j["held"].getBool == false
    check j["asker"].getStr == "host-a:window-1"
    check j["created_at"].getStr == "2026-12-18T05:00:00Z"
    check j["effective_priority"].getStr == "normal"
    check "Which rollout" in j["html"].getStr
    check j["files"].len == 1
    check j["files"][0]["url"].getStr == "api/question/" & A & "/files/plan.md"
    check j["page_key"].getStr.startsWith(A)
    check call(f.t & j["files"][0]["url"].getStr).body.contains("line two of the plan")

  test "an answered question: the record":
    let f = start("rec-answered")
    defer: f.stop()
    let r = call(f.t & "api/question/" & C)
    check r.code == 200
    let j = r.json
    check j["status"].getStr == "answered"
    check j["answered_at"].getStr == "2026-12-18T03:26:00.000Z"
    check j["surface"].getStr == "tui"
    check j["answer"]["response"]["answer"].getStr == "blue-green"
    check j["answer"]["values"]["answer_other"].getStr == "after the freeze"
    check j["answer"]["comment"].getStr == "ship it friday"
    check j["title"].getStr == "Old question"
    check j["delivery"]["status"].getStr == "pending"
    # The delivery, once the asking side records it.
    let fd = open(f.dir / "events.jsonl", fmAppend)
    fd.writeLine $(%*{"ts": "2026-12-18T03:27:00Z", "event": "notify.delivered", "id": C,
                      "detail": "tmux h:w1"})
    fd.close()
    let d = call(f.t & "api/question/" & C).json["delivery"]
    check d["status"].getStr == "delivered"
    check d["detail"].getStr == "tmux h:w1"

  test "the files and the page of an answered question are served":
    let f = start("rec-files")
    defer: f.stop()
    let r = call(f.t & "api/question/" & C & "/files/plan.md")
    check r.code == 200
    check "line two of the plan" in r.body
    check call("http://127.0.0.1:" & $f.server.port.int & f.server.pageBase(C)).body.contains("Which rollout")
    check call(f.t & "q/" & C & "/files/plan.md").code == 200
    # Not listed, or a traversal: refused.
    check call(f.t & "api/question/" & C & "/files/request.json").code == 404
    check call(f.t & "api/question/" & C & "/files/..%2Frequest.json").code == 404
    # It cannot be answered.
    check call(f.t & "api/questions/" & C & "/answer", HttpPost,
               $(%*{"response": {"answer": "rolling"}})).code == 404

  test "withdrawn, not found, an invalid id":
    let f = start("rec-others")
    defer: f.stop()
    let w = call(f.t & "api/question/" & W)
    check w.code == 200
    check w.json["status"].getStr == "withdrawn"
    check w.json["withdrawn_at"].getStr == "2026-12-18T03:30:00Z"
    check w.json["withdrawn_note"].getStr == "asked the wrong team"
    check w.json["location"].getStr == "withdrawn"
    let n = call(f.t & "api/question/" & Unknown)
    check n.code == 404
    check n.json["status"].getStr == "not_found"
    let bad = call(f.t & "api/question/a%20b")
    check bad.code == 404
    check bad.json["status"].getStr == "not_found"
    # A record lookup moves nothing.
    check f.core.current == B

  test "offline: the same record read from the directory alone":
    let f = start("rec-offline")
    defer: f.stop()
    let st = Store(root: f.dir)
    check questionRecord(st, A)["status"].getStr == "pending"
    check questionRecord(st, C)["status"].getStr == "answered"
    check questionRecord(st, C)["answer"]["comment"].getStr == "ship it friday"
    check questionRecord(st, W)["status"].getStr == "withdrawn"
    check questionRecord(st, Unknown)["status"].getStr == "not_found"

suite "fasthtml-ask client: one question in a pane":
  test "a pending question: live, the terminal's current untouched; a Send held and written":
    let f = start("pane-pending")
    defer: f.stop()
    let hist = f.core.history
    let c = f.pane(A)
    defer: c.close()
    f.settle(c)
    let s0 = c.screen
    check c.conn == ccLive
    check "● live" in s0
    check "Rollout for the importer" in s0
    check "( ) Blue-green" in s0
    check "[ Send Answer (^S) ]" in s0
    check f.core.current == B and f.core.history == hist    # no api/select
    # Choose Blue-green (Tab into the group, down, space) and send.
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    f.settle(c)
    check f.core.isHeld(A)                       # held on the app, not here
    check not fileExists(f.dir / "answers" / (A & ".json"))
    check f.core.current == B                    # the terminal stays on B
    check f.waitScreen(c, "This answer is being sent in")
    # The window passes on the app's clock: written, and the pane says so.
    f.clock.advance(16)
    check f.waitScreen(c, "✓ ANSWERED from this pane")
    let a = parseFile(f.dir / "answers" / (A & ".json"))
    check a["surface"].getStr == "tui"
    check a["response"]["answer"].getStr == "blue-green"
    check "Recorded Answer" in c.screen
    check f.core.current == B

  test "a Send from the pane keeps the terminal's current even on that question":
    let f = start("pane-keep-current")
    defer: f.stop()
    discard f.core.select(A)                     # the terminal shows A too
    let c = f.pane(A)
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    f.settle(c)
    check f.core.isHeld(A)
    check f.core.current == A
    # Negative control: the shell's body (no keep_current) moves it on.
    let g = start("pane-keep-current-nc")
    defer: g.stop()
    discard g.core.select(A)
    let r = call(g.t & "api/questions/" & A & "/answer", HttpPost,
                 $(%*{"response": {"answer": "rolling"}, "tab": true, "current": A}))
    check r.code == 202
    check g.core.current != A

  test "Cancel send from the pane restores the draft; nothing is written":
    let f = start("pane-undo")
    defer: f.stop()
    let c = f.pane(A)
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    f.settle(c)
    check f.core.isHeld(A)
    c.key("u")
    f.settle(c)
    check not f.core.isHeld(A)
    check f.core.current == B
    check f.waitScreen(c, "(•) Blue-green")
    check "[ Send Answer (^S) ]" in c.screen
    f.clock.advance(20)
    f.settle(c)
    check not fileExists(f.dir / "answers" / (A & ".json"))

  test "live over the event stream: a message, then answered elsewhere":
    let f = start("pane-live")
    defer: f.stop()
    let c = f.pane(A)
    defer: c.close()
    f.settle(c)
    check "[ Send Answer (^S) ]" in c.screen
    let fd = open(f.dir / "queue" / A / "comments.jsonl", fmAppend)
    fd.writeLine $(%*{"id": "c-1", "ts": "2026-12-18T05:10:00Z", "author": "agent", "text": "one more detail"})
    fd.close()
    f.core.rescan()
    check f.waitScreen(c, "one more detail")
    # Another surface answers it (a browser tab), the window passes.
    check f.core.submit(A, %*{"answer": "rolling"}, "", sfWeb).status == ssHeld
    f.clock.advance(16)
    check f.waitScreen(c, "✓ ALREADY ANSWERED")
    check "rolling" in c.screen
    check "[ Send Answer (^S) ]" notin c.screen

  test "an answered question: the banner, the recorded answer, the files; no Send":
    let f = start("pane-answered")
    defer: f.stop()
    let c = f.pane(C)
    defer: c.close()
    f.settle(c)
    let s = c.screen
    check "✓ ALREADY ANSWERED · " in s
    check "(tui)" in s
    check "Recorded Answer" in s
    check "blue-green" in s
    check "after the freeze" in s
    check "ship it friday" in s
    check "[Files (1)]" in s
    check "Which rollout" in s                   # the question below the card
    check "Send Answer" notin s
    check "Send Message" notin s
    # The page shows the recorded pick, read-only.
    check "(•) Blue-green" in s or f.waitScreen(c, "(•) Blue-green")
    c.key("s", {modCtrl})
    check "already answered" in c.screen
    check not f.core.isHeld(C)
    # The referenced files, read from the question's directory.
    c.key("f", {modCtrl})
    check "line two of the plan" in c.screen
    c.key("escape")
    check f.core.current == B

  test "withdrawn and not found: a clear banner, q and Ctrl+Q close":
    let f = start("pane-gone")
    defer: f.stop()
    let w = f.pane(W)
    defer: w.close()
    f.settle(w)
    check "⊘ WITHDRAWN" in w.screen
    check "asked the wrong team" in w.screen
    w.key("q")
    check w.quitRequested
    let n = f.pane(Unknown)
    defer: n.close()
    f.settle(n)
    let s = n.screen
    check "✗ QUESTION NOT FOUND: " & Unknown in s
    check "[q / Ctrl+Q to close]" in s
    check not n.quitRequested
    n.key("q", {modCtrl})
    check n.quitRequested

  test "the app away: the directory read-only, then live again":
    let f = start("pane-offline")
    let port = f.server.port.int
    f.stop()                                     # nothing listens there now
    let h = newTerminalTestHarness(110, 30)
    let c = newAskClient(h, ClientOptions(id: A, dir: f.dir), clock = f.clock.fn)
    defer: c.close()
    c.requestTimeoutMs = 2000
    c.connect()
    check c.conn == ccOffline
    let s = c.screen
    check "OFFLINE" in s
    check "offline (read from disk)" in s
    check "Rollout for the importer" in s
    check "Send Answer" notin s
    c.key("s", {modCtrl})
    check "Offline" in c.screen
    # The app comes back (another port): the pane finds it from <dir>/url.
    let core2 = newAskCore(initStore(f.dir), 15, nil, f.clock.fn)
    core2.rescan()
    let srv2 = newAskServer(core2, "127.0.0.1", 0, "tok-888")
    asyncCheck srv2.serve()
    defer: srv2.close()
    check srv2.port.int != port or true
    writeFile(f.dir / "url", "http://127.0.0.1:" & $srv2.port.int & "/t/tok-888/\n")
    f.clock.advance(3)
    var live = false
    for _ in 0 ..< 100:
      try: poll(5) except ValueError: discard
      srv2.pump()
      c.pump()
      if c.conn == ccLive:
        live = true
        break
    check live
    check "[ Send Answer (^S) ]" in c.screen
    check "● live" in c.screen

const
  D = "q-20261218T050200-eeeeee"   ## pending, the third of the list

proc startList(name: string; undo = 0.0): Fixture =
  ## The fixture with a third pending question and no undo window.
  result = start(name)
  result.core.undoWindow = undo
  discard addQuestion(result.dir, D, "Third of the list", createdAt = "2026-12-18T05:02:00Z")
  result.core.rescan()

proc paneAmong(f: Fixture; id: string; among: seq[string]): AskClient =
  result = newAskClient(newTerminalTestHarness(110, 40),
                        ClientOptions(id: id, dir: f.dir, among: among), clock = f.clock.fn)
  result.connect()

proc loadAhead(f: Fixture; c: AskClient; n: int) =
  ## The operator reads: the clock passes and the neighbours load.
  for _ in 0 ..< 100:
    if c.preloads >= n: break
    f.clock.advance(0.2)
    f.settle(c, 2)
  check c.preloads >= n

suite "fasthtml-ask client --among: next, previous, and on after a Send":
  test "Ctrl+N shows the neighbour that was loaded ahead, without a request; the form left keeps its choice":
    let f = startList("among-next")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, B, D])
    defer: c.close()
    f.settle(c)
    check "1/3" in c.screenText[0]
    check "◀ Prev ^P" in c.screenText[0] and "Next ^N ▶" in c.screenText[0]
    check "☰ List" in c.screenText[0]
    c.key("down")
    c.key(" ")
    check "(•) Blue-green" in c.screen
    f.loadAhead(c, 2)
    let n = c.fetches
    let built = c.view.buildCount
    c.key("n", {modCtrl})
    # Drawn by the key itself: neither the network nor the loop ran since,
    # and the page was laid out ahead.
    check "Cache size" in c.screen
    check "2/3" in c.screenText[0]
    check c.fetches == n
    check c.view.buildCount == built
    c.key("p", {modCtrl})
    check "Rollout for the importer" in c.screen
    check "(•) Blue-green" in c.screen
    c.key("p", {modCtrl})                        # wraps
    check "Third of the list" in c.screen
    check "3/3" in c.screenText[0]
    check c.fetches == n

  test "a Send goes on to the next question at once; the last one closes the pane":
    let f = startList("among-send")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    f.loadAhead(c, 1)
    let n = c.fetches
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    check fileExists(f.dir / "answers" / (A & ".json"))   # no undo window: written
    check "Third of the list" in c.screen
    check "✓ Sent: Rollout for the importer" in c.screen
    check "1/1" in c.screenText[0]
    check c.fetches == n
    check not c.quitRequested
    f.settle(c)
    check "Third of the list" in c.screen                # its own state event moves nothing
    let r = c.view.submitCurrent()
    check r.status == ssCommitted
    c.key("pagedown")
    check c.quitRequested
    check fileExists(f.dir / "answers" / (D & ".json"))

  test "with an undo window the pane goes on too, past the answer being sent":
    let f = startList("among-held", undo = 15)
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    check f.core.isHeld(A)
    check "Third of the list" in c.screen
    f.settle(c)
    f.clock.advance(16)
    f.settle(c)
    check fileExists(f.dir / "answers" / (A & ".json"))
    check "Third of the list" in c.screen

  test "a neighbour changed on the app is fetched anew; one answered elsewhere is passed over":
    let f = startList("among-stale")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, B, D])
    defer: c.close()
    f.settle(c)
    f.loadAhead(c, 2)
    let path = f.dir / "queue" / D / "request.json"
    var j = parseJson(readFile(path))
    j["title"] = %"Third, reworded"
    j["revision"] = %2
    writeFile(path, $j)
    f.core.rescan()
    check f.core.submit(B, %*{"budget": 4, "alert": true, "why": ""}).status == ssCommitted
    f.settle(c)
    check "1/2" in c.screenText[0]
    c.key("n", {modCtrl})
    check "Third, reworded" in c.screen

  test "q and Ctrl+K go back to the list; negative control: without --among nothing moves":
    let f = startList("among-back")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    check "back to list" in c.screen
    c.key("k", {modCtrl})
    check c.quitRequested
    let one = f.pane(A)
    defer: one.close()
    f.settle(one)
    check "Next" notin one.screenText[0]
    one.key("n", {modCtrl})
    check "Rollout for the importer" in one.screen
    check not one.quitRequested

  test "a second Ctrl+S before the next question was seen answers nothing; later it does":
    let f = startList("among-double")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    f.loadAhead(c, 1)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    c.key("s", {modCtrl})                        # the same batch: D was not drawn
    c.key("enter")
    check "Third of the list" in c.screen
    c.key("s", {modCtrl})                        # drawn a moment ago
    check fileExists(f.dir / "answers" / (A & ".json"))
    check not fileExists(f.dir / "answers" / (D & ".json"))
    check not c.quitRequested
    f.clock.advance(1)
    c.key("s", {modCtrl})
    check fileExists(f.dir / "answers" / (D & ".json"))
    check c.quitRequested

  test "a Send cancelled elsewhere: the pane comes back to that question instead of closing":
    let f = startList("among-cancel", undo = 15)
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    f.settle(c)
    check "Third of the list" in c.screen
    check f.core.undo(A).isSome                  # in the browser
    f.settle(c)
    f.clock.advance(1)
    c.key("s", {modCtrl})
    check f.core.isHeld(D)
    check not c.quitRequested
    f.settle(c)
    check "Rollout for the importer" in c.screen
    check "(•) Blue-green" in c.screen

  test "Ctrl+Z takes back the Send just made and shows that question":
    let f = startList("among-undo", undo = 15)
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("s", {modCtrl})
    check "Third of the list" in c.screen
    c.key("z", {modCtrl})
    check not f.core.isHeld(A)
    check "Rollout for the importer" in c.screen
    check "(•) Blue-green" in c.screen

  test "the app away and back: what was typed is still there":
    let f = startList("among-away")
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    c.requestTimeoutMs = 1000
    f.settle(c)
    c.key("down")
    c.key(" ")
    check "(•) Blue-green" in c.screen
    f.stop()
    for _ in 0 ..< 50:
      try: poll(5) except ValueError: discard
      c.pump()
      if c.conn == ccOffline: break
    check c.conn == ccOffline
    check "OFFLINE" in c.screen
    let srv2 = newAskServer(f.core, "127.0.0.1", 0, "tok-999")
    asyncCheck srv2.serve()
    defer: srv2.close()
    writeFile(f.dir / "url", "http://127.0.0.1:" & $srv2.port.int & "/t/tok-999/\n")
    f.clock.advance(3)
    for _ in 0 ..< 100:
      try: poll(5) except ValueError: discard
      srv2.pump()
      c.pump()
      if c.conn == ccLive: break
    check c.conn == ccLive
    check "(•) Blue-green" in c.screen

  test "leaving with something unsent takes the key twice":
    let f = startList("among-leave")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    c.key("q", {modCtrl})
    check not c.quitRequested
    check "Not sent yet" in c.screen
    c.key("n", {modCtrl})                        # another key: asked again next time
    check "Third of the list" in c.screen
    c.key("q", {modCtrl})
    check not c.quitRequested
    c.key("q", {modCtrl})
    check c.quitRequested

  test "a page replaced under the operator: the Send is refused and the new page shown":
    let f = startList("among-replaced")
    defer: f.stop()
    let c = f.paneAmong(A, @[A, D])
    defer: c.close()
    f.settle(c)
    c.key("down")
    c.key(" ")
    writeFile(f.dir / "queue" / A / "index.html", OptionsHtml.replace("Which rollout", "Which new rollout"))
    let path = f.dir / "queue" / A / "request.json"
    var j = parseJson(readFile(path))
    j["revision"] = %2
    writeFile(path, $j)
    f.core.rescan()                              # and no push has reached the pane
    c.key("s", {modCtrl})
    check not fileExists(f.dir / "answers" / (A & ".json"))
    let s = c.screen
    check "Which new rollout" in s
    check "nothing was sent" in s
    check "(•) Blue-green" in s

type Recorder = ref object
  ## Stands in for the app, because the app itself does not keep the
  ## requests: answers every request but the event stream's with the record
  ## the app gave for the question.
  http: AsyncHttpServer
  record: string
  seen: seq[tuple[path, query, auth: string]]

proc serve(r: Recorder) {.async.} =
  proc cb(req: asynchttpserver.Request) {.async, gcsafe.} =
    {.cast(gcsafe).}:
      r.seen.add (req.url.path, req.url.query, req.headers.getOrDefault("authorization").toString)
      if req.url.path == "/api/events": await req.respond(Http503, "")
      else: await req.respond(Http200, r.record)
  while true:
    if r.http.shouldAcceptRequest(): await r.http.acceptRequest(cb)
    else: await sleepAsync(5)

suite "fasthtml-ask client: the token":
  test "splitToken takes the token out of the app's URL and leaves any other URL alone":
    check splitToken("http://h:1/t/abc/") == ("http://h:1/", "abc")
    check splitToken("http://h:1/t/abc") == ("http://h:1/", "abc")
    check splitToken("http://[::1]:1/t/abc/api/state?q=1") == ("http://[::1]:1/api/state?q=1", "abc")
    for u in ["", "http://h:1", "http://h:1/", "http://h:1/api/question/t/t/x", "h/t/abc/"]:
      checkpoint(u)
      check splitToken(u) == (u, "")

  test "the token is sent in a header, never in the request line":
    let f = start("header-token")
    defer: f.stop()
    let r = Recorder(http: newAsyncHttpServer(), record: call(f.t & "api/question/" & A).body)
    r.http.listen(Port(0), "127.0.0.1")
    asyncCheck r.serve()
    writeFile(f.dir / "url", "http://127.0.0.1:" & $r.http.getPort.int & "/t/tok-777/\n")
    let c = f.pane(A)
    check f.waitScreen(c, "Which rollout")
    f.settle(c)
    c.close()
    check r.seen.anyIt(it.path == "/api/question/" & A)
    check r.seen.anyIt(it.path == "/api/events")
    for q in r.seen:
      checkpoint(q.path)
      check "tok-777" notin q.path & "?" & q.query
      check q.auth == "Bearer tok-777"
