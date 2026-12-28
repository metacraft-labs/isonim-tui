## test_fasthtml_ask_id_jump — going to a question by any part of its id
## (FHA-AREQ26, docs/fasthtml-ask.md "Going to a question").
##
## 1. `lookup.resolveQuestionId`: a trailing hex suffix (`2230a1`), a
##    timestamp part and any case find the question in every state (pending,
##    held, answered, withdrawn, triage), with and without the running core;
##    a whole id wins over the ids that contain it; pending and held rank
##    before the rest (by priority, then newest), the rest newest first; at
##    most 20, `total` counting all; pasted URLs and quotes are read like the
##    browser's Go to box; empty text and characters outside
##    `[A-Za-z0-9._-]` are refused.
## 2. `GET /api/questions/resolve?q=` on the real server over loopback
##    sockets: 200 with `query`, `exact`, `total_matches` and `matches`
##    (`effective_priority` on pending ones only); 400 for an empty query and
##    for `../secret`; nothing moves and nothing is written.
## 3. The terminal (`AskTui`, headless harness): `Ctrl+K`, and `/` outside a
##    text field, open the `Find:` prompt; a unique part jumps (a pending
##    question becomes the current one, the one it replaces onto the visit
##    history; an answered, withdrawn or triage one is shown read-only with
##    its banner until Esc); a shared part lists the matches, `↓` / `↑` pick
##    and Enter goes; a click on a listed match goes; Esc cancels; a part
##    nothing has says "No question matches: …" and nothing moves; the key
##    help advertises `^K find`.
## 4. `fasthtml-ask client <id-or-partial>` (`resolveClientId`, through the
##    app and offline): a unique part opens that question; a shared part
##    lists the candidates (the command exits 2); the pane then shows it.
##
## Everything is real (files, server, sockets, renderer) except the clock
## (`FakeClock`, fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `resolveQuestionId` match whole ids only
##   (`if lower == needle: hits.add id`) — "a trailing hex suffix" and every
##   partial case fail.
## falsifying_mutation: in `resolveQuestionId` list only `queue/` (drop the
##   `QuestionLocations` / `answers/` scan of the other directories) —
##   "answered, withdrawn and triage" fails.
## falsifying_mutation: in `tui.handleEvent` drop the `Ctrl+K` branch
##   (`ev.isKey("k", {modCtrl})`) — the terminal's Ctrl+K cases fail.
## falsifying_mutation: in `tui.showPeek` drop the owned copy of `id` —
##   AddressSanitizer reports a heap-use-after-free on resize while a
##   question is shown read-only ("a resize while a question is shown
##   read-only keeps that peek").
## vacuity_guard: the fixture is read back from disk first: at least five
##   distinct questions across queue/, answers/, withdrawn/ and triage/,
##   `2230a1` in exactly one id and `7f3b` in five; every screen check first
##   asserts the expected title is drawn.
## negative_control: `zzzzzz` matches nothing (`matches: []`, 200) and the
##   terminal stays on its question; `../secret` is a 400.

import std/[unittest, asyncdispatch, httpclient, json, options, os, strutils, sequtils, uri]
import isonim_tui/events
import isonim_tui/testing/harness
import isonim_tui/fasthtml/ask/[store, core, server, tui, client, lookup, app, tags]
import ./fasthtml_ask_fixtures

const
  P1 = "q-20261218T115459-2230a1"   ## pending, the unique suffix
  P2 = "q-20261218T120500-7f3b10"   ## pending, high priority
  P3 = "q-20261218T121000-7f3b22"   ## pending, normal, newer; held in the fixture
  A1 = "q-20261217T090000-7f3b33"   ## answered (queue/ + answers/)
  W1 = "q-20261216T080000-7f3b44"   ## withdrawn
  T1 = "q-20261215T070000-7f3b55"   ## triage
  A2 = "q-20261214T060000-aa2230"   ## answered, shares `2230` with P1
  E1 = "ask-77"                      ## pending; its whole id is part of E2's
  E2 = "ask-770"                     ## answered
  Shared = [P2, P3, A1, W1, T1]      ## every id holding `7f3b`, in rank order

proc fixture(dir: string; caps = 0) =
  discard addQuestion(dir, P1, "Deploy window", createdAt = "2026-12-18T11:54:59Z",
                      extra = %*{"ah_session_id": "s-p1"})
  discard addQuestion(dir, P2, "Cache budget", createdAt = "2026-12-18T12:05:00Z",
                      extra = %*{"ah_session_id": "s-p2", "session_priority": "high"})
  discard addQuestion(dir, P3, "Index rebuild", createdAt = "2026-12-18T12:10:00Z",
                      extra = %*{"ah_session_id": "s-p3"})
  discard addQuestion(dir, A1, "Answered rollout", createdAt = "2026-12-17T09:00:00Z")
  discard addQuestion(dir, A2, "Answered older", createdAt = "2026-12-14T06:00:00Z")
  discard addQuestion(dir, E1, "Short id", createdAt = "2026-12-18T13:00:00Z",
                      extra = %*{"ah_session_id": "s-e1"})
  discard addQuestion(dir, E2, "Longer short id", createdAt = "2026-12-18T13:01:00Z")
  createDir(dir / "answers")
  for id in [A1, A2, E2]:
    writeFile(dir / "answers" / (id & ".json"), $(%*{"id": id, "answered_at": "2026-12-18T10:00:00.000Z",
      "surface": "web", "response": {"budget": 5}, "values": {"budget": 5}, "comment": "", "revision": 1}))
  let w = addQuestion(dir, W1, "Withdrawn review", createdAt = "2026-12-16T08:00:00Z")
  createDir(dir / "withdrawn")
  moveDir(w, dir / "withdrawn" / W1)
  let tq = addQuestion(dir, T1, "Triage item", createdAt = "2026-12-15T07:00:00Z")
  createDir(dir / "triage")
  moveDir(tq, dir / "triage" / T1)
  for i in 0 ..< caps:
    # Answered questions that all hold `capx` (the 20-match cap).
    let id = "q-20261201T0000" & align($i, 2, '0') & "-capx" & align($i, 2, '0')
    discard addQuestion(dir, id, "Cap " & $i, createdAt = "2026-12-01T00:00:" & align($i, 2, '0') & "Z")
    writeFile(dir / "answers" / (id & ".json"), $(%*{"id": id, "answered_at": "2026-12-01T01:00:00Z",
      "surface": "tui", "response": {}, "values": {}, "comment": "", "revision": 1}))

proc newCoreOn(dir: string; clock: FakeClock): AskCore =
  result = newAskCore(initStore(dir), 15, nil, clock.fn)
  result.rescan()
  # P3 held: an answer in its undo window.
  let r = result.submit(P3, %*{"budget": 4, "alert": true, "why": ""}, moveCurrent = false)
  doAssert r.status == ssHeld, $r.status & " " & r.message
  doAssert result.select(P2)

proc ids(r: ResolveResult): seq[string] = r.matches.mapIt(it.id)

proc diskIds(dir: string): seq[string] =
  for sub in ["queue", "withdrawn", "triage"]:
    for kind, path in walkDir(dir / sub):
      if kind == pcDir: result.add extractFilename(path)
  for kind, path in walkDir(dir / "answers"):
    let n = extractFilename(path)
    if n.endsWith(".json") and n[0 ..< ^5] notin result: result.add n[0 ..< ^5]

suite "resolveQuestionId: any part of an id, every state":
  let dir = freshDir("idjump-resolve")
  fixture(dir, caps = 25)
  let clock = newFakeClock()
  let core = newCoreOn(dir, clock)
  let store = core.store

  test "vacuity guard: the fixture is on disk, across every state":
    let all = diskIds(dir)
    check all.len >= 5 + 25
    check toSeq(walkDir(dir / "answers")).len >= 3
    check dirExists(dir / "withdrawn" / W1) and dirExists(dir / "triage" / T1)
    check fileExists(dir / "queue" / P1 / "request.json")
    check all.countIt("2230a1" in it) == 1
    check all.countIt("7f3b" in it) == 5
    check core.isHeld(P3) and core.find(P1) != nil and core.current == P2

  test "a trailing hex suffix finds the one question (2230a1), in any case":
    for q in ["2230a1", "2230A1", " 2230a1 ", "`2230a1`", "(2230a1).", "\"2230a1\""]:
      let r = resolveQuestionId(store, q, core)
      checkpoint q
      check r.valid
      check r.query == "2230a1" or r.query == "2230A1"
      check r.ids == @[P1]
      check r.total == 1
      check not r.exact
      check r.matches[0].status == "pending"
      check r.matches[0].title == "Deploy window"
      check r.matches[0].originLabel == "host-a:window-1 · via manager-x"
      check r.matches[0].createdAt == "2026-12-18T11:54:59Z"
      check r.matches[0].effectivePriority == "normal"

  test "answered, withdrawn and triage are found too (with their titles)":
    for (q, id, status, title) in [("7f3b33", A1, "answered", "Answered rollout"),
                                   ("7F3B44", W1, "withdrawn", "Withdrawn review"),
                                   ("7f3b55", T1, "triage", "Triage item"),
                                   ("aa2230", A2, "answered", "Answered older")]:
      let r = resolveQuestionId(store, q, core)
      checkpoint q
      check r.ids == @[id]
      check r.matches[0].status == status
      check r.matches[0].title == title
      check r.matches[0].effectivePriority == ""

  test "a timestamp part, and a held question":
    check resolveQuestionId(store, "20261217T09", core).ids == @[A1]
    check resolveQuestionId(store, "T1154", core).ids == @[P1]
    let h = resolveQuestionId(store, "7f3b22", core)
    check h.ids == @[P3]
    check h.matches[0].status == "held"

  test "the whole id wins over the ids that contain it, in any case":
    for q in [E1, "ASK-77", "  `ask-77`  "]:
      let r = resolveQuestionId(store, q, core)
      checkpoint q
      check r.exact
      check r.ids == @[E1]
      check r.total == 1
    let part = resolveQuestionId(store, "ask-7", core)
    check not part.exact
    check part.ids == @[E1, E2]          # pending first
    let whole = resolveQuestionId(store, P1, core)
    check whole.exact and whole.ids == @[P1]

  test "pending and held first, by priority then newest; then the rest newest first":
    let r = resolveQuestionId(store, "7f3b", core)
    check r.ids == @Shared
    check r.matches.mapIt(it.status) == @["pending", "held", "answered", "withdrawn", "triage"]
    check r.matches[0].effectivePriority == "high"
    check r.matches[1].effectivePriority == "normal"
    check r.total == 5
    # Shared across states: P1 (pending) before A2 (answered).
    check resolveQuestionId(store, "2230", core).ids == @[P1, A2]

  test "at most 20 matches, total_matches counting all":
    let r = resolveQuestionId(store, "capx", core)
    check r.total == 25
    check r.matches.len == MaxResolveMatches
    check r.matches[0].id.endsWith("capx24")   # newest first
    let j = r.resolveJson
    check j["total_matches"].getInt == 25
    check j["matches"].len == 20

  test "pasted URLs and whole ids in text":
    let base = "http://127.0.0.1:8080/t/tok/"
    check resolveQuestionId(store, base & "?q=" & P1, core).ids == @[P1]
    check resolveQuestionId(store, "\"" & base & "?q=" & A1 & "\"", core).exact
    check resolveQuestionId(store, base & "question/" & W1, core).ids == @[W1]
    check resolveQuestionId(store, base & "question/2230a1", core).ids == @[P1]
    check resolveQuestionId(store, "see " & T1 & " please", core).ids == @[T1]

  test "without the core (the client's offline mode): the directory alone":
    let r = resolveQuestionId(store, "7f3b", nil)
    check r.ids == @Shared
    check r.matches[1].status == "pending"   # no core: not known to be held
    check resolveQuestionId(store, "2230a1", nil).ids == @[P1]

  test "refused: empty, and characters outside [A-Za-z0-9._-]":
    for q in ["", "   ", "``", "../etc", "../secret", "a/b", "hello world", "q-1;rm", "..", "."]:
      let r = resolveQuestionId(store, q, core)
      checkpoint q
      check not r.valid
      check r.matches.len == 0

  test "negative control: zzzzzz matches nothing":
    let r = resolveQuestionId(store, "zzzzzz", core)
    check r.valid
    check r.total == 0
    check r.matches.len == 0
    check r.resolveJson["matches"].len == 0

# ----------------------------------------------------------------------------
# The server
# ----------------------------------------------------------------------------

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  t: string

proc start(name: string): Fixture =
  result.dir = freshDir(name)
  fixture(result.dir)
  result.clock = newFakeClock()
  result.core = newCoreOn(result.dir, result.clock)
  result.server = newAskServer(result.core, "127.0.0.1", 0, "tok-jump")
  asyncCheck result.server.serve()
  result.t = "http://127.0.0.1:" & $result.server.port.int & "/t/tok-jump/"
  writeFile(result.dir / "url", result.t & "\n")

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

proc get(url: string): (int, string) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpGet)
  (r.code.int, waitFor r.body)

proc resolveUrl(f: Fixture; q: string): string =
  f.t & "api/questions/resolve?q=" & encodeUrl(q, usePlus = false)

suite "GET /api/questions/resolve":
  test "200: the matches with their metadata; moves nothing, writes nothing":
    let f = start("idjump-http")
    defer: f.stop()
    let events = f.dir / "events.jsonl"
    let before = (f.core.current, f.core.history, toSeq(walkDir(f.dir / "answers")).len,
                  (if fileExists(events): readFile(events) else: ""))
    let (code, body) = get(f.resolveUrl("2230a1"))
    check code == 200
    let j = parseJson(body)
    check j["query"].getStr == "2230a1"
    check j["exact"].getBool == false
    check j["total_matches"].getInt == 1
    check j["matches"].len == 1
    let m = j["matches"][0]
    check m["id"].getStr == P1
    check m["status"].getStr == "pending"
    check m["title"].getStr == "Deploy window"
    check m["origin_label"].getStr == "host-a:window-1 · via manager-x"
    check m["created_at"].getStr == "2026-12-18T11:54:59Z"
    check m.hasKey("updated_at")
    check m["effective_priority"].getStr == "normal"
    let (c2, b2) = get(f.resolveUrl("7f3b"))
    check c2 == 200
    let j2 = parseJson(b2)
    check j2["matches"].getElems.mapIt(it["id"].getStr) == @Shared
    check j2["matches"][2]["status"].getStr == "answered"
    check not j2["matches"][2].hasKey("effective_priority")
    check j2["matches"][0]["effective_priority"].getStr == "high"
    let (c3, b3) = get(f.resolveUrl(P1.toUpperAscii))
    check c3 == 200
    check parseJson(b3)["exact"].getBool
    # A pasted URL as the query.
    let (c4, b4) = get(f.resolveUrl(f.t & "?q=" & A1))
    check c4 == 200
    check parseJson(b4)["matches"][0]["id"].getStr == A1
    check (f.core.current, f.core.history, toSeq(walkDir(f.dir / "answers")).len,
           (if fileExists(events): readFile(events) else: "")) == before

  test "400 for an empty query and for characters outside the pattern":
    let f = start("idjump-http-400")
    defer: f.stop()
    for q in ["", "../secret", "a b", "x/y"]:
      let (code, body) = get(f.resolveUrl(q))
      checkpoint q & " -> " & body
      check code == 400
      check parseJson(body).hasKey("error")
    let (c0, _) = get(f.t & "api/questions/resolve")
    check c0 == 400
    # The token still guards it.
    let (c401, _) = get("http://127.0.0.1:" & $f.server.port.int & "/api/questions/resolve?q=2230a1")
    check c401 == 401
    # The global ?q= check of question URLs stays as it was elsewhere.
    let (c404, _) = get(f.t & "?q=..%2Fsecret")
    check c404 == 404

  test "negative control: zzzzzz is a 200 with no matches":
    let f = start("idjump-http-none")
    defer: f.stop()
    let (code, body) = get(f.resolveUrl("zzzzzz"))
    check code == 200
    let j = parseJson(body)
    check j["total_matches"].getInt == 0
    check j["matches"].len == 0

# ----------------------------------------------------------------------------
# The terminal
# ----------------------------------------------------------------------------

proc tuiOn(name: string; cols = 100, rows = 32): (string, AskCore, AskTui) =
  let dir = freshDir(name)
  fixture(dir)
  let core = newCoreOn(dir, newFakeClock())
  let t = newAskTui(newTerminalTestHarness(cols, rows), core, "http://example.test/t/abc/", dir)
  t.paint()
  (dir, core, t)

proc key(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc typed(t: AskTui; text: string) =
  t.typeText(text)
  t.paint()

proc screen(t: AskTui): string = t.screenText.join("\n")

proc promptRow(t: AskTui): string = t.screenText[t.h.rows - 2]

suite "terminal: Ctrl+K / '/' Go to prompt":
  test "the key help advertises ^K find":
    let (_, _, t) = tuiOn("idjump-tui-help")
    check "Cache budget" in t.screenText[1]
    check "^K find" in t.screenText[t.h.rows - 1]

  test "Ctrl+K, a unique suffix, Enter: the pending question, the old one onto the history":
    let (_, core, t) = tuiOn("idjump-tui-unique")
    check "Cache budget" in t.screenText[1]
    t.key("k", {modCtrl})
    check t.goto.open
    check t.promptRow.startsWith(" Find:")
    t.typed("2230a1")
    check P1 in t.screen                 # listed live (6 characters)
    check "1 question" in t.promptRow
    t.key("enter")
    check not t.goto.open
    check core.current == P1
    check core.history[^1] == P2
    check "Deploy window" in t.screenText[1]
    check t.peek == ""
    check not t.promptRow.startsWith(" Find:")

  test "'/' opens it outside a text field only":
    let (_, core, t) = tuiOn("idjump-tui-slash")
    check t.focusedKind.get == fkInput  # the page's first control: a text field
    t.key("/")
    check not t.goto.open               # typed into the field instead
    t.key("tab")
    check t.focusedKind.get notin {fkInput, fkTextArea, fkComment}
    t.key("/")
    check t.goto.open
    t.typed("7f3b10")
    t.key("enter")
    check core.current == P2            # already there: nothing moves
    check not t.goto.open

  test "an answered, withdrawn or triage question: read-only with its banner, Esc goes back":
    let (_, core, t) = tuiOn("idjump-tui-peek")
    for (part, id, title, banner) in [("7f3b33", A1, "Answered rollout", "ALREADY ANSWERED"),
                                      ("7f3b44", W1, "Withdrawn review", "WITHDRAWN"),
                                      ("7f3b55", T1, "Triage item", "IN TRIAGE")]:
      checkpoint part
      t.key("k", {modCtrl})
      t.typed(part)
      t.key("enter")
      check t.peek == id
      check title in t.screenText[1]
      check banner in t.screen
      check core.current == P2                       # the terminal's question stays
      check "—/" in t.screenText[0]
      check "Esc back" in t.screenText[t.h.rows - 1]
      let r = t.submitCurrent()
      check r.status == ssBadValues                  # nothing can be sent
      check not fileExists(core.store.answerPath(id)) or id == A1
      t.key("escape")
      check t.peek == ""
      check "Cache budget" in t.screenText[1]
    check "Recorded Answer" notin t.screen

  test "a resize while a question is shown read-only keeps that peek":
    ## `handleEvent` rebuilds the peek with `showPeek(t.peek)`. `showPeek`
    ## must own that id before `leavePeek` frees `t.peek`.
    let (_, core, t) = tuiOn("idjump-tui-peek-resize")
    t.key("k", {modCtrl})
    t.typed("7f3b33")
    t.key("enter")
    check t.peek == A1
    t.handleEvent(TerminalEvent(kind: ekResize, resize: ResizeEvent(cols: 90, rows: 28)))
    t.paint()
    check t.peek == A1
    check "Answered rollout" in t.screenText[1]
    check "ALREADY ANSWERED" in t.screen
    check core.current == P2

  test "a shared part lists the matches; ↓ ↑ pick, Enter goes":
    let (_, core, t) = tuiOn("idjump-tui-pick")
    t.key("k", {modCtrl})
    t.typed("7f3b")
    let s = t.screen
    for id in Shared: check id in s
    check "5 questions" in t.promptRow
    check t.goto.sel == 0
    t.key("down")
    t.key("down")
    check t.goto.sel == 2
    check t.screenText.anyIt(it.startsWith(" ▶ " & A1))
    t.key("up")
    check t.goto.sel == 1
    t.key("down")
    t.key("enter")
    check t.peek == A1
    check "Answered rollout" in t.screenText[1]
    check core.current == P2

  test "a click on a listed match goes there":
    let (_, core, t) = tuiOn("idjump-tui-click")
    t.key("k", {modCtrl})
    t.typed("7f3b")
    var row = -1
    for i, l in t.screenText:
      if l.contains(P3) and i > 2: row = i
    check row > 0
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, 10)))
    t.paint()
    check core.current == P3
    check not t.goto.open

  test "Esc cancels; nothing moves":
    let (_, core, t) = tuiOn("idjump-tui-esc")
    t.key("k", {modCtrl})
    t.typed("2230a1")
    t.key("escape")
    check not t.goto.open
    check core.current == P2
    check t.peek == ""
    check "Cache budget" in t.screenText[1]

  test "negative control: zzzzzz says no question matches, nothing moves":
    let (_, core, t) = tuiOn("idjump-tui-none")
    t.key("k", {modCtrl})
    t.typed("zzzzzz")
    t.key("enter")
    check t.goto.open
    check "No question matches: zzzzzz" in t.promptRow
    check core.current == P2
    check "Cache budget" in t.screenText[1]
    t.key("backspace")
    t.typed("..")
    t.key("escape")
    t.key("k", {modCtrl})
    t.typed("../x")
    t.key("enter")
    check "No question matches: ../x" in t.promptRow
    check core.current == P2

  test "the same box finds by tag, session and title words, and Enter keeps them as the filter":
    let dir = freshDir("idjump-tui-find")
    fixture(dir)
    for (id, title, tags, asker) in [("q-20261218T140000-111111", "Ship the beta", "release", "h:mgr-a"),
                                     ("q-20261218T140100-222222", "Notes for the beta", "release", "h:mgr-b")]:
      discard addQuestion(dir, id, title, createdAt = "2026-12-18T14:00:00Z",
                          extra = %*{"tags": [tags], "asker": asker})
    let core = newCoreOn(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(110, 40), core, "http://example.test/t/abc/", dir)
    t.paint()
    proc find(text: string) =
      t.key("k", {modCtrl})
      t.typed(text)
    find("#release")
    check "Ship the beta" in t.screen and "Notes for the beta" in t.screen
    check "2 questions" in t.promptRow
    check "Index rebuild" notin t.screen
    t.key("escape")
    check core.current == P2 and not core.filter.active      # Esc: nothing changed
    find("mgr-b")
    check "1 question" in t.promptRow
    t.key("enter")
    check core.current == "q-20261218T140100-222222"
    check not core.filter.active                             # one question: just shown
    find("beta")
    t.key("down")
    let picked = t.goto.found.matches[1].id
    t.key("enter")
    check core.current == picked
    check core.filter.query == "beta"
    core.next()
    check core.current != picked and core.filterIds(core.filter).contains(core.current)

# ----------------------------------------------------------------------------
# fasthtml-ask client
# ----------------------------------------------------------------------------

proc settle(f: Fixture; c: AskClient; rounds = 30) =
  for _ in 0 ..< rounds:
    try: poll(5) except ValueError: discard
    f.core.tick()
    f.server.pump()
    c.pump()
  c.paint()

suite "fasthtml-ask client <id-or-partial>":
  test "a unique part, through the app: that question, in the pane":
    let f = start("idjump-client")
    defer: f.stop()
    let r = resolveClientId(ClientOptions(id: "2230a1", dir: f.dir))
    check r.fromApp
    check r.id == P1
    check r.candidates.len == 0
    let r2 = resolveClientId(ClientOptions(id: "7f3b33", dir: f.dir))
    check r2.id == A1
    let c = newAskClient(newTerminalTestHarness(100, 30), ClientOptions(id: r2.id, dir: f.dir),
                         clock = f.clock.fn)
    defer: c.close()
    c.connect()
    var seen = false
    for _ in 0 ..< 100:
      f.settle(c, 3)
      if "Answered rollout" in c.screenText.join("\n"): (seen = true; break)
    check seen
    check "ALREADY ANSWERED" in c.screenText.join("\n")

  test "offline: the directory alone":
    let dir = freshDir("idjump-client-offline")
    fixture(dir)
    let r = resolveClientId(ClientOptions(id: "2230A1", dir: dir), timeoutMs = 500)
    check not r.fromApp
    check r.id == P1

  test "a shared part: the candidates on stderr, exit 2":
    let f = start("idjump-client-ambiguous")
    defer: f.stop()
    let r = resolveClientId(ClientOptions(id: "7f3b", dir: f.dir))
    check r.id == ""
    check r.total == 5
    check r.candidates.mapIt(it.id) == @Shared
    let report = r.ambiguityReport
    check report.startsWith("7f3b matches 5 questions")
    for id in Shared: check id in report
    # `runClientPane` refuses before touching the terminal; the command
    # prints the error and exits 2 (`fail`).
    expect AppError:
      runClientPane(ClientOptions(id: "7f3b", dir: f.dir))
    try:
      runClientPane(ClientOptions(id: "7f3b", dir: f.dir))
    except AppError as e:
      check P2 in e.msg and T1 in e.msg

  test "a whole id, a part nobody has, and text that is not an id":
    let f = start("idjump-client-edge")
    defer: f.stop()
    check resolveClientId(ClientOptions(id: E1, dir: f.dir)).id == E1    # exact beats ask-770
    check resolveClientId(ClientOptions(id: "zzzzzz", dir: f.dir)).id == "zzzzzz"  # the pane says not found
    let bad = resolveClientId(ClientOptions(id: "../secret", dir: f.dir))
    check bad.problem.startsWith("not a question id")
    expect AppError:
      runClientPane(ClientOptions(id: "../secret", dir: f.dir))
