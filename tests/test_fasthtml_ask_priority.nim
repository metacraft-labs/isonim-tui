## test_fasthtml_ask_priority — session priority, the asker's boost and the
## priority-preferring Next / Prev of FastHTML Ask (docs/fasthtml-ask.md,
## "Priority").
##
## Real state directories, real `session-priorities.json` rewrites, real
## hook processes through /bin/sh, the real HTTP server on loopback sockets
## and the real terminal surface on the headless harness. Only the clock is
## the `FakeClock` stand-in (fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `priority.boostedLevel` map `prHigh` to
##   `prUrgent` — "a boost raises one level and never reaches urgent" fails.
## falsifying_mutation: in `AskCore.next` pick `c.step(1)` instead of the
##   highest-ranked unseen question — "Next jumps to a newly arrived high
##   question" and "a sweep walks the ranked list" fail.
## falsifying_mutation: in `AskCore.rescan` set `current` to the top-ranked
##   question after re-ranking — "an urgent arrival never replaces current"
##   fails.
## falsifying_mutation: in `AskCore.prev` ignore the history (step back in
##   the list) — "Prev after a Send returns to the held question" fails.
## falsifying_mutation: in `resolve` check `by_asker` before `by_session` —
##   the precedence case fails.
## vacuity_guard: each ordering case first asserts that creation order
##   alone would give a different answer (the high question is the newest).
## negative_control: a digit typed into a text field edits the field and
##   leaves the priority (and session-priorities.json) untouched.

import std/[unittest, json, os, strutils, sequtils, options, asyncdispatch, httpclient, posix, tables]
import std/unicode except strip, repeat, split, join, align, toLower, toUpper, startsWith, endsWith, contains
import isonim_tui
import isonim_tui/events
import isonim_tui/fasthtml/ask/[store, core, notify, server, tui, priority, question]
import ./fasthtml_ask_fixtures

proc q(dir, id, at, session, asker: string; extra: JsonNode = nil): string =
  var e = %*{"ah_session_id": session, "asker": asker}
  if extra != nil:
    for k, v in extra: e[k] = v
  addQuestion(dir, id, "Title " & id, createdAt = at, extra = e)

proc ids(c: AskCore): seq[string] = c.questions.mapIt(it.id)

proc newCore(dir: string; clock: FakeClock; priorityHook = ""): AskCore =
  let pr = if priorityHook.len > 0: newNotifyRunner(priorityHook, timeoutSecs = 20) else: nil
  result = newAskCore(initStore(dir), 15, nil, clock.fn, priorityNotify = pr)
  result.rescan()

proc writeOverrides(dir: string; j: JsonNode) =
  writeFile(dir / "session-priorities.json", $j)

proc waitHooks(c: AskCore) =
  for _ in 0 ..< 500:
    c.tick()
    if not c.priorityNotify.busy: break
    sleep(10)
  c.tick()

suite "FastHTML Ask: priority from request.json and the boost":
  test "request.json fields parse; invalid ones fall back without breaking the question":
    var r = parseRequest($(%*{"id": "a", "session_priority": "high", "priority_boost": 1,
                               "boost_reason": "  blocks the release  "}), "a")
    check r.sessionPriority == prHigh and r.hasSessionPriority
    check r.priorityBoost
    check r.boostReason == "blocks the release"
    check r.priorityProblems.len == 0
    r = parseRequest($(%*{"id": "a", "priority_boost": 0}), "a")
    check not r.priorityBoost and r.sessionPriority == prNormal and not r.hasSessionPriority
    r = parseRequest($(%*{"id": "a", "session_priority": "HIGH", "priority_boost": "yes",
                          "boost_reason": 7}), "a")
    check r.sessionPriority == prNormal and not r.hasSessionPriority
    check not r.priorityBoost
    check r.priorityProblems.len == 3
    r = parseRequest($(%*{"id": "a", "boost_reason": repeat("é", 200)}), "a")
    check unicode.runeLen(r.boostReason) == 160
    # Through the scan: the question loads, the notice names the field.
    let dir = freshDir("prio-parse")
    discard q(dir, "q-bad", "2026-12-16T10:00:00Z", "s-1", "h:1", %*{"session_priority": "top"})
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-bad"]
    check c.priorityOf(c.find("q-bad")).effective == prNormal
    check "session_priority" in c.notice and "q-bad" in c.notice

  test "a boost raises one level and never reaches urgent":
    var req = Request(id: "x")
    let expected = {prLow: (prNormal, true), prNormal: (prHigh, true),
                    prHigh: (prHigh, true), prUrgent: (prUrgent, false)}
    for (session, want) in expected:
      req.sessionPriority = session
      req.hasSessionPriority = true
      req.priorityBoost = true
      let p = resolve(PriorityOverrides(), req)
      check p.effective == want[0]
      check p.boosted == want[1]
      check p.effective != prUrgent or session == prUrgent    # never by a boost
      req.priorityBoost = false
      check resolve(PriorityOverrides(), req).effective == session

  test "the explanation line and the terminal tag":
    var req = Request(id: "x", sessionPriority: prNormal, hasSessionPriority: true,
                      priorityBoost: true, boostReason: "release blocker")
    var p = resolve(PriorityOverrides(), req)
    check p.explanation == "High priority · boosted from normal: release blocker"
    check p.tag == "[HIGH+]"
    req.boostReason = ""
    check resolve(PriorityOverrides(), req).explanation == "High priority · boosted from normal"
    req.sessionPriority = prHigh
    req.boostReason = "again"
    p = resolve(PriorityOverrides(), req)
    check p.explanation == "High priority · boosted: again"
    req.sessionPriority = prUrgent
    p = resolve(PriorityOverrides(), req)
    check p.explanation == "Urgent priority" and p.tag == "[URGENT]" and not p.boosted
    req.priorityBoost = false
    req.sessionPriority = prHigh
    check resolve(PriorityOverrides(), req).tag == "[HIGH]"
    req.sessionPriority = prNormal
    check resolve(PriorityOverrides(), req).tag == ""
    check resolve(PriorityOverrides(), req).explanation == "Normal priority"
    req.sessionPriority = prLow
    req.boostReason = ""
    check resolve(PriorityOverrides(), req).tag == "[LOW]"
    req.priorityBoost = true
    check resolve(PriorityOverrides(), req).tag == "[NORM+]"
    check resolve(PriorityOverrides(), req).explanation == "Normal priority · boosted from low"

  test "the queue is ranked: priority, then boosted, then created_at, then id":
    let dir = freshDir("prio-sort")
    discard q(dir, "q-n1", "2026-12-16T10:00:00Z", "s-n", "h:n")
    discard q(dir, "q-l1", "2026-12-16T10:01:00Z", "s-l", "h:l", %*{"session_priority": "low"})
    discard q(dir, "q-lb", "2026-12-16T10:02:00Z", "s-l2", "h:l2",
              %*{"session_priority": "low", "priority_boost": true})
    discard q(dir, "q-h1", "2026-12-16T10:03:00Z", "s-h", "h:h", %*{"session_priority": "high"})
    discard q(dir, "q-hb", "2026-12-16T10:04:00Z", "s-h", "h:h",
              %*{"session_priority": "high", "priority_boost": true})
    discard q(dir, "q-u1", "2026-12-16T10:05:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    discard q(dir, "q-n0", "2026-12-16T10:00:00Z", "s-n", "h:n")      # same time as q-n1: by id
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-u1", "q-hb", "q-h1", "q-lb", "q-n0", "q-n1", "q-l1"]
    check c.current == "q-u1"           # the first question shown is the top one
    let st = c.stateJson
    check st["questions"].elems.mapIt(it["effective_priority"].getStr) ==
      @["urgent", "high", "high", "normal", "normal", "normal", "low"]
    check st["questions"][1]["boosted"].getBool
    check st["questions"][3]["priority_explanation"].getStr == "Normal priority · boosted from low"
    check st["current"]["session_priority"].getStr == "urgent"
    check st["current"]["priority_boost"].getBool == false
    check st["current"]["boost_reason"].getStr == ""

suite "FastHTML Ask: session-priorities.json":
  test "precedence: by_session, then by_asker, then request.json, then normal":
    let dir = freshDir("prio-precedence")
    discard q(dir, "q-a", "2026-12-16T10:00:00Z", "s-a", "h:a", %*{"session_priority": "low"})
    discard q(dir, "q-b", "2026-12-16T10:01:00Z", "s-b", "h:b", %*{"session_priority": "low"})
    discard q(dir, "q-c", "2026-12-16T10:02:00Z", "", "h:c", %*{"session_priority": "high"})
    discard q(dir, "q-d", "2026-12-16T10:03:00Z", "", "")
    writeOverrides(dir, %*{"by_session": {"s-a": "urgent", "s-x": "bogus"},
                           "by_asker": {"h:a": "low", "h:b": "high"}})
    let c = newCore(dir, newFakeClock())
    let p = proc(id: string): PriorityInfo = c.priorityOf(c.find(id))
    check p("q-a").session == prUrgent and p("q-a").source == psBySession   # beats by_asker low
    check p("q-b").session == prHigh and p("q-b").source == psByAsker       # beats request low
    check p("q-c").session == prHigh and p("q-c").source == psRequest
    check p("q-d").session == prNormal and p("q-d").source == psDefault
    check c.ids == @["q-a", "q-b", "q-c", "q-d"]
    check "by_session[s-x]" in c.notice                                     # the bad level ignored

  test "rescan reloads the file live; a malformed file keeps the last good table":
    let dir = freshDir("prio-reload")
    discard q(dir, "q-1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-2", "2026-12-16T10:01:00Z", "s-2", "h:2")
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-1", "q-2"]              # vacuity: creation order without the file
    check c.current == "q-1"
    writeOverrides(dir, %*{"by_session": {"s-2": "high"}})
    let v = c.version
    c.rescan()
    check c.ids == @["q-2", "q-1"]
    check c.version > v
    check c.current == "q-1"                    # re-ranked, but what is on screen stays
    writeFile(dir / "session-priorities.json", "{not json")
    c.rescan()
    check c.ids == @["q-2", "q-1"]              # the last good table
    check "Ignored session-priorities.json" in c.notice
    c.notice = ""
    c.rescan()
    check c.notice == ""                        # reported once, until the file changes
    removeFile(dir / "session-priorities.json")
    c.rescan()
    check c.ids == @["q-1", "q-2"]              # missing file: empty tables

suite "FastHTML Ask: Next, Prev and the question on screen":
  test "an urgent arrival never replaces current":
    let dir = freshDir("prio-stable")
    discard q(dir, "q-n1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-n2", "2026-12-16T10:01:00Z", "s-2", "h:2")
    let c = newCore(dir, newFakeClock())
    check c.select("q-n2")
    discard q(dir, "q-u", "2026-12-16T10:09:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    c.rescan()
    check c.ids[0] == "q-u"                     # vacuity: it does outrank everything
    check c.current == "q-n2"
    check c.position == 3
    writeOverrides(dir, %*{"by_session": {"s-1": "urgent"}})
    c.rescan()
    check c.current == "q-n2"

  test "Next jumps to a newly arrived high question":
    let dir = freshDir("prio-next-arrival")
    discard q(dir, "q-n1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-n2", "2026-12-16T10:01:00Z", "s-2", "h:2")
    discard q(dir, "q-n3", "2026-12-16T10:02:00Z", "s-3", "h:3")
    let c = newCore(dir, newFakeClock())
    check c.current == "q-n1"
    discard q(dir, "q-h", "2026-12-16T10:09:00Z", "s-h", "h:h",
              %*{"session_priority": "normal", "priority_boost": true, "boost_reason": "hot"})
    c.rescan()
    check c.current == "q-n1"
    c.next()
    check c.current == "q-h"                    # not q-n2, the next by creation
    c.next()
    check c.current == "q-n2"                   # q-n1 was already seen this sweep
    c.next()
    check c.current == "q-n3"

  test "a question that rises after it was seen comes before the lower ones":
    # falsifying_mutation: drop the `c.swept.excl` of a risen question in
    #   `sortQuestions` — Next goes on to q-n4, this fails.
    let dir = freshDir("prio-risen")
    for i in 1 .. 5:
      discard q(dir, "q-n" & $i, "2026-12-16T10:0" & $i & ":00Z", "s-" & $i, "h:" & $i)
    let c = newCore(dir, newFakeClock())
    c.next()
    c.next()
    check c.current == "q-n3"
    writeOverrides(dir, %*{"by_session": {"s-1": "high", "s-3": "high"}})
    c.rescan()
    check c.current == "q-n3"                   # nothing on screen moves
    c.next()
    check c.current == "q-n1"                   # seen as normal, now high
    c.next()
    check c.current == "q-n4"                   # q-n3 was on screen: still seen
    # Going down makes nothing new.
    writeOverrides(dir, %*{"by_session": {"s-1": "low"}})
    c.rescan()
    c.next()
    check c.current == "q-n5"

  test "a sweep walks the ranked list without ping-pong, then wraps":
    let dir = freshDir("prio-sweep")
    discard q(dir, "q-l1", "2026-12-16T10:00:00Z", "s-l", "h:l", %*{"session_priority": "low"})
    discard q(dir, "q-n1", "2026-12-16T10:01:00Z", "s-n", "h:n")
    discard q(dir, "q-h1", "2026-12-16T10:02:00Z", "s-h", "h:h", %*{"session_priority": "high"})
    discard q(dir, "q-h2", "2026-12-16T10:03:00Z", "s-h2", "h:h2", %*{"session_priority": "high"})
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-h1", "q-h2", "q-n1", "q-l1"]
    var seen = @[c.current]
    for _ in 0 ..< 6:
      c.next()
      seen.add c.current
    check seen == @["q-h1", "q-h2", "q-n1", "q-l1", "q-h1", "q-h2", "q-n1"]
    # A held question is skipped by Next while others wait.
    check c.select("q-h1")
    check c.submit("q-h2", %*{"budget": 1, "alert": true, "why": ""}).status == ssHeld
    check c.select("q-h1")
    c.next()
    check c.current != "q-h2"

  test "with every other question held, Next steps through the held ones":
    let dir = freshDir("prio-all-held")
    discard q(dir, "q-1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-2", "2026-12-16T10:01:00Z", "s-2", "h:2")
    discard q(dir, "q-3", "2026-12-16T10:02:00Z", "s-3", "h:3")
    let c = newCore(dir, newFakeClock())
    discard c.submit("q-1", %*{"budget": 1, "alert": true, "why": ""})
    discard c.submit("q-2", %*{"budget": 2, "alert": true, "why": ""})
    check c.current == "q-3"
    c.next()
    check c.current == "q-1"
    c.next()
    check c.current == "q-2"
    c.next()
    check c.current == "q-3"

  test "a Send moves to the top-ranked unheld question":
    let dir = freshDir("prio-advance")
    discard q(dir, "q-n1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-n2", "2026-12-16T10:01:00Z", "s-2", "h:2")
    discard q(dir, "q-n3", "2026-12-16T10:02:00Z", "s-3", "h:3")
    discard q(dir, "q-h", "2026-12-16T10:03:00Z", "s-h", "h:h", %*{"session_priority": "high"})
    let c = newCore(dir, newFakeClock())
    check c.select("q-n2")
    check c.submit("q-n2", %*{"budget": 1, "alert": true, "why": ""}).status == ssHeld
    check c.current == "q-h"                   # not q-n3, the one after it

  test "Prev after a Send returns to the held question, and Cancel send works":
    let dir = freshDir("prio-prev-undo")
    discard q(dir, "q-n1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-h", "2026-12-16T10:01:00Z", "s-h", "h:h", %*{"session_priority": "high"})
    discard q(dir, "q-n2", "2026-12-16T10:02:00Z", "s-2", "h:2")
    let clock = newFakeClock()
    let c = newCore(dir, clock)
    check c.ids == @["q-h", "q-n1", "q-n2"]
    check c.select("q-n2")
    discard c.submit("q-n2", %*{"budget": 3, "alert": false, "why": "w"})
    check c.current == "q-h"                    # vacuity: the advance went elsewhere
    c.prev()
    check c.current == "q-n2"                   # back through the visit history
    check c.isHeld("q-n2")
    check c.undo(c.current).isSome
    clock.advance(30)
    c.tick()
    check not fileExists(dir / "answers" / "q-n2.json")
    # History exhausted: Prev steps back in the ranked list, and the
    # history skips questions that left the queue.
    check c.select("q-n1")
    moveDir(dir / "queue" / "q-h", dir / "q-h-gone")
    c.rescan()
    check c.ids == @["q-n1", "q-n2"]
    c.history = @["q-n1", "q-h"]               # q-h left; q-n1 is the one on screen
    c.prev()
    check c.current == "q-n2"                   # neither: one back in the ranked list, wrapping
    check c.history.len == 0

suite "FastHTML Ask: setting a session's priority":
  test "every pending question of the session follows; the file is written atomically":
    let dir = freshDir("prio-set")
    let marker = dir / "hook-out"
    let hook = "printf '%s|%s|%s|%s|%s|%s|%s' \"$1\" \"$FASTHTML_ASK_ID\" \"$FASTHTML_ASK_PRIORITY\" " &
               "\"$FASTHTML_ASK_AH_SESSION_ID\" \"$FASTHTML_ASK_ASKER\" \"$FASTHTML_ASK_SURFACE\" " &
               "\"$FASTHTML_ASK_DIR\" > " & quoteShell(marker) & "; echo synced"
    # The hook is `sh -c '<cmd> <priority>'`: a function receives it as $1.
    let wrapped = "f() { " & hook & "; }; f"
    discard q(dir, "q-a1", "2026-12-16T10:00:00Z", "s-a", "h:a")
    discard q(dir, "q-b1", "2026-12-16T10:01:00Z", "s-b", "h:b")
    discard q(dir, "q-a2", "2026-12-16T10:02:00Z", "s-a", "h:a")
    writeOverrides(dir, %*{"by_session": {"s-z": "low"}, "note": "kept"})
    discard chmod((dir / "session-priorities.json").cstring, 0o644)
    let c = newCore(dir, newFakeClock(), wrapped)
    check c.select("q-b1")
    let r = c.setSessionPriority("q-a2", "urgent", sfWeb)
    check r.status == psOk
    check r.fromLevel == prNormal and r.toLevel == prUrgent
    check c.ids == @["q-a1", "q-a2", "q-b1"]
    check c.priorityOf(c.find("q-a1")).effective == prUrgent    # the other question of s-a
    check c.priorityOf(c.find("q-b1")).effective == prNormal
    check c.current == "q-b1"                                   # stays on screen
    let path = dir / "session-priorities.json"
    let j = parseFile(path)
    check j["by_session"]["s-a"].getStr == "urgent"
    check j["by_asker"]["h:a"].getStr == "urgent"
    check j["by_session"]["s-z"].getStr == "low"                # merged, not replaced
    check j["note"].getStr == "kept"
    var st: Stat
    check stat(path.cstring, st) == 0
    check (st.st_mode.int and 0o777) == 0o600
    check toSeq(walkDir(dir)).filterIt(".tmp-" in it.path).len == 0
    let ev = eventsNamed(dir, "priority.changed")
    check ev.len == 1
    check ev[0]["id"].getStr == "q-a2" and ev[0]["detail"].getStr == "normal -> urgent"
    check ev[0]["ah_session_id"].getStr == "s-a" and ev[0]["asker"].getStr == "h:a"
    c.waitHooks()
    check readFile(marker) == "urgent|q-a2|urgent|s-a|h:a|web|" & dir
    let synced = eventsNamed(dir, "priority.sync.delivered")
    check synced.len == 1 and synced[0]["detail"].getStr == "urgent: synced"
    # A second change reads back the level it replaces.
    let r2 = c.setSessionPriority("q-a1", "low", sfTui)
    check r2.fromLevel == prUrgent
    check eventsNamed(dir, "priority.changed")[1]["detail"].getStr == "urgent -> low"
    check c.ids == @["q-b1", "q-a1", "q-a2"]

  test "refusals: unknown question, bad level, no session; a failing hook is logged":
    let dir = freshDir("prio-refuse")
    discard q(dir, "q-1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-anon", "2026-12-16T10:01:00Z", "", "")
    let c = newCore(dir, newFakeClock(), "f() { echo broke >&2; exit 4; }; f")
    check c.setSessionPriority("q-404", "high").status == psUnknownQuestion
    check c.setSessionPriority("q-1", "highest").status == psBadLevel
    check c.setSessionPriority("q-1", "").status == psBadLevel
    check c.setSessionPriority("q-anon", "high").status == psNoSession
    check not fileExists(dir / "session-priorities.json")
    check eventsNamed(dir, "priority.changed").len == 0
    check c.setSessionPriority("q-1", "high").status == psOk
    c.waitHooks()
    let failed = eventsNamed(dir, "priority.sync.failed")
    check failed.len == 1
    check "exit 4" in failed[0]["detail"].getStr and "broke" in failed[0]["detail"].getStr
    check failed[0]["detail"].getStr.startsWith("high: ")

suite "FastHTML Ask: priority over HTTP":
  test "POST /api/priority, the state fields, Next and Prev":
    let dir = freshDir("prio-http")
    discard q(dir, "q-1", "2026-12-16T10:00:00Z", "s-1", "h:1")
    discard q(dir, "q-2", "2026-12-16T10:01:00Z", "s-2", "h:2",
              %*{"session_priority": "low", "priority_boost": true, "boost_reason": "needs a call"})
    discard q(dir, "q-3", "2026-12-16T10:02:00Z", "s-3", "h:3")
    let c = newCore(dir, newFakeClock())
    let srv = newAskServer(c, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let base = "http://127.0.0.1:" & $srv.port.int & "/t/tok/api/"
    proc call(path: string; body = ""; meth = HttpPost): (int, JsonNode) =
      let cl = newAsyncHttpClient()
      defer: cl.close()
      let r = waitFor cl.request(base & path, httpMethod = meth, body = body,
                                 headers = newHttpHeaders({"Content-Type": "application/json"}))
      let txt = waitFor r.body
      (r.code.int, (try: parseJson(txt) except CatchableError: newJNull()))
    let (sc, st) = call("state", meth = HttpGet)
    check sc == 200
    let q2 = st["questions"].elems.filterIt(it["id"].getStr == "q-2")[0]
    check q2["session_priority"].getStr == "low"
    check q2["priority_boost"].getBool and q2["boosted"].getBool
    check q2["boost_reason"].getStr == "needs a call"
    check q2["effective_priority"].getStr == "normal"
    check q2["priority_explanation"].getStr == "Normal priority · boosted from low: needs a call"
    let (qc, qj) = call("questions/q-2", meth = HttpGet)
    check qc == 200 and qj["effective_priority"].getStr == "normal" and qj["boosted"].getBool
    check call("priority", $(%*{"id": "q-3", "priority": "max"}))[0] == 400
    check call("priority", $(%*{"id": "q-3"}))[0] == 400
    check call("priority", "not json")[0] == 400
    check call("priority", $(%*{"id": "q-9", "priority": "high"}))[0] == 404
    check not fileExists(dir / "session-priorities.json")
    check c.current == "q-2"
    let (pc, pj) = call("priority", $(%*{"id": "q-3", "priority": "high"}))
    check pc == 200
    check pj["questions"][0]["id"].getStr == "q-3"
    check pj["current"]["id"].getStr == "q-2"           # the one on screen stays
    check parseFile(dir / "session-priorities.json")["by_session"]["s-3"].getStr == "high"
    let (nc, nj) = call("next", "{}")
    check nc == 200 and nj["current"]["id"].getStr == "q-3"
    check nj["current"]["session_priority"].getStr == "high"
    let (vc, vj) = call("prev", "{}")
    check vc == 200 and vj["current"]["id"].getStr == "q-2"

suite "FastHTML Ask: priority in the terminal":
  proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
    t.handleEvent(keyEvent(name, mods))
    t.paint()

  test "row 1 carries the tag and the boost reason; Alt+digits and plain digits off a text field":
    let dir = freshDir("prio-tui")
    discard q(dir, "q-1", "2026-12-16T10:00:00Z", "s-1", "h:1",
              %*{"priority_boost": true, "boost_reason": "deploy waits on this"})
    discard q(dir, "q-2", "2026-12-16T10:01:00Z", "s-2", "h:2", %*{"session_priority": "low"})
    let c = newCore(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(110, 40), c, "http://h:1/t/x/", dir)
    t.paint()
    check c.current == "q-1"
    var row1 = t.screenText[1]
    check "[HIGH+] Title q-1" in row1
    check "↑ deploy waits on this" in row1
    # Alt+1: urgent, the question stays.
    t.press("1", {modAlt})
    check c.priorityOf(c.find("q-1")).session == prUrgent
    check c.current == "q-1"
    check "[URGENT] Title q-1" in t.screenText[1]
    check "↑" notin t.screenText[1]                   # a boost does nothing on urgent
    check parseFile(dir / "session-priorities.json")["by_session"]["s-1"].getStr == "urgent"
    # The driver's spelling of the chord.
    t.handleEvent(keyEvent("alt+4"))
    t.paint()
    check c.priorityOf(c.find("q-1")).session == prLow
    check "[NORM+] Title q-1" in t.screenText[1]
    # Negative control: focus is on the Retries text field; "2" is typed there.
    check t.focusedKind == some(fkInput)
    let before = readFile(dir / "session-priorities.json")
    t.press("2")
    check t.fieldValue("Retries") == "32"
    check readFile(dir / "session-priorities.json") == before
    check c.priorityOf(c.find("q-1")).session == prLow
    # On the checkbox a plain digit sets the priority.
    t.press("tab")
    check t.focusedKind == some(fkCheckbox)
    t.press("2")
    check c.priorityOf(c.find("q-1")).session == prHigh
    check "[HIGH+] Title q-1" in t.screenText[1]
    check c.current == "q-1"
    # Next to the low question: its tag.
    t.press("n", {modCtrl})
    check c.current == "q-2"
    row1 = t.screenText[1]
    check "[LOW] Title q-2" in row1
    t.press("3", {modAlt})
    check not t.screenText[1].contains("[")           # an unboosted normal has no tag

# ---------------------------------------------------------------------------
# The blocking layer (FHA-AREQ20, operator 2026-12-18, Ledger R94): a live
# native question sorts above every urgent question; nothing else reaches it.
#
# falsifying_mutation: in `priority.rankCmp` drop the `blocking` comparison —
#   "blocking > urgent > high+ > high > normal+ > normal > low" fails (the
#   newest, blocking question sorts with the urgent ones by created_at).
# falsifying_mutation: in `store.parsePriorityFields` accept "blocking"
#   without a `native_question` — "blocking without native_question is
#   ignored" fails.
# falsifying_mutation: in `priority.resolve` let a `by_session` override win
#   over `nativeBlocking` (check it after the override) — "no override
#   demotes it" fails.
# vacuity_guard: the blocking question is the newest, so created_at order
#   alone would put it last; the urgent one is asserted present and urgent.
# negative_control: the operator's priority control on a blocking question
#   still sets its *session* level (by_session) and the question stays
#   blocking; "blocking" as a level is refused (400 / psBadLevel).

proc nativeQ(dir, id, at, session, asker: string; extra: JsonNode = nil): string =
  var e = %*{"session_priority": "blocking",
             "native_question": {"source": "ah+tmux", "tool_name": "AskUserQuestion",
                                 "ah_inbox_item_id": session & "@1", "host": "h", "window": "w",
                                 "pane_id": "%3", "tool_use_id": "toolu_1"}}
  if extra != nil:
    for k, v in extra: e[k] = v
  q(dir, id, at, session, asker, e)

suite "FastHTML Ask: the blocking layer (FHA-AREQ20)":
  test "blocking needs a native_question; without one it is ignored and named":
    var r = parseRequest($(%*{"id": "a", "session_priority": "blocking",
                               "native_question": {"source": "tmux", "tool_name": "AskUserQuestion"}}), "a")
    check r.nativeBlocking and r.nativeSource == "tmux" and r.nativeTool == "AskUserQuestion"
    check r.priorityProblems.len == 0
    check not r.hasSessionPriority                       # not a session level
    r = parseRequest($(%*{"id": "a", "session_priority": "blocking"}), "a")
    check not r.nativeBlocking
    check r.sessionPriority == prNormal
    check r.priorityProblems.len == 1 and "reserved for live native questions" in r.priorityProblems[0]
    r = parseRequest($(%*{"id": "a", "session_priority": "blocking", "native_question": "yes"}), "a")
    check not r.nativeBlocking
    check resolve(PriorityOverrides(), r).effective == prNormal

  test "resolve: the badge, the tag, no boost, and no override demotes it":
    var o = PriorityOverrides()
    o.bySession["s-n"] = prLow
    o.byAsker["h:n"] = prLow
    let r = parseRequest($(%*{"id": "n", "ah_session_id": "s-n", "asker": "h:n",
                               "session_priority": "blocking", "priority_boost": true,
                               "boost_reason": "please",
                               "native_question": {"source": "ah"}}), "n")
    let p = resolve(o, r)
    check p.blocking
    check p.source == psNative
    check p.level == "blocking"
    check p.effective == prUrgent                        # the strongest style
    check not p.boosted
    check p.explanation == BlockingBadge
    check BlockingBadge == "BLOCKING · native question — answering unblocks notifications"
    check p.tag == "[BLOCKING · native]"
    # A boost never reaches blocking: an urgent boosted question is urgent.
    let u = resolve(PriorityOverrides(), Request(id: "u", sessionPriority: prUrgent,
                                                 hasSessionPriority: true, priorityBoost: true))
    check not u.blocking and u.level == "urgent"

  test "blocking > urgent > high+ > high > normal+ > normal > low, on the list and Next":
    let dir = freshDir("prio-blocking")
    discard q(dir, "q-l", "2026-12-18T05:00:00Z", "s-l", "h:l", %*{"session_priority": "low"})
    discard q(dir, "q-n", "2026-12-18T05:01:00Z", "s-n", "h:n")
    discard q(dir, "q-nb", "2026-12-18T05:02:00Z", "s-nb", "h:nb",
              %*{"session_priority": "low", "priority_boost": true})   # NORM+
    discard q(dir, "q-h", "2026-12-18T05:03:00Z", "s-h", "h:h", %*{"session_priority": "high"})
    discard q(dir, "q-hb", "2026-12-18T05:04:00Z", "s-hb", "h:hb",
              %*{"session_priority": "high", "priority_boost": true})
    discard q(dir, "q-u", "2026-12-18T05:05:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    # vacuity guard: the blocking question is the newest of all.
    discard nativeQ(dir, "q-b", "2026-12-18T05:06:00Z", "s-b", "h:b")
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-b", "q-u", "q-hb", "q-h", "q-nb", "q-n", "q-l"]
    check c.priorityOf(c.find("q-u")).effective == prUrgent
    check c.current == "q-b"
    let st = c.stateJson
    check st["questions"].elems.mapIt(it["effective_priority"].getStr) ==
      @["blocking", "urgent", "high", "high", "normal", "normal", "low"]
    check st["questions"][0]["blocking"].getBool
    check st["questions"][0]["badge"].getStr == BlockingBadge
    check st["questions"][0]["native_source"].getStr == "ah+tmux"
    check st["questions"][0]["native_tool"].getStr == "AskUserQuestion"
    check st["questions"][0]["session_priority_source"].getStr == "native"
    check not st["questions"][1]["blocking"].getBool
    check not st["questions"][1].hasKey("badge")
    # A blocking question arriving while an urgent one is shown: never
    # replaces it, and Next goes to it first.
    let dir2 = freshDir("prio-blocking-next")
    discard q(dir2, "q-u", "2026-12-18T05:00:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    discard q(dir2, "q-u2", "2026-12-18T05:01:00Z", "s-u2", "h:u2", %*{"session_priority": "urgent"})
    let clock = newFakeClock()
    let c2 = newCore(dir2, clock)
    check c2.current == "q-u"
    discard nativeQ(dir2, "q-b", "2026-12-18T05:02:00Z", "s-b", "h:b")
    c2.rescan()
    check c2.current == "q-u"
    check c2.ids[0] == "q-b"
    c2.next()
    check c2.current == "q-b"

  test "no override demotes it; the operator's level is the session's; blocking is not a level":
    let dir = freshDir("prio-blocking-override")
    discard q(dir, "q-u", "2026-12-18T05:00:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    discard nativeQ(dir, "q-b", "2026-12-18T05:01:00Z", "s-b", "h:b")
    writeOverrides(dir, %*{"by_session": {"s-b": "low"}, "by_asker": {"h:b": "low"}})
    let c = newCore(dir, newFakeClock())
    check c.ids == @["q-b", "q-u"]
    check c.priorityOf(c.find("q-b")).blocking
    # negative control: setting a level on it writes the session's level, and
    # the question stays blocking; "blocking" itself is refused.
    check c.setSessionPriority("q-b", "blocking").status == psBadLevel
    let r = c.setSessionPriority("q-b", "high")
    check r.status == psOk
    check parseFile(dir / "session-priorities.json")["by_session"]["s-b"].getStr == "high"
    check c.priorityOf(c.find("q-b")).blocking
    check c.ids == @["q-b", "q-u"]

  test "the terminal's row 1 tag; the web shell's locked selector, no banner (FHA-M19)":
    let dir = freshDir("prio-blocking-tui")
    discard nativeQ(dir, "q-b", "2026-12-18T05:01:00Z", "s-b", "h:b")
    discard q(dir, "q-u", "2026-12-18T05:00:00Z", "s-u", "h:u", %*{"session_priority": "urgent"})
    let c = newCore(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(140, 40), c, "http://h:1/t/x/", dir)
    t.paint()
    check c.current == "q-b"
    check "[BLOCKING · native] Title q-b" in t.screenText[1]
    t.handleEvent(keyEvent("n", {modCtrl}))
    t.paint()
    check c.current == "q-u"
    check "[URGENT] Title q-u" in t.screenText[1]
    check "BLOCKING" notin t.screenText[1]
    # The shell has no banner (FHA-M19): the selector, locked, reads Blocking.
    let shell = readFile(currentSourcePath().parentDir.parentDir /
                         "src/isonim_tui/fasthtml/ask/kit/shell.html")
    check "id=\"blocking\"" notin shell
    check BlockingBadge notin shell
    check "value=\"blocking\" disabled hidden" in shell
    check "cur.blocking" in shell
