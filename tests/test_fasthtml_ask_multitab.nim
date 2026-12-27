## test_fasthtml_ask_multitab — question URLs and independent browser tabs
## (docs/fasthtml-ask.md, "Question URLs and tabs").
##
## One process: the core and the server run on this test's asyncdispatch
## loop and the HTTP client talks to them over real loopback sockets; the
## state directories and question files are real. Only the clock is the
## `FakeClock` stand-in (fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `server.handle` drop `qSuffix` from the bootstrap
##   redirects — "the bootstrap redirects keep q" fails.
## falsifying_mutation: in the `/question/<id>` route answer `base` without
##   `?q=` — "/question/<id> redirects to ?q=<id>" fails.
## falsifying_mutation: in `navRoute` call `s.core.next()` for a tab body —
##   "a tab's Next and Prev walk exactly as the terminal's" fails (current
##   moves).
## falsifying_mutation: in `AskCore.submit` drop the `if c.current == id`
##   guard — "a tab's Send of another question keeps current" fails.
## falsifying_mutation: in `undoRoute` always pass `selectInCore = true` —
##   "a tab's Undo restores the draft and keeps current" fails.
## vacuity_guard: the walk comparison first asserts the terminal's own walk
##   visits every question and differs from list order (the high question
##   is the newest), so equal sequences are not equal by accident; each
##   "current stays" case asserts the request was accepted (202 / 200) and
##   held / undid the other question.
## negative_control: the legacy `{}` bodies still move `current` (Next,
##   Undo without `tab`), so the tab form is what keeps it.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, sets, tables, options, algorithm]
import isonim_tui/fasthtml/ask/[store, core, server, question]
import ./fasthtml_ask_fixtures

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  base: string            ## http://127.0.0.1:<port>
  t: string               ## base & "/t/<token>" (or base without a token)

proc fourQuestions(dir: string) =
  ## Ranked H1, H2, N1, L1 — creation order is L1, N1, H1, H2, so rank and
  ## creation order differ.
  let mk = proc(id, title, at, session, prio: string) =
    discard addQuestion(dir, id, title, createdAt = at,
      extra = %*{"ah_session_id": session, "asker": "h:" & session, "session_priority": prio})
  mk("q-l1", "Low one", "2026-12-16T10:00:00Z", "s-l", "low")
  mk("q-n1", "Normal one", "2026-12-16T10:01:00Z", "s-n", "normal")
  mk("q-h1", "High one", "2026-12-16T10:02:00Z", "s-h1", "high")
  mk("q-h2", "High two", "2026-12-16T10:03:00Z", "s-h2", "high")

proc start(name: string; token = "tok-123"; setup: proc(dir: string) = fourQuestions): Fixture =
  result.dir = freshDir(name)
  setup(result.dir)
  result.clock = newFakeClock()
  result.core = newAskCore(initStore(result.dir), 15, nil, result.clock.fn)
  result.core.rescan()
  result.server = newAskServer(result.core, "127.0.0.1", 0, token)
  asyncCheck result.server.serve()
  result.base = "http://127.0.0.1:" & $result.server.port.int
  result.t = result.base & (if token.len > 0: "/t/" & token else: "")

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

type Resp = object
  code: int
  body: string
  headers: HttpHeaders

proc call(url: string; meth = HttpGet; body = ""; cookie = ""): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = meth, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json", "Cookie": cookie}))
  Resp(code: r.code.int, body: waitFor r.body, headers: r.headers)

proc json(r: Resp): JsonNode = parseJson(r.body)
proc location(r: Resp): string = r.headers.getOrDefault("location").toString

proc navSnapshot(c: AskCore): (string, seq[string], seq[string]) =
  var swept = toSeq(c.swept.items)
  swept.sort(system.cmp[string])
  (c.current, c.history, swept)

suite "FastHTML Ask: question URLs":
  test "/question/<id> redirects to ?q=<id>, with and without a token":
    let f = start("url-question")
    defer: f.stop()
    let r = call(f.t & "/question/q-n1")
    check r.code == 302
    check r.location == "/?q=q-n1"
    check call(f.t & "/?q=q-n1").location == "/?q=q-n1"
    let shell = call(f.base & "/?q=q-n1", cookie = f.server.cookieName & "=" & f.server.cookieValue)
    check shell.code == 200 and "<iframe id=\"frame\"" in shell.body
    check call(f.base & "/t/wrong/question/q-n1").code == 403
    check call(f.base & "/question/q-n1").code == 401
    # An id outside the pattern is never put into a Location.
    check call(f.t & "/question/a%20b").code == 404
    check call(f.t & "/question/..").code == 404
    let g = start("url-question-notoken", token = "")
    defer: g.stop()
    let r2 = call(g.base & "/question/q-h1")
    check r2.code == 302
    check r2.location == "/?q=q-h1"

  test "the bootstrap redirects keep q":
    let f = start("url-bootstrap")
    defer: f.stop()
    let a = call(f.base & "/?t=tok-123&q=q-l1")
    check a.code == 303
    check a.location == "/?q=q-l1"
    let b = call(f.base & "/t/tok-123?q=q-l1")
    check b.code == 303
    check b.location == "/?q=q-l1"
    # Without q they stay as they were (negative control).
    check call(f.base & "/?t=tok-123").location == "/"
    check call(f.base & "/t/tok-123").location == "/"
    check call(f.base & "/?t=tok-123&q=a%2Fb").code == 404
    check call(f.base & "/?t=nope&q=q-l1").code == 403

suite "FastHTML Ask: one question's JSON":
  test "GET /api/questions/<id> equals the state's current for the same question":
    let f = start("detail-equal")
    defer: f.stop()
    let c = f.core
    check c.current == "q-h1"
    check c.comment("q-n1", "Which cache?", sfWeb).ok
    check c.submit("q-n1", %*{"budget": 7, "alert": false, "why": "x"}, "note", sfWeb).status == ssHeld
    check c.current == "q-h1"                       # another question: current stays
    check c.undo("q-n1").isSome                     # the terminal's undo: selects it
    check c.current == "q-n1"
    let st = call(f.t & "/api/state").json
    let detail = call(f.t & "/api/questions/q-n1").json
    check st["current"]["id"].getStr == "q-n1"
    check detail == st["current"]
    for k in ["id", "title", "type", "portable", "held", "revision", "updated_at", "page_key",
              "reloads", "referenced_files", "referenced_files_rejected", "comments",
              "session_priority", "effective_priority", "priority_explanation", "draft"]:
      check detail.hasKey(k)
    check detail["draft"]["values"]["budget"].getInt == 7
    check detail["draft"]["comment"].getStr == "note"
    check detail["comments"].len == 1
    # A question that is not current is the same shape.
    let other = call(f.t & "/api/questions/q-h2").json
    check other["id"].getStr == "q-h2" and other["held"].getBool == false
    check not other.hasKey("draft")

  test "questions[] carries the change fields a tab watches":
    let f = start("change-fields")
    defer: f.stop()
    let c = f.core
    proc entry(id: string): JsonNode =
      for e in c.stateJson["questions"]:
        if e["id"].getStr == id: return e
    let e0 = entry("q-l1")
    check e0["page_key"].getStr == "q-l1:0" and e0["reloads"].getInt == 0
    check e0["comments_key"].getStr == "0:"
    check e0["draft_epoch"].getInt == 0
    let r = c.comment("q-l1", "hello", sfWeb)
    check r.ok
    check entry("q-l1")["comments_key"].getStr == "1:" & r.commentId
    check c.submit("q-l1", %*{"budget": 1, "alert": true, "why": ""}, "", sfWeb).status == ssHeld
    check entry("q-l1")["held"].getBool
    discard c.undo("q-l1", selectInCore = false)
    check entry("q-l1")["draft_epoch"].getInt > 0
    # An in-place edit bumps page_key.
    writeFile(f.dir / "queue" / "q-l1" / "index.html", SampleForm.replace("Retry budget", "Retry budget v2"))
    c.rescan()
    check entry("q-l1")["page_key"].getStr == "q-l1:1"

  test "a question that is not pending: 404 with answered, withdrawn or unknown":
    let f = start("detail-missing")
    defer: f.stop()
    let c = f.core
    check c.submit("q-h1", %*{"budget": 2, "alert": true, "why": ""}, "", sfWeb).status == ssHeld
    f.clock.advance(16)
    c.tick()
    check fileExists(f.dir / "answers" / "q-h1.json")
    let a = call(f.t & "/api/questions/q-h1")
    check a.code == 404
    let aj = a.json
    check aj["status"].getStr == "answered"
    check aj["id"].getStr == "q-h1"
    check aj["title"].getStr == "High one"
    check aj["answered_at"].getStr == parseFile(f.dir / "answers" / "q-h1.json")["answered_at"].getStr
    check aj.hasKey("error")
    createDir(f.dir / "withdrawn")
    moveDir(f.dir / "queue" / "q-l1", f.dir / "withdrawn" / "q-l1")
    c.rescan()
    let w = call(f.t & "/api/questions/q-l1")
    check w.code == 404
    check w.json["status"].getStr == "withdrawn"
    check w.json["title"].getStr == "Low one"
    let u = call(f.t & "/api/questions/q-none")
    check u.code == 404
    check u.json["status"].getStr == "unknown"
    check not u.json.hasKey("title")
    check call(f.t & "/api/questions/..").json["status"].getStr == "unknown"
    # A pending one is still 200 (negative control).
    check call(f.t & "/api/questions/q-n1").code == 200

suite "FastHTML Ask: a tab's own Next, Prev, Send and Undo":
  test "a tab's Next and Prev walk exactly as the terminal's, without moving it":
    # The terminal's own walk on one directory ...
    let ref0 = start("walk-ref")
    defer: ref0.stop()
    let rc = ref0.core
    check rc.submit("q-n1", %*{"budget": 3, "alert": true, "why": ""}, "", sfTui).status == ssHeld
    rc.current = "q-h1"
    var want: seq[string] = @[rc.current]
    for i in 0 ..< 6:
      rc.next()
      want.add rc.current
    for i in 0 ..< 3:
      rc.prev()
      want.add rc.current
    # vacuity: it reaches every unheld question and is not list order.
    check want.toHashSet >= ["q-h1", "q-h2", "q-l1"].toHashSet
    check "q-n1" notin want[0 .. 6]                 # held: skipped by Next
    check want[0 .. 3] != rc.questions.mapIt(it.id)[0 .. 3]
    # ... and a tab's on another, over HTTP, from the same start.
    let f = start("walk-tab")
    defer: f.stop()
    let c = f.core
    check c.submit("q-n1", %*{"budget": 3, "alert": true, "why": ""}, "", sfTui).status == ssHeld
    c.current = "q-l1"                              # the terminal is somewhere else
    c.history = @["q-h2"]
    c.swept = ["q-l1"].toHashSet
    let before = c.navSnapshot
    var tabCur = "q-h1"
    var seen = %*["q-h1"]
    var hist = newJArray()
    var got = @[tabCur]
    for (path, n) in [("next", 6), ("prev", 3)]:
      for i in 0 ..< n:
        let r = call(f.t & "/api/" & path, HttpPost,
                     $(%*{"tab": true, "current": tabCur, "seen": seen, "history": hist}))
        check r.code == 200
        let j = r.json
        tabCur = j["id"].getStr
        seen = j["seen"]
        hist = j["history"]
        check j["question"]["id"].getStr == tabCur
        check j["state"]["current"]["id"].getStr == "q-l1"
        got.add tabCur
    check got == want
    check c.navSnapshot == before                   # current, history, swept untouched
    # Bad bodies are refused.
    check call(f.t & "/api/next", HttpPost, $(%*{"tab": true, "seen": "q-1"})).code == 400
    check call(f.t & "/api/prev", HttpPost, $(%*{"tab": true, "history": [1]})).code == 400
    # negative control: the legacy body moves the terminal.
    check call(f.t & "/api/next", HttpPost, "{}").code == 200
    check c.current != "q-l1"

  test "a tab's Send of another question keeps current and returns next_id":
    let f = start("tab-send")
    defer: f.stop()
    let c = f.core
    check c.select("q-n1")                          # the terminal is not on the top question
    check c.topUnheld() == "q-h1"                   # vacuity: a move would be visible
    let r = call(f.t & "/api/questions/q-l1/answer", HttpPost,
                 $(%*{"response": {"budget": 4, "alert": true, "why": ""}, "comment": "c",
                      "tab": true, "current": "q-l1", "seen": ["q-l1"], "history": []}))
    check r.code == 202
    let j = r.json
    check c.isHeld("q-l1")
    check c.current == "q-n1"
    check j["next_id"].getStr == "q-h1"             # the top unheld question
    check j["history"] == %*["q-l1"]                # the tab's Prev reaches its Cancel send
    check j["seen"] == %*["q-h1", "q-l1"]
    check j["state"]["current"]["id"].getStr == "q-n1"
    # The legacy body for another question keeps current too (spec §8 Submit).
    check call(f.t & "/api/questions/q-h2/answer", HttpPost,
               $(%*{"response": {"budget": 4, "alert": true, "why": ""}})).code == 202
    check c.isHeld("q-h2") and c.current == "q-n1"
    # The terminal's own Send still moves on (negative control).
    check c.submit("q-n1", %*{"budget": 4, "alert": true, "why": ""}, "", sfTui).status == ssHeld
    check c.current == "q-h1"
    check c.history[^1] == "q-n1"
    check not fileExists(f.dir / "answers" / "q-l1.json")

  test "a tab's Undo restores the draft and keeps current":
    let f = start("tab-undo")
    defer: f.stop()
    let c = f.core
    check c.submit("q-l1", %*{"budget": 9, "alert": false, "why": "w"}, "cm", sfWeb).status == ssHeld
    check c.current == "q-h1"
    let r = call(f.t & "/api/questions/q-l1/undo", HttpPost, $(%*{"tab": true}))
    check r.code == 200
    check r.json["id"].getStr == "q-l1"
    check not c.isHeld("q-l1")
    check c.current == "q-h1"
    check c.drafts["q-l1"].values["budget"].getInt == 9
    let d = call(f.t & "/api/questions/q-l1").json
    check d["draft"]["values"]["budget"].getInt == 9 and d["draft"]["comment"].getStr == "cm"
    # Ctrl+Z from a tab (the latest held send), same rule.
    check c.submit("q-n1", %*{"budget": 1, "alert": false, "why": ""}, "", sfWeb).status == ssHeld
    check call(f.t & "/api/undo", HttpPost, $(%*{"tab": true})).code == 200
    check not c.isHeld("q-n1") and c.current == "q-h1"
    check call(f.t & "/api/undo", HttpPost, $(%*{"tab": true})).code == 409
    # negative control: without `tab` the terminal goes to it.
    check c.submit("q-n1", %*{"budget": 1, "alert": false, "why": ""}, "", sfWeb).status == ssHeld
    check call(f.t & "/api/undo", HttpPost, "{}").code == 200
    check c.current == "q-n1"
