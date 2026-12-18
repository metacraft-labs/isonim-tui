## test_fasthtml_ask_origin — the originating-session indicator (FHA-AREQ25,
## docs/fasthtml-ask.md "Where a question comes from").
##
## 1. The canonical `originLabel` / `originDetail` of `store.nim` over every
##    fallback tier and non-duplication rule, from `request.json` text as the
##    asking side writes it.
## 2. JSON parity: `asker`, `manager`, `ah_session_id` and `origin` are the
##    same in `stateJson().questions[]`, `current`, `GET /api/questions/<id>`
##    and `GET /api/question/<id>` (pending, held, answered, withdrawn,
##    triage), served by the real server on loopback sockets.
## 3. The terminal (`AskTui`, headless harness): row 2 reads `From <label>`
##    in bold bright cyan at 100 and 60 columns, with `type · id` moved off
##    the title rule; an error banner goes below it.
## 4. `fasthtml-ask client` (`AskClient` over the real server): the pane's
##    row 2 reads `From <label>` for pending, answered, withdrawn and triage
##    questions, above the record banner.
##
## Everything is real (files, server, sockets, renderer) except the clock
## (`FakeClock`, fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `core.questionDetailJson` drop
##   `result.addOrigin(q.request)` — "parity: pending" fails (`current` and
##   `GET /api/questions/<id>` lose `origin`).
## falsifying_mutation: in `lookup.recordJson` drop `result.addOrigin(req)`
##   — "parity: answered, withdrawn, triage" fails.
## falsifying_mutation: in `tui.paint` do not append `t.originLine` — the
##   terminal and client-pane tests fail (no `From` row 2).
## falsifying_mutation: in `store.originLabel` drop the ` (<pane_id>)` or the
##   ` · via <manager>` suffix — "tier 1" fails.
## vacuity_guard: each fixture's `request.json` is read back from disk and its
##   origin fields asserted non-empty before any label or screen is checked;
##   every screen check first asserts the question's title is drawn.
## negative_control: a question with no asker, manager, ah_session_id,
##   submitted_from or native_question has `origin.label == ""`, and its
##   terminal row 2 is not an origin row (the title rule keeps `type · id`).

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils]
import isonim_tui/cells
import isonim_tui/events
import isonim_tui/testing/harness
import isonim_tui/text/width
import isonim_tui/fasthtml/ask/[store, core, server, tui, client, lookup]
import ./fasthtml_ask_fixtures

proc req(fields: JsonNode): Request =
  ## A `request.json` as text, parsed as the store parses it.
  var j = %*{"id": "q-20261218T120000-abcdef", "title": "t", "type": "custom_form"}
  for k, v in fields: j[k] = v
  parseRequest($j, "q-20261218T120000-abcdef")

suite "originLabel / originDetail: the canonical origin":
  test "tier 1: the asker, its pane and a distinct manager":
    check req(%*{"asker": "host-a:window-1"}).originLabel == "host-a:window-1"
    check req(%*{"asker": "host-a:window-1",
                 "native_question": {"pane_id": "%7"}}).originLabel == "host-a:window-1 (%7)"
    check req(%*{"asker": "host-a:window-1", "manager": "manager-x"}).originLabel ==
      "host-a:window-1 · via manager-x"
    check req(%*{"asker": "host-a:window-1", "manager": "manager-x",
                 "native_question": {"host": "host-a", "window": "window-1", "pane_id": "%7"}}).originLabel ==
      "host-a:window-1 (%7) · via manager-x"
    # A pane id written as a number by some tool.
    check req(%*{"asker": "h:w", "native_question": {"pane_id": 12}}).originLabel == "h:w (12)"

  test "tier 1: nothing said twice":
    # The manager already in the asker (`<window>@<manager>`, `<host>:<manager>`), or the asker itself.
    check req(%*{"asker": "host-b:fix-cache@lead-mgr", "manager": "lead-mgr"}).originLabel ==
      "host-b:fix-cache@lead-mgr"
    check req(%*{"asker": "host-b:lead-mgr", "manager": "lead-mgr"}).originLabel == "host-b:lead-mgr"
    check req(%*{"asker": "lead-mgr", "manager": "lead-mgr"}).originLabel == "lead-mgr"
    # The pane already in the asker.
    check req(%*{"asker": "host-a:w1 (%7)", "native_question": {"pane_id": "%7"}}).originLabel ==
      "host-a:w1 (%7)"
    # Whole names only: `:lead-mgr-2` is not `:lead-mgr`, `%12` is not `%1`.
    check req(%*{"asker": "host-b:lead-mgr-2", "manager": "lead-mgr"}).originLabel ==
      "host-b:lead-mgr-2 · via lead-mgr"
    check req(%*{"asker": "host-a:w (%12)", "native_question": {"pane_id": "%1"}}).originLabel ==
      "host-a:w (%12) (%1)"

  test "tier 2: the native question's host and window":
    check req(%*{"native_question": {"host": "host-c", "window": "review-2", "pane_id": "%31"}}).originLabel ==
      "host-c:review-2 (%31)"
    check req(%*{"native_question": {"host": "host-c"}}).originLabel == "host-c"
    check req(%*{"native_question": {"window": "review-2"}, "manager": "m"}).originLabel == "review-2"

  test "tiers 3 to 5: submitted_from and the short session id, the manager, the host":
    check req(%*{"submitted_from": "host-d", "ah_session_id": "0badc0de99887766"}).originLabel ==
      "host-d · 0badc0de"
    check req(%*{"ah_session_id": "0badc0de99887766"}).originLabel == "session 0badc0de"
    check req(%*{"ah_session_id": "0badc0de99887766", "manager": "m"}).originLabel == "session 0badc0de"
    check req(%*{"manager": "lead-mgr", "submitted_from": "host-d"}).originLabel == "lead-mgr"
    check req(%*{"submitted_from": "host-d"}).originLabel == "host-d"

  test "negative control: nothing names the origin":
    let r = req(%*{"asker": "", "manager": "", "ah_session_id": "", "submitted_from": "",
                   "native_question": {"host": "", "window": "", "pane_id": ""}})
    check r.originLabel == ""
    check r.originDetail == ""
    check req(%*{}).originLabel == ""
    check req(%*{"asker": "   ", "native_question": "not an object"}).originLabel == ""
    let j = req(%*{}).originJson
    check j["label"].getStr == "" and j["detail"].getStr == ""

  test "detail: every field in full, Host only when it adds something":
    let r = req(%*{"asker": "host-a:window-1", "manager": "manager-x",
                   "ah_session_id": "5f3e9a2c-1111-2222-3333-444455556666", "submitted_from": "host-a",
                   "native_question": {"host": "host-a", "window": "window-1", "pane_id": "%7"}})
    check r.originDetail == "From: host-a:window-1 · Pane: %7 · Manager: manager-x · " &
                            "Session: 5f3e9a2c-1111-2222-3333-444455556666"
    check req(%*{"asker": "w1", "submitted_from": "host-z"}).originDetail == "From: w1 · Host: host-z"
    check req(%*{"native_question": {"host": "host-c", "window": "r"}, "submitted_from": "host-c"}).originDetail ==
      "From: host-c:r"
    check req(%*{"submitted_from": "host-d", "ah_session_id": "0badc0de99"}).originDetail ==
      "Session: 0badc0de99 · Host: host-d"

  test "control characters never reach a surface":
    let r = req(%*{"asker": "host-a:\e[31mred\ttab\x07"})
    check r.originLabel == "host-a: [31mred tab"
    for c in r.originLabel: check c >= ' '
    let j = req(%*{"ah_session_id": "\e]0;x\x07abcdef12", "manager": "m\nx"}).originJson
    for k, v in j:
      for c in v.getStr: check c >= ' '

# ----------------------------------------------------------------------------
# Fixtures for the surfaces
# ----------------------------------------------------------------------------

const
  P = "q-20261218T120000-aaaaaa"   ## pending: asker, pane, distinct manager, session
  E = "q-20261218T120100-eeeeee"   ## pending: no origin at all (negative control)
  A = "q-20261218T110000-bbbbbb"   ## answered: asker `<window>@<manager>`
  W = "q-20261218T100000-cccccc"   ## withdrawn: native host/window/pane only
  T = "q-20261218T090000-dddddd"   ## triage: submitted_from + session id only
  PLabel = "host-a:window-1 (%7) · via manager-x"
  ALabel = "host-b:fix-cache@lead-mgr"
  WLabel = "host-c:review-2 (%31)"
  TLabel = "host-d · 0badc0de"
  PSession = "5f3e9a2c-1111-2222-3333-444455556666"

proc noOrigin(): JsonNode = %*{"asker": "", "manager": "", "ah_session_id": ""}

proc setupDir(dir: string) =
  discard addQuestion(dir, P, "Retry budget for the importer", createdAt = "2026-12-18T12:00:00Z",
    extra = %*{"asker": "host-a:window-1", "manager": "manager-x", "ah_session_id": PSession,
               "submitted_from": "host-a",
               "native_question": {"host": "host-a", "window": "window-1", "pane_id": "%7", "source": "tmux"}})
  discard addQuestion(dir, E, "Bare question", createdAt = "2026-12-18T12:01:00Z", extra = noOrigin())
  discard addQuestion(dir, A, "Cache size", createdAt = "2026-12-18T11:00:00Z",
    extra = %*{"asker": ALabel, "manager": "lead-mgr", "ah_session_id": "a1b2c3d4e5f60718"})
  createDir(dir / "answers")
  writeFile(dir / "answers" / (A & ".json"), $(%*{"id": A, "answered_at": "2026-12-18T11:05:00.000Z",
    "surface": "web", "response": {"budget": 4}, "values": {"budget": 4}, "comment": "", "revision": 1}))
  let wdir = addQuestion(dir, W, "Review order", createdAt = "2026-12-18T10:00:00Z",
    extra = %*{"asker": "", "manager": "", "ah_session_id": "",
               "native_question": {"host": "host-c", "window": "review-2", "pane_id": "%31"}})
  createDir(dir / "withdrawn")
  moveDir(wdir, dir / "withdrawn" / W)
  let tdir = addQuestion(dir, T, "Triage one", createdAt = "2026-12-18T09:00:00Z",
    extra = %*{"asker": "", "manager": "", "ah_session_id": "0badc0de99887766", "submitted_from": "host-d"})
  createDir(dir / "triage")
  moveDir(tdir, dir / "triage" / T)

proc onDisk(dir, sub, id: string): JsonNode = parseJson(readFile(dir / sub / id / "request.json"))

proc expectedOrigin(dir, sub, id: string): JsonNode =
  parseRequest(readFile(dir / sub / id / "request.json"), id).originJson

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  t: string

proc start(name: string): Fixture =
  result.dir = freshDir(name)
  setupDir(result.dir)
  result.clock = newFakeClock()
  result.core = newAskCore(initStore(result.dir), 15, nil, result.clock.fn)
  result.core.rescan()
  discard result.core.select(P)
  result.server = newAskServer(result.core, "127.0.0.1", 0, "tok-orig")
  asyncCheck result.server.serve()
  result.t = "http://127.0.0.1:" & $result.server.port.int & "/t/tok-orig/"
  writeFile(result.dir / "url", result.t & "\n")

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

proc get(url: string): (int, JsonNode) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpGet)
  let body = waitFor r.body
  (r.code.int, parseJson(body))

proc entry(s: JsonNode; id: string): JsonNode =
  for e in s["questions"]:
    if e["id"].getStr == id: return e
  nil

template checkOriginFields(node: JsonNode; want: JsonNode; where: string) =
  ## A template, not a proc: `check` must run inside the test to mark it failed.
  block:
    let j = node
    let origin = want
    checkpoint where
    # Compared as text: a missing field reads "<missing>" (a nil node cannot be printed).
    let got = (if j.hasKey("origin"): $j["origin"] else: "<missing>")
    check got == $origin
    for k in ["asker", "manager", "ah_session_id"]:
      let v = (if j.hasKey(k): j[k].getStr else: "<missing>")
      check v == origin[k].getStr

suite "origin JSON: the same everywhere a surface reads a question":
  test "vacuity guard: the fixtures carry their origin fields on disk":
    let dir = freshDir("origin-disk")
    setupDir(dir)
    let p = onDisk(dir, "queue", P)
    check p["asker"].getStr.len > 0 and p["manager"].getStr.len > 0
    check p["ah_session_id"].getStr.len > 0 and p["native_question"]["pane_id"].getStr.len > 0
    check onDisk(dir, "queue", A)["manager"].getStr.len > 0
    check onDisk(dir, "withdrawn", W)["native_question"]["host"].getStr.len > 0
    check onDisk(dir, "triage", T)["ah_session_id"].getStr.len > 0
    let e = onDisk(dir, "queue", E)
    check e["asker"].getStr == "" and e["manager"].getStr == "" and e["ah_session_id"].getStr == ""

  test "parity: pending (questions[], current, api/questions, api/question), held too":
    let f = start("origin-pending")
    defer: f.stop()
    let want = expectedOrigin(f.dir, "queue", P)
    check want["label"].getStr == PLabel
    check want["pane_id"].getStr == "%7" and want["ah_session_id"].getStr == PSession
    check PSession in want["detail"].getStr and "manager-x" in want["detail"].getStr
    let s = f.core.stateJson
    checkOriginFields(s.entry(P), want, "stateJson questions[]")
    check s["current"]["id"].getStr == P
    checkOriginFields(s["current"], want, "stateJson current")
    checkOriginFields(f.core.questionDetailJson(f.core.find(P)), want, "questionDetailJson")
    let (c1, d) = get(f.t & "api/questions/" & P)
    check c1 == 200
    checkOriginFields(d, want, "GET /api/questions/<id>")
    let (c2, r) = get(f.t & "api/question/" & P)
    check c2 == 200 and r["status"].getStr == "pending"
    checkOriginFields(r, want, "GET /api/question/<id> pending")
    # Held: still pending, still the same origin.
    check f.core.submit(P, %*{"budget": 3, "alert": true, "why": ""}, moveCurrent = false).status == ssHeld
    let (c3, h) = get(f.t & "api/question/" & P)
    check c3 == 200 and h["held"].getBool
    checkOriginFields(h, want, "GET /api/question/<id> held")
    checkOriginFields(f.core.stateJson.entry(P), want, "stateJson questions[] held")

  test "parity: answered, withdrawn, triage (api/question and the offline lookup)":
    let f = start("origin-records")
    defer: f.stop()
    for (id, sub, label, status) in [(A, "queue", ALabel, "answered"), (W, "withdrawn", WLabel, "withdrawn"),
                                     (T, "triage", TLabel, "triage")]:
      let want = expectedOrigin(f.dir, sub, id)
      check want["label"].getStr == label
      let (code, r) = get(f.t & "api/question/" & id)
      check code == 200
      check r["status"].getStr == status
      checkOriginFields(r, want, "GET /api/question/<id> " & status)
      checkOriginFields(questionRecord(Store(root: f.dir), id), want, "offline lookup " & status)

  test "negative control: no origin metadata gives an empty label everywhere":
    let f = start("origin-empty")
    defer: f.stop()
    let want = expectedOrigin(f.dir, "queue", E)
    check want["label"].getStr == "" and want["detail"].getStr == ""
    checkOriginFields(f.core.stateJson.entry(E), want, "stateJson questions[] empty")
    let (_, d) = get(f.t & "api/questions/" & E)
    checkOriginFields(d, want, "GET /api/questions/<id> empty")
    let (_, r) = get(f.t & "api/question/" & E)
    checkOriginFields(r, want, "GET /api/question/<id> empty")

# ----------------------------------------------------------------------------
# The terminal
# ----------------------------------------------------------------------------

proc tuiOn(name: string; id: string; cols: int; rows = 30): (string, AskCore, AskTui) =
  let dir = freshDir(name)
  setupDir(dir)
  let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
  core.rescan()
  discard core.select(id)
  let t = newAskTui(newTerminalTestHarness(cols, rows), core, "http://example.test/t/abc/", dir)
  t.paint()
  (dir, core, t)

proc colOf(line, needle: string): int =
  let b = line.find(needle)
  if b < 0: -1 else: displayWidth(line[0 ..< b])

proc cyanBold(h: TerminalTestHarness; row, col, cells: int): bool =
  ## Every cell of `[col, col + cells)` on `row` is bold bright cyan.
  if col < 0 or cells <= 0: return false
  for c in col ..< col + cells:
    let cell = h.cellAt(row, c)
    if cell.fg != ansiColor(acBrightCyan) or attrBold notin cell.attrs: return false
  true

suite "terminal: row 2 names the originating session":
  test "100 columns: From <label> in bold bright cyan, short id, type · id at the right":
    let (_, _, t) = tuiOn("origin-tui-100", P, 100)
    let s = t.screenText
    check "Retry budget for the importer" in s[1]        # vacuity: the question is drawn
    check s[2].startsWith(" From " & PLabel)
    check t.h.cyanBold(2, colOf(s[2], PLabel), displayWidth(PLabel))
    check attrBold notin t.h.cellAt(2, 1).attrs           # "From" itself is muted
    check "· 5f3e9a2c" in s[2]
    check s[2].strip.endsWith("custom_form · " & P)
    check P notin s[1] and "custom_form" notin s[1]       # moved off the title rule
    check "manager-x" notin s[1]
    check s[3].strip.len == 0 or "Retry budget" in s[3]   # the body starts below row 2
    check t.bodyTop == 3

  test "60 columns: the label stays whole, the extras go":
    let (_, _, t) = tuiOn("origin-tui-60", P, 60)
    let s = t.screenText
    check "Retry budget" in s[1]
    check s[2].startsWith(" From " & PLabel)
    check t.h.cyanBold(2, colOf(s[2], PLabel), displayWidth(PLabel))
    check displayWidth(s[2]) <= 60
    check P notin s[2]                                    # no room for type · id
    check P notin s[1]

  test "a label wider than the row is cut, never wrapped":
    let dir = freshDir("origin-tui-long")
    let long = "host-with-a-rather-long-name:campaign-window-that-goes-on-and-on@a-manager"
    discard addQuestion(dir, P, "Long one", extra = %*{"asker": long, "manager": ""})
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(60, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    let s = t.screenText
    check s[2].startsWith(" From host-with-a-rather-long-name")
    check "…" in s[2]
    check displayWidth(s[2]) <= 60
    check "Long one" in s[1]

  test "an error banner goes below the origin row, and its Dismiss still works":
    let (_, core, t) = tuiOn("origin-tui-error", P, 100)
    core.sayError("the hook failed")
    t.paint()
    let s = t.screenText
    check s[2].startsWith(" From " & PLabel)
    check "⚠ the hook failed" in s[3]
    check t.bodyTop == 4
    let col = colOf(s[3], "[ Dismiss ^E ]")
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, 3, col + 2)))
    t.paint()
    check not t.showsError
    check "⚠" notin t.screenText.join("\n")

  test "negative control: no origin, no row; type · id stays on the title rule":
    let (_, _, t) = tuiOn("origin-tui-none", E, 100)
    let s = t.screenText
    check "Bare question" in s[1]
    check ("custom_form · " & E) in s[1]
    check not s[2].startsWith(" From ")
    check not s.anyIt(it.startsWith(" From "))
    check t.bodyTop == 2

  test "the short session id on the row is sanitized too":
    let dir = freshDir("origin-tui-ctl")
    discard addQuestion(dir, P, "Escapes", extra = %*{"asker": "h:w", "manager": "",
                                                      "ah_session_id": "\e[2Jabcdefgh"})
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    check t.screenText[2].startsWith(" From h:w · [2Jabcd")
    for seg in t.originLine:
      for c in seg.text: check c != '\e'

  test "Next moves the row with the question":
    let (_, core, t) = tuiOn("origin-tui-next", P, 100)
    check t.screenText[2].startsWith(" From " & PLabel)
    discard core.select(E)
    t.paint()
    check not t.screenText[2].startsWith(" From ")
    discard core.select(P)
    t.paint()
    check t.screenText[2].startsWith(" From " & PLabel)

# ----------------------------------------------------------------------------
# fasthtml-ask client
# ----------------------------------------------------------------------------

proc pane(f: Fixture; id: string; cols = 100; rows = 40): AskClient =
  result = newAskClient(newTerminalTestHarness(cols, rows), ClientOptions(id: id, dir: f.dir),
                        clock = f.clock.fn)
  result.connect()

proc settle(f: Fixture; c: AskClient; rounds = 30) =
  for _ in 0 ..< rounds:
    try: poll(5) except ValueError: discard
    f.core.tick()
    f.server.pump()
    c.pump()
  c.paint()

proc waitScreen(f: Fixture; c: AskClient; needle: string): bool =
  for _ in 0 ..< 200:
    f.settle(c, 3)
    c.paint()
    if needle in c.screenText.join("\n"): return true
  false

suite "fasthtml-ask client: the pane names the originating session":
  for (id, label, title, banner) in [(P, PLabel, "Retry budget", ""),
                                     (A, ALabel, "Cache size", "ALREADY ANSWERED"),
                                     (W, WLabel, "Review order", "WITHDRAWN"),
                                     (T, TLabel, "Triage one", "IN TRIAGE")]:
    test "row 2 reads From <label>: " & title & " at 100 and 60 columns":
      let f = start("origin-pane-" & id)
      defer: f.stop()
      for cols in [100, 60]:
        let c = f.pane(id, cols)
        defer: c.close()
        check f.waitScreen(c, title)
        let s = c.screenText
        checkpoint s.join("\n")
        check title in s[1]
        check s[2].startsWith(" From " & label)
        check c.view.h.cyanBold(2, colOf(s[2], label), displayWidth(label))
        check displayWidth(s[2]) <= cols
        if banner.len > 0: check banner in s[3]          # the record banner below it

  test "negative control: the pane on a question without origin has no From row":
    let f = start("origin-pane-none")
    defer: f.stop()
    let c = f.pane(E)
    defer: c.close()
    check f.waitScreen(c, "Bare question")
    let s = c.screenText
    check "Bare question" in s[1]
    check not s.anyIt(it.startsWith(" From "))
