## test_fasthtml_ask_tags_and_search — free-form question tags and the tag /
## session filter (FHA-REQ27, docs/fasthtml-ask.md "Tags and the filter").
##
## 1. `tags.normalizeTags`: the one reading of `request.json`'s `tags`,
##    including the characters a tag may not hold (Cc, Cf, Zl, Zp) and `#`
##    right after whitespace; letters, marks and symbols of other scripts
##    are kept (negative control).
## 2. `tags.parseFilter` / `matches`: the filter grammar and its matching.
## 3. JSON: `tags` in `stateJson().questions[]`, `current`,
##    `GET /api/questions/<id>` and `GET /api/question/<id>` (pending,
##    answered, withdrawn), served by the real server on loopback sockets.
## 4. A tags-only rewrite of `request.json` applied in place: the state's
##    `version` moves, `page_key` / `reloads` do not, and the terminal keeps
##    what the operator typed; a title edit still reloads (negative control).
## 5. Scoped navigation: the core's Next / Prev / after-Send within a filter,
##    and the same over HTTP (`POST /api/next|prev|answer` with `"filter"`),
##    `GET /api/questions/filter`.
## 6. The terminal (`AskTui`, headless harness): tags on the origin row, a
##    click on a tag and on the label filtering, `Ctrl+T`, the scoped row 0
##    and `Ctrl+N` / `Ctrl+P`; no control or format character (C1 CSI, a
##    bidi override) reaching the screen from the prompt (typed or pasted),
##    the filter chip, "0 matches" or a session label; the client pane
##    showing tags and refusing `Ctrl+T`.
## 7. HTML metacharacters in tags and session names kept as data.
## 8. Tags that are not well-formed UTF-8 (RFC 3629: overlongs, surrogates,
##    above U+10FFFF, missing or stray continuation bytes) dropped; an
##    over-long filter cut to 1 KiB on a character boundary, never blocking
##    Prev / Next / Send.
##
## Everything is real (files, server, sockets, renderer) except the clock
## (`FakeClock`, fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `core.navNext` drop `and n.inScope(q)` — "Next
##   cycles exactly M" fails (Next leaves the tag's questions).
## falsifying_mutation: in `core.rescan` drop the `tagsOnlyChange` branch —
##   "a tags-only rewrite" fails (`reloads` becomes 1, `page_key` changes,
##   the typed value is replaced by the page's default).
## falsifying_mutation: in `store.addOrigin` drop `j["tags"] = %r.tags` —
##   "tags in every JSON" fails.
## falsifying_mutation: in `tags.isForbidden` keep only the old ASCII rule
##   (`r <= 0x1F or r == 0x7F`) — the C1/NEL, bidi, zero-width/format and
##   U+2028/U+2029 cases fail.
## falsifying_mutation: in `tags.invalidTag` drop the `#`-after-whitespace
##   check — "a # right after whitespace drops the tag" fails.
## falsifying_mutation: in `tui.originLine` skip the tags — the terminal's
##   tag cases fail (no `#sitting-at:desk-pc` on row 2).
## falsifying_mutation: in `tags.normalizeTags` use the standard library's
##   `validateUtf8` again — "ill-formed UTF-8" fails (overlongs and
##   surrogates kept).
## falsifying_mutation: in `tui.filterKey` accept any key `>= 0x20` but DEL,
##   or in the prompt's paste take the text as is — "typed and pasted into
##   the filter prompt" fails (CSI / a bidi override in the prompt).
## falsifying_mutation: in `tui.applyFilter` keep the query as given — "the
##   chip and 0 matches" fails.
## falsifying_mutation: in `tui.applyFilter` assign `t.filterPrompt = FilterPrompt()`
##   before reading `query` — AddressSanitizer reports a heap-use-after-free
##   when Enter applies `t.filterPrompt.text` ("Enter applies the text the
##   filter prompt holds"). Without the sanitizer the freed bytes often still
##   spell the typed filter, so the suite can pass.
## falsifying_mutation: in `store.originField` strip only C0 / DEL — "a
##   session label carrying CSI" fails.
## falsifying_mutation: in `server.tabNav` refuse a filter over 1 KiB — "an
##   over-long filter" fails (400 on Next and Send).
## vacuity_guard: every fixture's `tags` is read back from disk and asserted
##   non-empty (and the untagged one empty) before any filter result is
##   checked; every navigation case asserts M has more than one question and
##   the queue has questions outside M.
## negative_control: `tag:none-such` matches nothing — Next / Prev move
##   nothing in the core, over HTTP (`filter_count: 0`, the same id) and on
##   the terminal; a title edit (not tags-only) reloads the page.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, sets]
from std/unicode import runes
import isonim_tui/cells
import isonim_tui/events
import isonim_tui/testing/harness
import isonim_tui/text/width
import isonim_tui/fasthtml/ask/[store, core, server, tui, client, tags, question]
import ./fasthtml_ask_fixtures

proc norm(j: JsonNode): seq[string] = normalizeTags(j)

suite "normalizeTags: request.json's tags":
  test "strings kept as written, in order":
    check norm(%*["sitting-at:desk-pc", "release 1.4", "Δ-team"]) == @["sitting-at:desk-pc", "release 1.4", "Δ-team"]

  test "non-strings ignored, the question not rejected":
    check norm(%*[1, true, nil, {"a": 1}, ["x"], "ok"]) == @["ok"]
    let r = parseRequest($(%*{"id": "tq-1", "title": "t", "tags": [3, "a"]}), "tq-1")
    check r.tags == @["a"]

  test "whitespace trimmed, ASCII and Unicode; empty dropped":
    check norm(%*["  a  ", "\tb\n", " c ", "   ", ""]) == @["a", "b", "c"]

  test "control characters drop the tag":
    check norm(%*["a\x01b", "x\x7fy", "esc\e[31m", "fine"]) == @["fine"]

  test "C1 controls and NEL drop the tag (Cc)":
    check norm(%*["a\u0080b", "nel\u0085x", "end\u009f", "\u0085lead", "ok"]) == @["ok"]

  test "bidi marks, embeddings, overrides and isolates drop the tag (Cf)":
    for c in ["\u202A", "\u202B", "\u202C", "\u202D", "\u202E", "\u2066", "\u2067", "\u2068",
              "\u2069", "\u200E", "\u200F", "\u061C"]:
      checkpoint c.toHex
      check norm(%*["evil" & c & "tag", "fine"]) == @["fine"]

  test "zero-width and other format characters drop the tag (Cf)":
    for c in ["\u200B", "\u200C", "\u200D", "\uFEFF", "\u00AD", "\u2060", "\u2064", "\u0600",
              "\u180E", "\uFFF9", "\u{E0001}", "\u{E0041}"]:
      checkpoint c.toHex
      check norm(%*["zero" & c & "width", c & "lead", "trail" & c, "fine"]) == @["fine"]

  test "line and paragraph separators drop the tag (Zl, Zp), even at the ends":
    check norm(%*["a\u2028b", "a\u2029b", "\u2028a", "b\u2029", "ok"]) == @["ok"]

  test "a # right after whitespace drops the tag; # elsewhere is kept":
    check norm(%*["a #b", "a\u00a0#b", "a\t#b", "  #lead-ok", "c#d", "#e", "f# g", "ok"]) ==
      @["#lead-ok", "c#d", "#e", "f# g", "ok"]

  test "invalid UTF-8 drops the tag":
    check norm(%*["bad\xff\xfe", "\xc3", "ok"]) == @["ok"]

  test "ill-formed UTF-8 (RFC 3629) drops the tag: overlongs, surrogates, > U+10FFFF":
    const bad = [
      "a\xc0\xaf", "a\xc1\xbf",                 # overlong 2-byte ('/' and DEL)
      "a\xe0\x80\xaf", "a\xe0\x9f\xbf",         # overlong 3-byte
      "a\xf0\x80\x80\xaf", "a\xf0\x8f\xbf\xbf", # overlong 4-byte
      "a\xed\xa0\x80", "a\xed\xbf\xbf",         # surrogates U+D800, U+DFFF
      "a\xf4\x90\x80\x80", "a\xf5\x80\x80\x80", "a\xf7\xbf\xbf\xbf", # above U+10FFFF
      "a\xe2\x28\xa1", "a\xe2\x82\x28",         # a continuation byte missing
      "a\x80b", "a\xe2\x82", "a\xf0\x9f\x99"]   # stray continuation; truncated at the end
    for b in bad:
      checkpoint b.toHex
      check not isStrictUtf8(b)
      check norm(%*[b, "ok"]) == @["ok"]

  test "negative control: the edges of well-formed UTF-8 are kept":
    const good = [
      "\xc2\x80x", "\xdf\xbf", "\xe0\xa0\x80", "\xed\x9f\xbf", "\xee\x80\x80",
      "\xef\xbf\xbd", "\xf0\x90\x80\x80", "\xf4\x8f\xbf\xbf"]
    for g in good:
      checkpoint g.toHex
      check isStrictUtf8(g)
    # U+0080 alone is a C1 control (Cc): well-formed, still not a tag.
    check norm(%*["\xdf\xbf", "\xe0\xa0\x80", "\xed\x9f\xbf", "\xf0\x90\x80\x80",
                  "\xf4\x8f\xbf\xbf"]).len == 5

  test "negative control: letters, marks and symbols of other scripts are kept":
    check norm(%*["Δ-team", "日本語", "e\u0301", "emoji-🙂", "a\u00a0b"]) ==
      @["Δ-team", "日本語", "e\u0301", "emoji-🙂", "a\u00a0b"]

  test "longer than 128 bytes: cut on a character boundary":
    let long = repeat("a", 127) & "éé"                 # 131 bytes; é is 2 bytes
    let got = norm(%*[long])
    check got.len == 1
    check got[0].len <= MaxTagBytes
    check got[0] == repeat("a", 127)                   # the é at 127..128 does not fit whole
    let exact = repeat("b", 128)
    check norm(%*[exact]) == @[exact]

  test "case-insensitive duplicates: the first spelling kept":
    check norm(%*["Desk-PC", "desk-pc", "DESK-PC", "laptop", "Laptop "]) == @["Desk-PC", "laptop"]

  test "at most 32":
    var many = newJArray()
    for i in 0 ..< 40: many.add %("t" & $i)
    let got = norm(many)
    check got.len == MaxTags
    check got[0] == "t0" and got[^1] == "t31"

  test "tags absent, null or not an array: none":
    check norm(nil).len == 0
    check norm(newJNull()).len == 0
    check norm(%"a,b").len == 0
    check parseRequest($(%*{"id": "tq-1", "title": "t"}), "tq-1").tags.len == 0
    check parseRequest($(%*{"id": "tq-1", "title": "t", "tags": {"a": 1}}), "tq-1").tags.len == 0

suite "parseFilter / matches: the filter grammar":
  proc kinds(q: string): seq[(string, string)] =
    for t in parseFilter(q).terms: result.add ($t.kind, t.value)

  test "prefixes, #, bare words, empty terms":
    check kinds("tag:a #b session:c from:d e") ==
      @[("tag", "a"), ("tag", "b"), ("session", "c"), ("session", "d"), ("any", "e")]
    check kinds("TAG:x Session:y") == @[("tag", "x"), ("session", "y")]
    check kinds("tag: # session:  ").len == 0
    check not parseFilter("   ").active
    check kinds("tag:sitting-at:desk-pc") == @[("tag", "sitting-at:desk-pc")]

  test "quotes hold spaces; escapes; a prefix inside quotes is a word":
    check kinds("tag:\"sitting at desk\"") == @[("tag", "sitting at desk")]
    check kinds("\"tag:x y\"") == @[("any", "tag:x y")]
    check kinds("tag:\"a \\\"q\\\" \\\\b\"") == @[("tag", "a \"q\" \\b")]
    check kinds("tag:\"never closed") == @[("tag", "never closed")]

  test "quoteFilterValue round-trips through parseFilter":
    for v in ["plain", "with space", "q\"uote", "back\\slash", "sitting-at:desk-pc", "é ü"]:
      let f = parseFilter(tagFilter(v))
      check f.terms.len == 1 and f.terms[0].kind == ftTag and f.terms[0].value == v
      let g = parseFilter(sessionFilter(v))
      check g.terms.len == 1 and g.terms[0].kind == ftSession and g.terms[0].value == v
    check tagFilter("a b") == "tag:\"a b\""
    check tagFilter("ab") == "tag:ab"

  test "matching: exact tags, whole-name sessions, bare substrings, AND, case":
    let tg = @["Sitting-At:Desk-PC", "release"]
    let ss = @["host-a:w1 · via mgr", "host-a:w1", "mgr", "5f3e9a2c-1111", "host-a", "w1"]
    check parseFilter("tag:sitting-at:desk-pc").matches(tg, ss)
    check not parseFilter("tag:sitting-at").matches(tg, ss)       # a tag is matched whole
    check parseFilter("#RELEASE").matches(tg, ss)
    check parseFilter("session:host-a:w1").matches(tg, ss)
    check not parseFilter("session:host-a:w").matches(tg, ss)     # not inside a longer name
    check not parseFilter("session:w10").matches(tg, ss)
    check parseFilter("session:5f3e9a2c-1111").matches(tg, ss)
    check not parseFilter("session:5f3e9a2c").matches(tg, ss)      # `-` is part of a name
    check parseFilter("5f3e9a2c").matches(tg, ss)                  # bare: any part
    check parseFilter("desk").matches(tg, ss)                      # bare: any part of a tag
    check parseFilter("A:W1").matches(tg, ss)                      # bare: any part of a session field
    check parseFilter("desk host-a").matches(tg, ss)
    check not parseFilter("desk host-b").matches(tg, ss)           # every term must match
    check parseFilter("").matches(tg, ss)
    check not parseFilter("tag:x").matches(@[], @[])

# ----------------------------------------------------------------------------
# Fixtures
# ----------------------------------------------------------------------------

const
  Q1 = "tq-01"   ## desk-pc + release, host-a:w1
  Q2 = "tq-02"   ## Desk-PC (other case), host-b:w2
  Q3 = "tq-03"   ## laptop, host-a:w10
  Q4 = "tq-04"   ## desk-pc, host-a:w1, high priority (ranked first)
  Q5 = "tq-05"   ## no tags, host-c:w5
  QA = "tq-0a"   ## answered, tagged
  QW = "tq-0b"   ## withdrawn, tagged
  DeskTag = "sitting-at:desk-pc"
  DeskFilter = "tag:sitting-at:desk-pc"

proc setupDir(dir: string) =
  discard addQuestion(dir, Q1, "Desk PC one", createdAt = "2026-12-23T10:00:00Z",
    extra = %*{"asker": "host-a:w1", "manager": "", "ah_session_id": "s-aaa-111",
               "tags": [DeskTag, "release"]})
  discard addQuestion(dir, Q2, "Desk PC two", createdAt = "2026-12-23T10:01:00Z",
    extra = %*{"asker": "host-b:w2", "manager": "", "ah_session_id": "s-bbb-222",
               "tags": ["Sitting-At:Desk-PC"]})
  discard addQuestion(dir, Q3, "Laptop", createdAt = "2026-12-23T10:02:00Z",
    extra = %*{"asker": "host-a:w10", "manager": "", "ah_session_id": "s-ccc-333",
               "tags": ["sitting-at:laptop"]})
  discard addQuestion(dir, Q4, "Desk PC three", createdAt = "2026-12-23T10:03:00Z",
    extra = %*{"asker": "host-a:w1", "manager": "", "ah_session_id": "s-aaa-111",
               "session_priority": "high", "tags": [DeskTag]})
  discard addQuestion(dir, Q5, "No tags", createdAt = "2026-12-23T10:04:00Z",
    extra = %*{"asker": "host-c:w5", "manager": "", "ah_session_id": "s-ddd-444"})
  discard addQuestion(dir, QA, "Answered tagged", createdAt = "2026-12-23T09:00:00Z",
    extra = %*{"asker": "host-a:w1", "manager": "", "tags": [DeskTag, "done"]})
  createDir(dir / "answers")
  writeFile(dir / "answers" / (QA & ".json"), $(%*{"id": QA, "answered_at": "2026-12-23T09:05:00.000Z",
    "surface": "web", "response": {"budget": 4}, "values": {"budget": 4}, "comment": "", "revision": 1}))
  let wdir = addQuestion(dir, QW, "Withdrawn tagged", createdAt = "2026-12-23T08:00:00Z",
    extra = %*{"asker": "host-a:w1", "manager": "", "tags": ["gone"]})
  createDir(dir / "withdrawn")
  moveDir(wdir, dir / "withdrawn" / QW)

proc diskTags(dir, sub, id: string): JsonNode =
  parseJson(readFile(dir / sub / id / "request.json")){"tags"}

proc newCoreOn(dir: string; clock: FakeClock): AskCore =
  result = newAskCore(initStore(dir), 15, nil, clock.fn)
  result.rescan()

proc order(c: AskCore): seq[string] = c.questions.mapIt(it.id)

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
  result.core = newCoreOn(result.dir, result.clock)
  discard result.core.select(Q5)
  result.server = newAskServer(result.core, "127.0.0.1", 0, "tok-tags")
  asyncCheck result.server.serve()
  result.t = "http://127.0.0.1:" & $result.server.port.int & "/t/tok-tags/"
  writeFile(result.dir / "url", result.t & "\n")

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

proc call(url: string; meth = HttpGet; body: JsonNode = nil): (int, JsonNode) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = meth, body = (if body == nil: "" else: $body),
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  let text = waitFor r.body
  (r.code.int, (try: parseJson(text) except CatchableError: %*{"raw": text}))

proc entry(s: JsonNode; id: string): JsonNode =
  for e in s["questions"]:
    if e["id"].getStr == id: return e
  nil

proc strs(j: JsonNode): seq[string] =
  if j != nil and j.kind == JArray:
    for e in j: result.add e.getStr

suite "tags in every JSON a surface reads":
  test "vacuity guard: the fixtures carry their tags on disk":
    let dir = freshDir("tags-disk")
    setupDir(dir)
    check diskTags(dir, "queue", Q1).len == 2
    check diskTags(dir, "queue", Q2).len == 1
    check diskTags(dir, "queue", QA).len == 2
    check diskTags(dir, "withdrawn", QW).len == 1
    check diskTags(dir, "queue", Q5) == nil

  test "questions[], current, api/questions, api/question (pending, answered, withdrawn)":
    let f = start("tags-json")
    defer: f.stop()
    discard f.core.select(Q1)
    let s = f.core.stateJson
    check s.entry(Q1){"tags"}.strs == @[DeskTag, "release"]
    check s.entry(Q2){"tags"}.strs == @["Sitting-At:Desk-PC"]
    check s.entry(Q5){"tags"} != nil and s.entry(Q5){"tags"}.kind == JArray and s.entry(Q5){"tags"}.len == 0
    check s["current"]{"tags"}.strs == @[DeskTag, "release"]
    let (c1, d) = call(f.t & "api/questions/" & Q1)
    check c1 == 200 and d{"tags"}.strs == @[DeskTag, "release"]
    for (id, status, want) in [(Q1, "pending", @[DeskTag, "release"]), (QA, "answered", @[DeskTag, "done"]),
                               (QW, "withdrawn", @["gone"])]:
      let (code, r) = call(f.t & "api/question/" & id)
      check code == 200
      check r["status"].getStr == status
      check r{"tags"}.strs == want

suite "tags change without a reload":
  test "a tags-only rewrite: version moves, page_key does not, the typed draft stays":
    let dir = freshDir("tags-live")
    setupDir(dir)
    let clock = newFakeClock()
    let core = newCoreOn(dir, clock)
    discard core.select(Q5)
    let t = newAskTui(newTerminalTestHarness(100, 30), core, "http://example.test/t/abc/", dir)
    t.paint()
    check "No tags" in t.screenText[1]
    check t.focusedLabel == "Retries"
    t.typeText("7")
    t.paint()
    let typed = t.fieldValue("Retries")
    check typed == "37"                                        # vacuity: the operator typed
    let before = core.stateJson
    let key0 = before.entry(Q5)["page_key"].getStr
    check before.entry(Q5){"tags"}.strs.len == 0
    # The asker adds tags (and updated_at), nothing else.
    let p = dir / "queue" / Q5 / "request.json"
    var j = parseJson(readFile(p))
    j["tags"] = %*["sitting-at:desk-pc", "urgent-ish"]
    j["updated_at"] = %"2026-12-23T11:00:00Z"
    writeFile(p, $j)
    let v0 = core.version
    core.rescan()
    check core.version > v0
    let after = core.stateJson
    check after.entry(Q5){"tags"}.strs == @["sitting-at:desk-pc", "urgent-ish"]
    check after["current"]{"tags"}.strs == @["sitting-at:desk-pc", "urgent-ish"]
    check after.entry(Q5)["page_key"].getStr == key0
    check after.entry(Q5)["reloads"].getInt == 0
    check "Updated" notin core.notice
    t.paint()
    check t.fieldValue("Retries") == typed                     # the draft is untouched
    check "#sitting-at:desk-pc" in t.screenText[2]
    # Again, removing them: still no reload.
    j["tags"] = newJArray()
    writeFile(p, $j)
    core.rescan()
    check core.stateJson.entry(Q5){"tags"}.strs.len == 0
    check core.stateJson.entry(Q5)["reloads"].getInt == 0
    t.paint()
    check t.fieldValue("Retries") == typed

  test "negative control: a title edit is an edit in place (reloaded)":
    let dir = freshDir("tags-live-neg")
    setupDir(dir)
    let core = newCoreOn(dir, newFakeClock())
    let p = dir / "queue" / Q5 / "request.json"
    var j = parseJson(readFile(p))
    j["tags"] = %*["x"]
    j["title"] = %"No tags, renamed"
    writeFile(p, $j)
    core.rescan()
    let e = core.stateJson.entry(Q5)
    check e["reloads"].getInt == 1
    check e{"tags"}.strs == @["x"]
    check e["title"].getStr == "No tags, renamed"

# ----------------------------------------------------------------------------
# Navigation within a filter
# ----------------------------------------------------------------------------

proc tabNav(core: AskCore; current, filter: string): NavState =
  NavState(current: current, filter: parseFilter(filter))

suite "Next / Prev / Send within a filter":
  test "vacuity guard: the queue order and the filter's matches":
    let core = newCoreOn(freshDir("nav-vacuity"), newFakeClock())
    discard
    let dir = freshDir("nav-vacuity2")
    setupDir(dir)
    let c = newCoreOn(dir, newFakeClock())
    check c.order == @[Q4, Q1, Q2, Q3, Q5]
    check c.filterIds(parseFilter(DeskFilter)) == @[Q4, Q1, Q2]
    check c.filterIds(parseFilter("session:host-a:w1")) == @[Q4, Q1]
    check c.filterIds(parseFilter("host-a")) == @[Q4, Q1, Q3]
    check c.filterIds(parseFilter("desk")) == @[Q4, Q1, Q2]
    check c.filterIds(parseFilter("#desk-pc")).len == 0          # a tag is matched whole
    check c.filterIds(parseFilter(DeskFilter & " session:host-b:w2")) == @[Q2]
    check c.filterIds(parseFilter("")) == c.order
    check core.questions.len == 0

  test "activation moves a viewer outside M to M's top; Next cycles exactly M":
    let dir = freshDir("nav-cycle")
    setupDir(dir)
    let c = newCoreOn(dir, newFakeClock())
    var n = c.tabNav(Q5, DeskFilter)
    check c.activateFilter(n)
    check n.current == Q4 and n.history == @[Q5]
    var seen: seq[string] = @[n.current]
    for _ in 0 ..< 8:
      check c.navNext(n)
      seen.add n.current
    check seen == @[Q4, Q1, Q2, Q4, Q1, Q2, Q4, Q1, Q2]
    # Without a filter the same walk covers the whole queue (control).
    var m = NavState(current: Q4, swept: [Q4].toHashSet)   # a tab's `seen` holds its first question
    var all: seq[string] = @[Q4]
    for _ in 0 ..< 5:
      discard c.navNext(m)
      all.add m.current
    check all == @[Q4, Q1, Q2, Q3, Q5, Q4]

  test "Prev walks back within M, then steps backward in M":
    let dir = freshDir("nav-prev")
    setupDir(dir)
    let c = newCoreOn(dir, newFakeClock())
    var n = c.tabNav(Q5, DeskFilter)
    discard c.activateFilter(n)
    discard c.navNext(n)                # Q1
    discard c.navNext(n)                # Q2
    check n.current == Q2
    check c.navPrev(n) and n.current == Q1
    check c.navPrev(n) and n.current == Q4
    # History left: Q5, outside M and not held: skipped; then a step back in M.
    check c.navPrev(n) and n.current == Q2
    check c.navPrev(n) and n.current == Q1
    check n.current in c.filterIds(n.filter).toHashSet

  test "Prev still reaches a held send outside M; after Send, M's top unheld":
    let dir = freshDir("nav-held")
    setupDir(dir)
    let c = newCoreOn(dir, newFakeClock())
    check c.submit(Q5, %*{"budget": 3, "alert": true, "why": ""}, moveCurrent = false).status == ssHeld
    var n = NavState(current: Q4, history: @[Q5], filter: parseFilter(DeskFilter))
    check c.navPrev(n) and n.current == Q5          # held: reachable to cancel
    # Send Q4 within the filter: the move goes to M's top unheld (Q1).
    var s = NavState(current: Q4, filter: parseFilter(DeskFilter))
    check c.submit(Q4, %*{"budget": 3, "alert": true, "why": ""}, moveCurrent = false).status == ssHeld
    check c.navAfterSubmit(s) and s.current == Q1 and s.history == @[Q4]
    # Every match held: the viewer stays on the held one.
    check c.submit(Q1, %*{"budget": 3, "alert": true, "why": ""}, moveCurrent = false).status == ssHeld
    check c.submit(Q2, %*{"budget": 3, "alert": true, "why": ""}, moveCurrent = false).status == ssHeld
    var z = NavState(current: Q2, filter: parseFilter(DeskFilter))
    check not c.navAfterSubmit(z)
    check z.current == Q2

  test "negative control: a filter with no match moves nothing":
    let dir = freshDir("nav-zero")
    setupDir(dir)
    let c = newCoreOn(dir, newFakeClock())
    var n = c.tabNav(Q3, "tag:none-such")
    check c.filterIds(n.filter).len == 0
    check not c.activateFilter(n)
    check not c.navNext(n)
    check not c.navPrev(n)
    check n.current == Q3

suite "HTTP: the tab's filter":
  test "POST api/next / api/prev with filter: within M, filter_count":
    let f = start("http-filter-nav")
    defer: f.stop()
    var body = %*{"tab": true, "current": Q5, "seen": [], "history": [], "filter": DeskFilter}
    var got: seq[string] = @[]
    for _ in 0 ..< 6:
      let (code, j) = call(f.t & "api/next", HttpPost, body)
      check code == 200
      check j["filter_count"].getInt == 3
      got.add j["id"].getStr
      body["current"] = j["id"]
      body["seen"] = j["seen"]
      body["history"] = j["history"]
    check got == @[Q4, Q1, Q2, Q4, Q1, Q2]
    let (code, p) = call(f.t & "api/prev", HttpPost, body)
    check code == 200 and p["id"].getStr == Q1
    check f.core.current == Q5                       # the terminal's question never moved

  test "negative control: no match moves nothing (filter_count 0); a filter not a string is 400":
    let f = start("http-filter-zero")
    defer: f.stop()
    let (code, j) = call(f.t & "api/next", HttpPost,
                         %*{"tab": true, "current": Q3, "seen": [], "history": [], "filter": "tag:none-such"})
    check code == 200 and j["id"].getStr == Q3 and j["filter_count"].getInt == 0
    check call(f.t & "api/next", HttpPost, %*{"tab": true, "current": Q3, "filter": 3})[0] == 400

  test "Send with filter: next_id is M's top unheld":
    let f = start("http-filter-send")
    defer: f.stop()
    let (code, j) = call(f.t & "api/questions/" & Q4 & "/answer", HttpPost,
      %*{"response": {"budget": 3}, "tab": true, "current": Q4, "seen": [Q4], "history": [],
         "filter": DeskFilter})
    check code == 202
    check j["next_id"].getStr == Q1
    check j["filter_count"].getInt == 3
    check j["next_detail"]["id"].getStr == Q1
    # Without the filter the move goes to the queue's top unheld (also Q1 here,
    # so use a session filter whose top differs: host-b:w2 → Q2).
    let (c2, k) = call(f.t & "api/questions/" & Q1 & "/answer", HttpPost,
      %*{"response": {"budget": 3}, "tab": true, "current": Q1, "seen": [], "history": [],
         "filter": "session:host-b:w2"})
    check c2 == 202 and k["next_id"].getStr == Q2

  test "an over-long filter is cut on a character boundary, never blocking Prev / Next / Send":
    let f = start("http-filter-long")
    defer: f.stop()
    # 400 CJK characters: 400 UTF-16 code units in the browser, 1200 UTF-8
    # bytes on the server. The cut keeps whole characters within 1 KiB.
    let long = "tag:" & repeat("日", 400)
    check long.len > MaxFilterBytes
    let cut = cutUtf8(long, MaxFilterBytes)
    check cut.len == 4 + 340 * 3 and isStrictUtf8(cut)
    let (code, j) = call(f.t & "api/next", HttpPost,
                         %*{"tab": true, "current": Q3, "seen": [], "history": [], "filter": long})
    check code == 200 and j["filter_count"].getInt == 0 and j["id"].getStr == Q3
    let (c2, k) = call(f.t & "api/questions/" & Q3 & "/answer", HttpPost,
      %*{"response": {"budget": 3}, "tab": true, "current": Q3, "seen": [Q3], "history": [],
         "filter": long})
    check c2 == 202                                   # the answer is taken
    check k["filter_count"].getInt == 0
    # Negative control: a filter of exactly 1 KiB of ASCII is kept whole and still scopes.
    let exact = DeskFilter & repeat(" ", MaxFilterBytes - DeskFilter.len)
    check exact.len == MaxFilterBytes and cutUtf8(exact, MaxFilterBytes) == exact
    let (c3, m) = call(f.t & "api/next", HttpPost,
                       %*{"tab": true, "current": Q5, "seen": [], "history": [], "filter": exact})
    check c3 == 200 and m["filter_count"].getInt == 3

  test "GET api/questions/filter":
    let f = start("http-filter-route")
    defer: f.stop()
    let (code, j) = call(f.t & "api/questions/filter?filter=" & "tag%3Asitting-at%3Adesk-pc")
    check code == 200
    check j["ids"].strs == @[Q4, Q1, Q2]
    check j["count"].getInt == 3 and j["pending"].getInt == 5
    check j["terms"][0]["kind"].getStr == "tag" and j["terms"][0]["value"].getStr == DeskTag
    let (c2, all) = call(f.t & "api/questions/filter")
    check c2 == 200 and all["count"].getInt == 5
    check call(f.t & "api/questions/filter?filter=" & repeat("y", MaxFilterBytes + 1))[0] == 400
    check call("http://127.0.0.1:" & $f.server.port.int & "/api/questions/filter")[0] == 401

  test "the bootstrap redirect keeps filter":
    let f = start("http-filter-redirect")
    defer: f.stop()
    let base = "http://127.0.0.1:" & $f.server.port.int
    let c = newAsyncHttpClient(maxRedirects = 0)
    defer: c.close()
    let r = waitFor c.request(base & "/t/tok-tags?q=" & Q1 & "&filter=tag%3Ax", httpMethod = HttpGet)
    check r.code.int == 303
    check r.headers.getOrDefault("location").toString == "/?q=" & Q1 & "&filter=tag%3Ax"

# ----------------------------------------------------------------------------
# The terminal
# ----------------------------------------------------------------------------

proc colOf(line, needle: string): int =
  let b = line.find(needle)
  if b < 0: -1 else: displayWidth(line[0 ..< b])

proc click(t: AskTui; row, col: int) =
  t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
  t.paint()

proc tuiOn(name, id: string; cols = 100; rows = 30): (string, AskCore, AskTui) =
  let dir = freshDir(name)
  setupDir(dir)
  let core = newCoreOn(dir, newFakeClock())
  discard core.select(id)
  let t = newAskTui(newTerminalTestHarness(cols, rows), core, "http://example.test/t/abc/", dir)
  t.paint()
  (dir, core, t)

suite "terminal: tags, clicks and Ctrl+T":
  test "row 2: From <label> · #tags, in magenta; type · id at the right":
    let (_, _, t) = tuiOn("tui-tags-row", Q1)
    let s = t.screenText
    check "Desk PC one" in s[1]
    check s[2].startsWith(" From host-a:w1 · #" & DeskTag & " #release")
    let c = colOf(s[2], "#release")
    check t.h.cellAt(2, c).fg == ansiColor(acBrightMagenta)
    check s[2].strip.endsWith("custom_form · " & Q1)

  test "narrow: the tags are cut with …, the label stays":
    let (_, _, t) = tuiOn("tui-tags-narrow", Q1, cols = 40)
    let s = t.screenText
    check s[2].startsWith(" From host-a:w1 · #sitting")
    check "…" in s[2]
    check displayWidth(s[2]) <= 40

  test "tags without an origin: a Tags row":
    let dir = freshDir("tui-tags-only")
    discard addQuestion(dir, Q1, "Only tags", extra = %*{"asker": "", "manager": "", "ah_session_id": "",
                                                         "tags": ["alpha", "beta"]})
    let core = newCoreOn(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(100, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    check t.screenText[2].startsWith(" Tags #alpha #beta")

  test "negative control: no tags, no origin: no row 2":
    let dir = freshDir("tui-tags-none")
    discard addQuestion(dir, Q1, "Bare", extra = %*{"asker": "", "manager": "", "ah_session_id": ""})
    let core = newCoreOn(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(100, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    check not t.screenText[2].startsWith(" Tags")
    check t.bodyTop == 2

  test "a click on a tag filters to it; Next / Prev stay in M; a click again clears":
    let (_, core, t) = tuiOn("tui-tags-click", Q3)
    check "Laptop" in t.screenText[1]
    discard core.select(Q1)
    t.paint()
    let s = t.screenText
    t.click(2, colOf(s[2], "#" & DeskTag) + 2)
    check core.filter.query == DeskFilter
    check core.current == Q1                             # Q1 matches: it stays
    check "1/3 matching" in t.screenText[0] or "2/3 matching" in t.screenText[0]
    check "[ ⧩ " & DeskFilter in t.screenText[0]
    var seen: seq[string] = @[]
    for _ in 0 ..< 6:
      t.handleEvent(keyEvent("n", {modCtrl}))
      t.paint()
      seen.add core.current
    check seen.toHashSet == [Q4, Q1, Q2].toHashSet
    for _ in 0 ..< 3:
      t.handleEvent(keyEvent("p", {modCtrl}))
      t.paint()
      check core.current in [Q4, Q1, Q2]
    let r2 = t.screenText[2]
    t.click(2, colOf(r2, "#") + 2)                      # the active tag: clears
    check not core.filter.active
    check "matching" notin t.screenText[0]

  test "a click on the label filters to the session; the header's × clears":
    let (_, core, t) = tuiOn("tui-session-click", Q5)
    discard core.select(Q1)
    t.paint()
    t.click(2, colOf(t.screenText[2], "host-a:w1") + 1)
    check core.filter.query == "session:host-a:w1"
    check core.filterIds(core.filter) == @[Q4, Q1]
    for _ in 0 ..< 4:
      t.handleEvent(keyEvent("n", {modCtrl}))
      t.paint()
      check core.current in [Q4, Q1]
    let h = t.screenText[0]
    t.click(0, colOf(h, "[ ⧩") + 2)
    check not core.filter.active

  test "Ctrl+T: typed, Enter activates (a question outside M gives way); Esc clears":
    let (_, core, t) = tuiOn("tui-ctrl-t", Q5, cols = 120)
    check "^K find · ^T filter" in t.screenText[^1]
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.paint()
    check "Filter tag/session:" in t.screenText[^2]
    t.typeText("desk")
    t.paint()
    check "3 matching" in t.screenText[^2]
    t.handleEvent(keyEvent("enter"))
    t.paint()
    check core.filter.query == "desk"
    check core.current == Q4                            # Q5 did not match: M's top
    check core.history.len > 0 and core.history[^1] == Q5
    check "1/3 matching" in t.screenText[0]
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.paint()
    check "Filter tag/session: desk" in t.screenText[^2]
    t.handleEvent(keyEvent("escape"))
    t.paint()
    check not core.filter.active
    check "matching" notin t.screenText[0]

  test "Enter applies the text the filter prompt holds":
    ## `filterKey` passes `t.filterPrompt.text` to `applyFilter`. The applied
    ## filter is that text, not whatever the freed buffer happens to hold.
    let (_, core, t) = tuiOn("tui-filter-enter-owns-query", Q3, cols = 120)
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.typeText("release")
    t.paint()
    check t.filterPrompt.open
    check t.filterPrompt.text == "release"
    t.handleEvent(keyEvent("enter"))
    t.paint()
    check not t.filterPrompt.open
    check core.filter.active
    check core.filter.query == "release"
    check "[ ⧩ release × ^T ]" in t.screenText[0]

  test "applyFilter keeps a query that aliases the prompt it closes":
    let (_, core, t) = tuiOn("tui-filter-apply-alias", Q3, cols = 120)
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.typeText("desk")
    check t.filterPrompt.text == "desk"
    t.applyFilter(t.filterPrompt.text)
    t.paint()
    check not t.filterPrompt.open
    check core.filter.active
    check core.filter.query == "desk"

  test "negative control: Ctrl+T with no match says so and moves nothing":
    let (_, core, t) = tuiOn("tui-ctrl-t-zero", Q3)
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.typeText("tag:none-such")
    t.paint()
    check "0 matching" in t.screenText[^2]
    t.handleEvent(keyEvent("enter"))
    t.paint()
    check core.current == Q3
    check "0 matches for" in t.screenText[^2]
    check "0/0 matching" in t.screenText[0] or "—/0 matching" in t.screenText[0]
    t.handleEvent(keyEvent("n", {modCtrl}))
    t.paint()
    check core.current == Q3

suite "terminal: no control or format character reaches the screen":
  const
    Csi = "\xc2\x9b"                        # U+009B, the C1 CSI
    Rlo = "\u202e"                           # right-to-left override (Cf)
    Lri = "\u2066"                           # left-to-right isolate (Cf)

  proc hasForbidden(s: string): bool =
    for r in s.runes:
      if int(r).isForbidden: return true
    '\e' in s

  test "vacuity guard: the characters are what the rule forbids":
    for c in [Csi, Rlo, Lri, "\xc2\x85", "\u2028"]:
      check hasForbidden(c)
    check not hasForbidden("host-a:w1 日本 🙂")

  test "typed and pasted into the filter prompt: C1 and Cf dropped, the rest kept":
    let (_, _, t) = tuiOn("tui-filter-c1", Q5, cols = 120)
    t.handleEvent(keyEvent("t", {modCtrl}))
    t.typeText("de" & Csi & "[2J" & Rlo & "sk")
    t.paint()
    check t.filterPrompt.text == "de[2Jsk"
    t.handleEvent(keyEvent("u", {modCtrl}))
    var ev = TerminalEvent(kind: ekPaste, `type`: "paste")
    ev.paste.text = "session:" & Lri & "host-a" & Csi & "31m:w1" & "\xc2\x85" & Rlo
    t.handleEvent(ev)
    t.paint()
    check t.filterPrompt.text == "session:host-a31m:w1"
    check not t.filterPrompt.text.hasForbidden
    for row in t.screenText: check not row.hasForbidden

  test "the chip and \"0 matches\" show a filter without them, whoever set it":
    let (_, core, t) = tuiOn("tui-filter-chip", Q3, cols = 140)
    t.applyFilter("tag:x" & Csi & "2J" & Rlo & "y")
    t.paint()
    check core.filter.query == "tag:x2Jy"
    check "0 matches for “tag:x2Jy”" in t.screenText[^2]
    check "[ ⧩ tag:x2Jy × ^T ]" in t.screenText[0]
    for row in t.screenText: check not row.hasForbidden

  test "a session label carrying CSI and a bidi override: shown and clicked without them":
    let dir = freshDir("tui-origin-c1")
    discard addQuestion(dir, Q1, "Controls in the asker", createdAt = "2026-12-23T10:00:00Z",
      extra = %*{"asker": "host" & Csi & "31m-" & Rlo & "z:w1" & Lri, "manager": "",
                 "ah_session_id": "s" & Csi & "-1", "tags": ["t"]})
    let core = newCoreOn(dir, newFakeClock())
    let r = core.find(Q1).request
    check r.originLabel == "host 31m-z:w1"           # C1 to a space, Cf dropped
    check not originField(r.ahSessionId).hasForbidden
    for v in r.sessionFields: check not v.hasForbidden
    let t = newAskTui(newTerminalTestHarness(140, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    for row in t.screenText: check not row.hasForbidden
    check "host 31m-z:w1" in t.screenText[2]
    t.click(2, colOf(t.screenText[2], "host 31m") + 1)
    check core.filter.active and not core.filter.query.hasForbidden
    check core.filterIds(core.filter) == @[Q1]
    t.paint()
    for row in t.screenText: check not row.hasForbidden

suite "HTML metacharacters in tags and session names (XSS / escaping)":
  const
    XssTag = """<img src=x onerror="window.__xssTag=1">"""
    AmpTag = "&<b>tag</b>"
    XssAsker = """<svg onload="window.__xssSession=1">"""

  proc xssDir(name: string): string =
    result = freshDir(name)
    discard addQuestion(result, Q1, "Metacharacters", createdAt = "2026-12-23T10:00:00Z",
      extra = %*{"asker": XssAsker, "manager": "", "ah_session_id": "", "tags": [XssTag, AmpTag]})

  test "html metacharacter tags and session names round-trip as data, never as markup":
    let dir = xssDir("tags-xss-json")
    check diskTags(dir, "queue", Q1).len == 2                 # vacuity: on disk as written
    let core = newCoreOn(dir, newFakeClock())
    let r = core.find(Q1).request
    check r.tags == @[XssTag, AmpTag]                         # kept verbatim: valid tags
    check r.originLabel == XssAsker
    let server = newAskServer(core, "127.0.0.1", 0, "tok-xss")
    asyncCheck server.serve()
    defer:
      server.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let base = "http://127.0.0.1:" & $server.port.int & "/t/tok-xss/"
    for path in ["api/questions/" & Q1, "api/question/" & Q1, "api/state",
                 "api/questions/filter?filter=" & "%3Cscript%3Ewindow.__xssFilter%3D1%3C%2Fscript%3E"]:
      checkpoint path
      let c = newAsyncHttpClient(maxRedirects = 0)
      let resp = waitFor c.request(base & path, httpMethod = HttpGet)
      let body = waitFor resp.body
      c.close()
      check resp.code.int == 200
      # JSON, never sniffed as HTML: the strings are data for the page's textContent.
      check resp.headers.getOrDefault("content-type").toString.startsWith("application/json")
      check resp.headers.getOrDefault("x-content-type-options").toString == "nosniff"
      let j = parseJson(body)
      if path.startsWith("api/questions/filter"):
        check j["filter"].getStr == "<script>window.__xssFilter=1</script>"
        check j["count"].getInt == 0
      else:
        let q = if path == "api/state": j["current"] else: j
        check q{"tags"}.strs == @[XssTag, AmpTag]
        check q["origin"]["label"].getStr == XssAsker
    # A filter naming the tag finds it, exactly as typed.
    check core.filterIds(parseFilter(tagFilter(XssTag))) == @[Q1]
    check core.filterIds(parseFilter(tagFilter(AmpTag))) == @[Q1]

  test "the terminal draws them as plain characters; a click filters to the tag intact":
    let dir = xssDir("tags-xss-tui")
    let core = newCoreOn(dir, newFakeClock())
    let t = newAskTui(newTerminalTestHarness(140, 24), core, "http://example.test/t/abc/", dir)
    t.paint()
    let row = t.screenText[2]
    checkpoint row
    check row.startsWith(" From " & XssAsker & " · #" & XssTag & " #" & AmpTag)
    check "&lt;" notin row and "&amp;" notin row               # shown, not HTML-escaped twice
    for seg in t.originLine:
      for ch in seg.text: check ch != '\e'                    # nothing reaches the terminal raw
    # A click on the tag filters to it, the value intact.
    t.click(2, colOf(row, "#" & AmpTag) + 1)
    check core.filter.query == tagFilter(AmpTag)
    check core.filterIds(core.filter) == @[Q1]

  test "negative control: an escape sequence in a tag is refused, not drawn":
    check norm(%*["\e]52;c;aGk=\a", "\e[2J", "<ok>"]) == @["<ok>"]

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

suite "fasthtml-ask client: tags shown, the filter refused":
  test "pending and answered: the tags on row 2; Ctrl+T says the filter is in the app":
    let f = start("pane-tags")
    defer: f.stop()
    for (id, title, want) in [(Q1, "Desk PC one", "#" & DeskTag & " #release"),
                              (QA, "Answered tagged", "#" & DeskTag & " #done")]:
      let c = f.pane(id)
      defer: c.close()
      check f.waitScreen(c, title)
      let s = c.screenText
      checkpoint s.join("\n")
      check s[2].startsWith(" From host-a:w1 · " & want)
      c.view.handleEvent(keyEvent("t", {modCtrl}))
      c.paint()
      check "the filter is in the questions app" in c.screenText.join("\n")
      check not f.core.filter.active
