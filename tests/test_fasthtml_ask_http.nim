## test_fasthtml_ask_http — the web surface of FastHTML Ask (spec
## docs/fasthtml-ask.md, "The web surface").
##
## One process: the server and the core run on this test's asyncdispatch
## loop, and the HTTP client talks to them over real loopback sockets. The
## state directory, the question files and the notify hook are real. The
## clock is the `FakeClock` stand-in (fasthtml_ask_fixtures.nim) so the undo window
## can be stepped without sleeping.
##
## falsifying_mutation: remove the token comparison in `handle` — the
##   401/403 checks fail.
## falsifying_mutation: call `commit` from `AskCore.submit` regardless of
##   the window — "answer POST is held" fails (the file appears at once).
## falsifying_mutation: drop `missingRequired` from `submit` — the 422
##   check fails.
## vacuity_guard: the held answer file is checked absent before expiry
##   and present after it, on the same path.

import std/[unittest, asyncdispatch, asyncnet, httpclient, json, os, strutils, net, options, sequtils]
import isonim_tui
import isonim_tui/fasthtml/ask/[store, core, notify, server, tui]
import ./fasthtml_ask_fixtures

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  base: string            ## http://127.0.0.1:<port>

proc start(name: string; hook = ""; token = "secret-token"): Fixture =
  result.dir = freshDir(name)
  discard addQuestion(result.dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  let qdir = addQuestion(result.dir, "q-002", "Cache size", createdAt = "2026-12-16T10:01:00Z")
  createDir(qdir / "assets")
  writeFile(qdir / "assets" / "chart.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>")
  result.clock = newFakeClock()
  let runner = if hook.len > 0: newNotifyRunner(hook, timeoutSecs = 20) else: nil
  result.core = newAskCore(initStore(result.dir), 15, runner, result.clock.fn)
  result.core.rescan()
  result.server = newAskServer(result.core, "127.0.0.1", 0, token)
  asyncCheck result.server.serve()
  result.base = "http://127.0.0.1:" & $result.server.port.int

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

type Resp = object
  code: int
  body: string
  headers: HttpHeaders

proc call(url: string; meth = HttpGet; body = ""): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = meth, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  Resp(code: r.code.int, body: waitFor r.body, headers: r.headers)

proc settle(f: Fixture) =
  ## Let the core commit and the hooks finish, running the loop meanwhile.
  for _ in 0 ..< 500:
    f.core.tick()
    f.server.pump()
    if f.core.notify == nil or not f.core.notify.busy: break
    poll(10)
  f.core.tick()

suite "FastHTML Ask: the web surface":
  test "the kit is served without a token; everything else needs it":
    let f = start("token")
    defer: f.stop()
    let css = call(f.base & "/api/v1/feedback-kit.css")
    check css.code == 200
    check ".ah-compare" in css.body
    check call(f.base & "/api/v1/feedback-client.js").body.contains("ah.feedback.v1")
    check call(f.base & "/api/v1/feedback-portable-subset.json").code == 200
    check call(f.base & "/").code == 401
    check call(f.base & "/api/state").code == 401
    check call(f.base & "/t/wrong-token/api/state").code == 403
    check call(f.base & "/t/secret-token-x/").code == 403
    check call(f.base & "/?t=nope").code == 403
    let redirect = call(f.base & "/?t=secret-token")
    check redirect.code == 303
    check redirect.headers["location"] == "/t/secret-token/"
    let shell = call(f.base & "/t/secret-token/")
    check shell.code == 200
    check "FastHTML Ask" in shell.body
    check f.server.baseUrl.endsWith(":" & $f.server.port.int & "/t/secret-token/")

  test "question pages and their files are served with the CSP":
    let f = start("pages")
    defer: f.stop()
    let t = f.base & "/t/secret-token"
    let page = call(t & "/q/q-001/")
    check page.code == 200
    check "Retry budget" in page.body
    let csp: string = page.headers["content-security-policy"]
    check "form-action 'none'" in csp
    check csp.endsWith("script-src 'self'")    # portable: no inline script
    # The kit, relative to the page.
    check call(t & "/q/q-001/feedback-client.js").code == 200
    check call(t & "/q/q-001/feedback-kit.css").code == 200
    # A file of the question's directory.
    let svg = call(t & "/q/q-002/assets/chart.svg")
    check svg.code == 200
    check svg.headers["content-type"] == "image/svg+xml"
    # Escapes and private files are refused.
    check call(t & "/q/q-002/../q-001/index.html").code == 404
    check call(t & "/q/q-002/%2e%2e/q-001/index.html").code == 404
    check call(t & "/q/q-002/request.json").code == 404
    check call(t & "/q/q-404/").code == 404

  test "an answer POST is held, can be undone, and commits after the window":
    let marker = freshDir("http-hook") / "ran"
    let f = start("answer", hook = "printf '%s' \"$FASTHTML_ASK_ID\" > " & quoteShell(marker) & "; echo ok")
    defer: f.stop()
    let t = f.base & "/t/secret-token"
    # Missing a required field: 422, nothing held.
    let bad = call(t & "/api/questions/q-001/answer", HttpPost,
                   $(%*{"response": {"budget": nil, "alert": true, "why": ""}}))
    check bad.code == 422
    check parseJson(bad.body)["missing"] == %*["Retries"]
    # Held.
    let held = call(t & "/api/questions/q-001/answer", HttpPost,
                    $(%*{"response": {"budget": 4, "alert": false, "why": "web"}, "comment": "c1"}))
    check held.code == 202
    let st = parseJson(held.body)["state"]
    check parseJson(held.body)["status"].getStr == "held"
    require st["held"].len == 1
    check st["held"][0]["id"].getStr == "q-001"
    check st["current"]["id"].getStr == "q-002"      # moved on
    check f.core.isHeld("q-001")                     # the shared state the TUI draws
    check call(t & "/api/questions/q-001/answer", HttpPost,
               $(%*{"response": {"budget": 4}})).code == 409
    f.clock.advance(5)
    f.settle()
    check not fileExists(f.dir / "answers" / "q-001.json")
    # Undo restores the draft, writes nothing.
    let undone = call(t & "/api/questions/q-001/undo", HttpPost, "{}")
    check undone.code == 200
    let uj = parseJson(undone.body)
    check uj["draft"]["values"]["why"].getStr == "web"
    check uj["draft"]["comment"].getStr == "c1"
    check uj["state"]["current"]["id"].getStr == "q-001"
    check uj["state"]["current"]["draft"]["values"]["budget"].getInt == 4
    f.clock.advance(30)
    f.settle()
    check not fileExists(f.dir / "answers" / "q-001.json")
    check call(t & "/api/undo", HttpPost, "{}").code == 409
    # Answer again and let it expire.
    check call(t & "/api/questions/q-001/answer", HttpPost,
               $(%*{"response": {"budget": 6, "alert": true, "why": ""}})).code == 202
    f.clock.advance(15.5)
    f.settle()
    let ans = parseFile(f.dir / "answers" / "q-001.json")
    check ans["surface"].getStr == "web"
    check ans["response"]["budget"].getInt == 6
    check eventsNamed(f.dir, "question.answered").len == 1
    check readFile(marker) == "q-001"
    check eventsNamed(f.dir, "notify.delivered").len == 1
    let state = parseJson(call(t & "/api/state").body)
    check state["total"].getInt == 1
    check state["pending"].getInt == 1

  test "select moves the shared current question":
    let f = start("select")
    defer: f.stop()
    let t = f.base & "/t/secret-token"
    check f.core.current == "q-001"
    check call(t & "/api/select", HttpPost, $(%*{"id": "q-002"})).code == 200
    check f.core.current == "q-002"
    check call(t & "/api/select", HttpPost, $(%*{"id": "nope"})).code == 404

  test "server-sent events push every change":
    let f = start("sse")
    defer: f.stop()
    let sock = newAsyncSocket()
    waitFor sock.connect("127.0.0.1", f.server.port)
    waitFor sock.send("GET /t/secret-token/api/events HTTP/1.1\r\nHost: x\r\n\r\n")
    proc readEvent(): JsonNode =
      var data = ""
      while true:
        let fut = sock.recvLine()
        while not fut.finished:
          f.server.pump()
          poll(10)
        let line = fut.read
        if line.startsWith("data: "): data = line[6 .. ^1]
        elif line == "\r\n" or line == "" and data.len > 0:
          if data.len > 0: return parseJson(data)
    var first = readEvent()
    check first["current"]["id"].getStr == "q-001"
    f.core.next()                 # a change from the other surface
    let second = readEvent()
    check second["current"]["id"].getStr == "q-002"
    check second["version"].getInt > first["version"].getInt
    sock.close()

  test "a new question file appears without a restart":
    let f = start("rescan")
    defer: f.stop()
    let t = f.base & "/t/secret-token"
    discard addQuestion(f.dir, "q-003", "Late arrival", createdAt = "2026-12-16T11:00:00Z")
    f.clock.advance(1)
    f.core.rescanIfDue()
    check parseJson(call(t & "/api/state").body)["total"].getInt == 3
    check call(t & "/q/q-003/").code == 200

  test "--no-token serves at / as well":
    let f = start("notoken", token = "")
    defer: f.stop()
    check call(f.base & "/api/state").code == 200
    check call(f.base & "/q/q-001/").code == 200

  test "a web answer shows in the terminal of the same process":
    let f = start("tui-sync")
    defer: f.stop()
    let view = newAskTui(newTerminalTestHarness(100, 30), f.core, f.server.baseUrl, f.dir)
    view.paint()
    check "1/2" in view.screenText[0]
    check "2 pending" in view.screenText[0]
    let t = f.base & "/t/secret-token"
    check call(t & "/api/questions/q-001/answer", HttpPost,
               $(%*{"response": {"budget": 4, "alert": true, "why": ""}})).code == 202
    check view.needsPaint
    view.paint()
    check "1 pending · 1 sending" in view.screenText[0]
    check not view.screenText.anyIt("Undo" in it)     # no button for it (FHA-AREQ14)
    check "Cache size" in view.screenText[1]
    # Undo from the web: the terminal shows the question again, unheld.
    check call(t & "/api/undo", HttpPost, "{}").code == 200
    view.paint()
    check "Retry budget" in view.screenText[1]
    check "sending" notin view.screenText[0]

  test "a question cannot replace the kit's client with its own script":
    let f = start("kit-wins")
    defer: f.stop()
    writeFile(f.dir / "queue" / "q-001" / "feedback-client.js", "window.evil = 1;")
    let js = call(f.base & "/t/secret-token/q/q-001/feedback-client.js")
    check js.code == 200
    check "window.evil" notin js.body
    check "ah.feedback.v1" in js.body

  test "an entry page that is a symlink out of the question is not served":
    let dir = freshDir("symlink-entry")
    let outside = dir / "secret.txt"
    writeFile(outside, "TOP-SECRET")
    let qdir = addQuestion(dir, "q-link", "Link", html = "")
    createSymlink(outside.replace(".txt", ".html"), qdir / "index.html")
    writeFile(outside.replace(".txt", ".html"), "<p>TOP-SECRET</p>")
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let server = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck server.serve()
    defer: server.close()
    let page = call("http://127.0.0.1:" & $server.port.int & "/t/tok/q/q-link/")
    check page.code == 200
    check "TOP-SECRET" notin page.body
    check not core.find("q-link").portable

  test "an entry page in a subdirectory is served at its own path":
    let f = start("subdir-entry")
    defer: f.stop()
    let qdir = addQuestion(f.dir, "q-sub", "Sub", html = "",
                           extra = %*{"html_entry": "pages/main.html"})
    createDir(qdir / "pages")
    writeFile(qdir / "pages" / "main.html", "<p>in pages</p>")
    writeFile(qdir / "pages" / "style.txt", "relative")
    f.core.rescan()
    let t = f.base & "/t/secret-token/q/q-sub/"
    let r = call(t)
    check r.code == 302
    check r.headers["location"] == "pages/main.html"
    check "in pages" in call(t & "pages/main.html").body
    check call(t & "pages/style.txt").body == "relative"

  test "without a token, only loopback host names are served":
    let f = start("rebinding", token = "")
    defer: f.stop()
    let c = newAsyncHttpClient(maxRedirects = 0)
    defer: c.close()
    let r = waitFor c.request(f.base & "/api/state",
                              headers = newHttpHeaders({"Host": "attacker.example:" & $f.server.port.int}))
    check r.code.int == 403
    check call(f.base & "/api/state").code == 200
