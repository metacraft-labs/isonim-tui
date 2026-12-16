## test_fasthtml_ask_comments_reload — FHA-M5: messaging the asker without
## answering (`queue/<id>/comments.jsonl`, `--on-comment-cmd`) and
## questions the asker edits in place, reloaded on both surfaces with the
## operator's draft kept (docs/fasthtml-ask.md, "Messages" and "Editing a
## question in place").
##
## Real state directories, real hooks through /bin/sh, real loopback HTTP,
## the real isonim-tui stack on the headless driver. Only the clock is the
## `FakeClock` stand-in (fasthtml_ask_fixtures.nim). Synthetic fixtures.
##
## falsifying_mutation: in `AskCore.comment`, call `submit` instead of only
##   appending — "a message keeps the question pending" fails (it is held).
## falsifying_mutation: in `AskCore.rescan`, skip the `pageStamp`
##   comparison — every "edited in place" case fails (the old page stays).
## falsifying_mutation: in `tui.currentView`, use `v.formState` for an
##   edited page instead of `carryDraft` — "the TUI keeps the typed draft
##   across an edit" fails (the typed value lands on the wrong control or
##   the new default is lost).
## falsifying_mutation: make `forms.changedValues` return every value — the
##   carryDraft unit check fails (the old default overrides the new one).
## vacuity_guard: each reload case first asserts the old content is shown,
##   then the new one; the comment cases assert no answer file and no
##   `question.answered` before and after.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, tables]
import isonim_tui
import isonim_tui/events
import isonim_tui/fasthtml/[dom, forms]
import isonim_tui/fasthtml/ask/[store, question, core, notify, server, tui]
import ./fasthtml_ask_fixtures

const PageV1 = """<!doctype html>
<html><head><meta charset="utf-8"><title>Cache size</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Cache size</h1><p>Version one of the page.</p>
<form class="ah-stack">
  <label for="size">Size (MiB)</label>
  <input id="size" type="number" name="size" value="64">
  <label for="policy">Policy</label>
  <select id="policy" name="policy"><option value="lru" selected>LRU</option><option value="lfu">LFU</option></select>
  <label for="gone">Gone later</label>
  <input id="gone" type="text" name="gone" value="g">
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form></body></html>
"""

const PageV2 = """<!doctype html>
<html><head><meta charset="utf-8"><title>Cache size</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Cache size</h1><p>Version two: the asker added a TTL.</p>
<form class="ah-stack">
  <label for="size">Size (MiB)</label>
  <input id="size" type="number" name="size" value="64">
  <label for="policy">Policy</label>
  <select id="policy" name="policy"><option value="lru">LRU</option><option value="lfu" selected>LFU</option></select>
  <label for="ttl">TTL (s)</label>
  <input id="ttl" type="number" name="ttl" value="30">
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form></body></html>
"""

proc setRevision(qdir: string; rev: int; title = "") =
  var j = parseFile(qdir / "request.json")
  j["revision"] = %rev
  j["updated_at"] = %("2026-12-16T11:0" & $rev & ":00Z")
  if title.len > 0: j["title"] = %title
  writeFile(qdir / "request.json", $j)

proc agentReply(qdir, text: string) =
  let f = open(qdir / "comments.jsonl", fmAppend)
  f.writeLine $(%*{"id": "c-agent-" & $text.len, "ts": "2026-12-16T11:30:00.000Z",
                   "author": "agent", "surface": "cli", "revision": 1, "text": text})
  f.close()

proc setup(name: string; hook = ""): (string, string, AskCore, FakeClock) =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  let qdir = addQuestion(dir, "q-002", "Cache size", html = PageV1, createdAt = "2026-12-16T10:01:00Z")
  let clock = newFakeClock()
  let runner = if hook.len > 0: newNotifyRunner(hook, timeoutSecs = 20) else: nil
  let core = newAskCore(initStore(dir), 3, nil, clock.fn, commentNotify = runner)
  core.rescan()
  (dir, qdir, core, clock)

proc waitHooks(core: AskCore) =
  for _ in 0 ..< 500:
    core.pollNotify()
    if core.commentNotify == nil or not core.commentNotify.busy: break
    sleep(10)
  core.pollNotify()

# ----------------------------------------------------------------------------
# Messages
# ----------------------------------------------------------------------------

suite "FastHTML Ask: messaging the asker without answering":
  test "a message keeps the question pending and is appended to comments.jsonl":
    let (dir, qdir, core, clock) = setup("msg-core")
    let v0 = core.version
    let r = core.comment("q-002", "  Which cache — the L1 or the shared one?  ", sfWeb)
    check r.ok
    check r.commentId.startsWith("c-2")
    check core.version > v0
    check not core.isHeld("q-002")
    check core.find("q-002") != nil
    let lines = readFile(qdir / "comments.jsonl").strip.splitLines
    require lines.len == 1
    let c = parseJson(lines[0])
    check c["id"].getStr == r.commentId
    check c["surface"].getStr == "web"
    check c["author"].getStr == "operator"
    check c["text"].getStr == "Which cache — the L1 or the shared one?"
    check c["ts"].getStr.endsWith("Z")
    check c["revision"].getInt == 1
    var keys: seq[string] = @[]
    for k, _ in c: keys.add k
    check keys == @["id", "ts", "author", "surface", "revision", "text"]   # the asking side's schema
    let ev = eventsNamed(dir, "question.commented")
    require ev.len == 1
    check ev[0]["id"].getStr == "q-002"
    check ev[0]["detail"].getStr == r.commentId
    check ev[0]["answer_path"].getStr == qdir / "comments.jsonl"
    # Still pending, and nothing was answered even after the window.
    clock.advance(60)
    core.tick()
    core.rescan()
    check core.find("q-002") != nil
    check not fileExists(dir / "answers" / "q-002.json")
    check eventsNamed(dir, "question.answered").len == 0
    # The thread is part of the state.
    discard core.select("q-002")
    let th = core.stateJson["current"]["comments"]
    check th.len == 1
    check th[0]["author"].getStr == "operator"

  test "empty, unknown and oversized messages are refused and write nothing":
    let (dir, qdir, core, _) = setup("msg-refused")
    check not core.comment("q-002", "   ").ok
    check not core.comment("nope", "hi").ok
    check not core.comment("q-002", repeat("x", MaxCommentBytes + 1)).ok
    check not fileExists(qdir / "comments.jsonl")
    check readEvents(dir).len == 0

  test "--on-comment-cmd runs with the ids and the environment":
    let hookDir = freshDir("msg-hook")
    let marker = hookDir / "ran"
    # A hook program, as the asking side installs one: it gets the ids as
    # its arguments.
    writeFile(hookDir / "hook.sh", "#!/bin/sh\nprintf '%s|%s|%s|%s' \"$1\" \"$2\" " &
              "\"$FASTHTML_ASK_COMMENT_ID\" \"$FASTHTML_ASK_SURFACE\" > " & quoteShell(marker) &
              "\necho delivered-ok\n")
    setFilePermissions(hookDir / "hook.sh", {fpUserRead, fpUserWrite, fpUserExec})
    let (dir, _, core, _) = setup("msg-hook-state", hook = quoteShell(hookDir / "hook.sh"))
    let r = core.comment("q-002", "ping", sfTui)
    core.waitHooks()
    check readFile(marker) == "q-002|" & r.commentId & "|" & r.commentId & "|tui"
    let ok = eventsNamed(dir, "comment.notify.delivered")
    require ok.len == 1
    check ok[0]["detail"].getStr == r.commentId & ": delivered-ok"
    check eventsNamed(dir, "notify.delivered").len == 0       # not the answer hook's event

  test "a failing comment hook is logged as comment.notify.failed":
    let (dir, _, core, _) = setup("msg-hook-fail", hook = "sh -c 'echo nope >&2; exit 3'")
    let r = core.comment("q-002", "ping")
    core.waitHooks()
    let bad = eventsNamed(dir, "comment.notify.failed")
    require bad.len == 1
    check bad[0]["detail"].getStr.startsWith(r.commentId & ": exit 3")
    check "nope" in bad[0]["detail"].getStr

# ----------------------------------------------------------------------------
# Editing in place
# ----------------------------------------------------------------------------

suite "FastHTML Ask: questions edited in place":
  test "a new index.html and a revision bump reload the page in place":
    let (_, qdir, core, _) = setup("edit-page")
    let q1 = core.find("q-002")
    check "Version one" in q1.html
    check q1.request.revision == 1
    let key1 = (discard core.select("q-002"); core.stateJson["current"]["page_key"].getStr)
    core.rescan()
    check core.find("q-002") == q1                  # nothing changed: not reloaded
    let v0 = core.version
    writeFile(qdir / "index.html", PageV2)
    setRevision(qdir, 2)
    core.rescan()
    let q2 = core.find("q-002")
    check q2 != q1
    check "Version two" in q2.html
    check q2.request.revision == 2
    check q2.reloads == 1
    check core.version > v0
    check core.current == "q-002"                    # still on screen
    let st = core.stateJson["current"]
    check st["revision"].getInt == 2
    check st["page_key"].getStr != key1
    check "Updated \"Cache size\" (rev 2)" in core.notice

  test "a request.json-only edit (revision and title) reloads it":
    let (_, qdir, core, _) = setup("edit-request")
    setRevision(qdir, 3, title = "Cache size (L2)")
    core.rescan()
    let q = core.find("q-002")
    check q.title == "Cache size (L2)"
    check q.request.revision == 3
    check q.request.updatedAt == "2026-12-16T11:03:00Z"

  test "an agent's reply in comments.jsonl updates the thread, not the page":
    let (_, qdir, core, _) = setup("edit-comments")
    let q = core.find("q-002")
    let v0 = core.version
    agentReply(qdir, "The shared one.")
    core.rescan()
    check core.find("q-002") == q                    # the same page object
    check q.reloads == 0
    check q.comments.len == 1
    check core.version > v0
    discard core.select("q-002")
    check core.stateJson["current"]["comments"][0]["author"].getStr == "agent"
    check core.stateJson["current"]["comments"][0]["revision"].getInt == 1

  test "a broken edit keeps the last good version and is not retried until changed":
    let (_, qdir, core, _) = setup("edit-broken")
    let q = core.find("q-002")
    writeFile(qdir / "request.json", "{ not json")
    core.rescan()
    check core.find("q-002") == q
    check "cannot be loaded" in core.notice
    let v = core.version
    core.rescan()
    check core.version == v                           # quiet until the file changes
    # A good rewrite is picked up.
    writeFile(qdir / "request.json", $(%*{"id": "q-002", "title": "Cache size", "type": "custom_form",
                                          "created_at": "2026-12-16T10:01:00Z", "revision": 5}))
    core.rescan()
    check core.find("q-002") != q
    check core.find("q-002").request.revision == 5

  test "carryDraft keeps what was changed, by name, and the new defaults":
    let old = extractForm(parseHtml(PageV1))
    let neu = extractForm(parseHtml(PageV2))
    var st = old.initialState
    st[0].text = "128"                                # changed: size
    # `policy` untouched (LRU), `gone` changed, then removed in v2.
    st[2].text = "changed"
    let carried = carryDraft(old, st, neu)
    let values = neu.collectValues(carried)
    check values["size"].getInt == 128                # kept
    check values["policy"].getStr == "lfu"            # untouched: the new default
    check values["ttl"].getInt == 30                  # new field: its default
    check not values.hasKey("gone")
    check old.changedValues(old.collectValues(old.initialState)).len == 0

  test "the answer records the revision it answered":
    let (dir, qdir, core, clock) = setup("edit-answer-rev")
    setRevision(qdir, 4)
    core.rescan()
    discard core.submit("q-002", %*{"size": 1, "policy": "lru", "gone": ""})
    clock.advance(5)
    core.tick()
    check parseFile(dir / "answers" / "q-002.json")["revision"].getInt == 4

# ----------------------------------------------------------------------------
# HTTP
# ----------------------------------------------------------------------------

proc post(url, body: string): (int, JsonNode) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpPost, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  let text = waitFor r.body
  (r.code.int, (try: parseJson(text) except CatchableError: newJNull()))

suite "FastHTML Ask: POST /api/comment":
  test "a web message is appended, the question stays pending; errors are refused":
    let (dir, qdir, core, _) = setup("msg-http")
    let srv = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let base = "http://127.0.0.1:" & $srv.port.int
    let (code, j) = post(base & "/t/tok/api/comment", $(%*{"id": "q-002", "text": "from the browser"}))
    check code == 200
    check j["comment_id"].getStr.startsWith("c-")
    let lines = readFile(qdir / "comments.jsonl").strip.splitLines
    check lines.len == 1
    check parseJson(lines[0])["surface"].getStr == "web"
    check j["state"]["held"].len == 0
    check j["state"]["questions"].len == 2
    check not fileExists(dir / "answers" / "q-002.json")
    check post(base & "/t/tok/api/comment", $(%*{"id": "q-002", "text": " "}))[0] == 400
    check post(base & "/t/tok/api/comment", $(%*{"id": "nope", "text": "x"}))[0] == 404
    check post(base & "/t/tok/api/comment", "{\"id\": 3}")[0] == 400
    check post(base & "/t/tok/api/comment",
               $(%*{"id": "q-002", "text": repeat("x", MaxCommentBytes + 1)}))[0] == 413
    check post(base & "/api/comment", $(%*{"id": "q-002", "text": "x"}))[0] == 401
    check readFile(qdir / "comments.jsonl").strip.splitLines.len == 1

# ----------------------------------------------------------------------------
# The terminal
# ----------------------------------------------------------------------------

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)
proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()

proc tuiOn(core: AskCore; dir: string): AskTui =
  discard core.select("q-002")
  result = newAskTui(newTerminalTestHarness(100, 50), core, "http://example.test/t/abc/", dir)
  result.paint()

suite "FastHTML Ask: messages and in-place edits in the terminal":
  test "Ctrl+O sends the comment as a message; the form is untouched":
    let (dir, qdir, core, _) = setup("msg-tui")
    let t = tuiOn(core, dir)
    t.press("backspace"); t.press("backspace")
    t.typeText("99")                                  # Size 64 -> 99
    t.paint()
    check t.anyRow("99")
    # To the comment field: Tab past size, policy, gone, Send.
    for _ in 0 ..< 4: t.press("tab")
    t.typeText("is 99 too big?")
    t.paint()
    check t.anyRow("is 99 too big?")
    t.press("o", {modCtrl})
    check parseJson(readFile(qdir / "comments.jsonl").strip)["text"].getStr == "is 99 too big?"
    check parseJson(readFile(qdir / "comments.jsonl").strip)["surface"].getStr == "tui"
    check not core.isHeld("q-002")
    check t.anyRow("Messages (1)")
    check t.anyRow("operator")
    check not t.anyRow("is 99 too big?    ")        # the field was cleared...
    check t.anyRow("99")                              # ...and the draft kept
    # An agent's reply appears on the next scan.
    agentReply(qdir, "Not at all.")
    core.rescan()
    t.paint()
    check t.anyRow("Messages (2)")
    check t.anyRow("Not at all.")
    check t.anyRow("99")
    check not fileExists(dir / "answers" / "q-002.json")

  test "the Send message button sends it too":
    let (dir, qdir, core, _) = setup("msg-tui-button")
    let t = tuiOn(core, dir)
    for _ in 0 ..< 4: t.press("tab")
    t.typeText("hello")
    t.press("tab")                                    # to Send message
    t.press("enter")
    check fileExists(qdir / "comments.jsonl")
    check not core.isHeld("q-002")

  test "the TUI keeps the typed draft across an edit and shows the new page":
    let (dir, qdir, core, _) = setup("edit-tui")
    let t = tuiOn(core, dir)
    t.press("backspace"); t.press("backspace")
    t.typeText("77")
    t.paint()
    check t.anyRow("Version one")                     # vacuity: the old page first
    check t.anyRow("77")
    writeFile(qdir / "index.html", PageV2)
    setRevision(qdir, 2)
    core.rescan()
    t.paint()
    check t.anyRow("Version two")
    check t.anyRow("TTL (s)")
    check t.anyRow("77")                              # what was typed
    check t.anyRow("LFU")                             # the untouched select: the new default
    check not t.anyRow("Gone later")
    check t.anyRow("Updated \"Cache size\" (rev 2)")
    # And it is what gets sent.
    t.press("s", {modCtrl})
    check core.isHeld("q-002")
    check core.held["q-002"].values["size"].getInt == 77
    check core.held["q-002"].values["ttl"].getInt == 30
