## test_fasthtml_ask_blocking_ui — FHA-M19 (docs/fasthtml-ask.md "Priority",
## "Messages", "Other"):
##
## - a blocking native question (FHA-AREQ20) shows no repeated banner and no
##   way to send a message: no comment field of the shell's, no Send
##   Message, no thread, `^O` doing nothing, `POST /api/comment` 409 — on the
##   app's terminal, in a `fasthtml-ask client` pane and over HTTP; a
##   non-blocking question keeps all of it (negative control); blocking still
##   ranks above urgent; blocking questions waiting while another is shown
##   are counted on the status row and reached by `^G` or a click, never by
##   a jump;
## - a Send's 202 carries the next question (`next_detail`) and shares one
##   state serialization with the event stream's push;
## - a timed-out hook is killed without waiting for it: reaped by a later
##   `poll`;
## - "Other" is one of a choice's radios (`__other__` + a text field marked
##   `data-ah-other-for`): typing into the text picks Other and unselects
##   the option picked before; picking an option leaves the text unsent; a
##   blank Other is an empty choice.
##
## Real state directories, the real HTTP server on loopback sockets, a real
## client pane over the app's API, real hook processes through /bin/sh, the
## real terminal surface on the headless harness. Only the clock is the
## `FakeClock` stand-in (fasthtml_ask_fixtures.nim).
##
## falsifying_mutation: in `tui.build` keep the shell's comment field on a
##   blocking question (`if commentCtl < 0:` without `and not blocking`) —
##   the three blocking cases fail (Send Message and the thread drawn).
## falsifying_mutation: in `tui.build` add Send Message on a blocking page
##   (`(commentCtl >= 0 or blocking)`) — the same three fail.
## falsifying_mutation: in `core.comment` drop the blocking check — "the
##   app's terminal" (`core.comment` returns ok) and "HTTP: … 409" fail.
## falsifying_mutation: in `server.answer` drop `next_detail` — "the 202
##   carries the next question" fails.
## falsifying_mutation: in `server.stateTextNow` serialize every time —
##   "one serialization for the 202 and the push" fails (2).
## falsifying_mutation: in `notify.kill` wait for the process
##   (`waitForExit(1000)` + `close`) — "a timed-out hook is reaped later"
##   fails (nothing left to reap after the killing poll).
## falsifying_mutation: in `tui.typedOther` return at once — both "typing
##   into Other" cases fail.
## falsifying_mutation: in `question.choiceValueEmpty` treat `__other__` as
##   a value — the three empty-Other cases fail.
## falsifying_mutation: in `priority.rankCmp` drop the blocking comparison —
##   "blocking still ranks above urgent" fails.
## falsifying_mutation: in `tui.blockingChip` always return "" — "the status
##   row counts them" fails.
## vacuity_guard: the blocking question is asserted blocking (and the
##   non-blocking one not) before any absence is checked; its thread has an
##   agent message on disk, so the thread's absence is not an empty thread;
##   the next question differs from the one sent; the hook is asserted
##   running before the timeout.
## negative_control: the same page as a non-blocking question shows the
##   comment field, Send Message and the thread, and `^O` writes the message.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, times, options, tables]
import isonim_tui
import isonim_tui/events
import isonim_tui/testing/harness
import isonim_tui/fasthtml/[dom, forms]
import isonim_tui/fasthtml/ask/[store, question, core, notify, server, tui, client, priority]
import ./fasthtml_ask_fixtures

const
  ## A page an asking side writes for a native question: the choice, Other
  ## as one of its radios, no comment field.
  NativePage = """<!doctype html><html><head><meta charset="utf-8"><title>Native</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Which layout?</h1>
<form class="ah-stack">
<fieldset data-ah-choice>
<label><input type="radio" name="answer" value="Flat"> Flat</label>
<label><input type="radio" name="answer" value="Nested"> Nested</label>
<label><input type="radio" name="answer" value="__other__"> Other</label>
<input type="text" name="answer_other" data-ah-other-for="answer" placeholder="Another answer">
</fieldset>
<div class="ah-actions"><button data-ah-submit>Send</button></div>
</form></body></html>
"""
  ## The same with the page's own comment field.
  NativePageWithComment = NativePage.replace("<div class=\"ah-actions\">",
    "<label for=\"comment\">Note</label><textarea id=\"comment\" name=\"comment\"></textarea>\n<div class=\"ah-actions\">")
  Banner = "answering unblocks notifications"

proc native(session: string): JsonNode =
  %*{"session_priority": "blocking", "ah_session_id": session, "asker": "h:" & session,
     "native_question": {"source": "ah+tmux", "tool_name": "AskUserQuestion",
                         "ah_inbox_item_id": session & "@1", "host": "h", "window": "w",
                         "pane_id": "%3", "tool_use_id": "toolu_1"}}

proc agentReply(qdir, text: string) =
  let f = open(qdir / "comments.jsonl", fmAppend)
  f.writeLine($(%*{"id": "c-agent-1", "ts": "2026-12-18T08:00:00Z", "author": "agent", "text": text}))
  f.close()

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)
proc dump(t: AskTui): string = t.screenText.join("\n")
proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()
proc typ(t: AskTui; text: string) =
  t.typeText(text)
  t.paint()
proc commentsLines(qdir: string): int =
  let p = qdir / "comments.jsonl"
  if not fileExists(p): 0 else: readFile(p).strip.splitLines.countIt(it.len > 0)

proc tuiOn(dir: string): (AskCore, AskTui) =
  let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(100, 40), core, "http://example.test/t/x/", dir)
  t.paint()
  (core, t)

proc tabTo(t: AskTui; label: string): bool =
  ## Tab until the focused field is `label` (at most a full cycle).
  for _ in 0 ..< 20:
    if t.focusedLabel == label: return true
    t.press("tab")
  false

proc post(url, body: string): (int, JsonNode) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpPost, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  let text = waitFor r.body
  (r.code.int, (try: parseJson(text) except CatchableError: newJNull()))

proc get(url: string): (int, JsonNode) =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url)
  let text = waitFor r.body
  (r.code.int, (try: parseJson(text) except CatchableError: newJNull()))

suite "FHA-M19: a blocking native question has no banner and takes no messages":
  test "the app's terminal: no banner, no comment field, no Send Message, no thread":
    let dir = freshDir("m19-tui-blocking")
    let qdir = addQuestion(dir, "q-b", "Native layout", html = NativePage,
                           createdAt = "2026-12-18T08:01:00Z", extra = native("s-b"))
    agentReply(qdir, "an earlier agent message")
    let (core, t) = tuiOn(dir)
    # vacuity guard: it is the blocking question, with a thread on disk.
    check core.current == "q-b"
    check core.priorityOf(core.find("q-b")).blocking
    check core.find("q-b").comments.len == 1
    # The compact tag where priority is shown, never the banner.
    check "[BLOCKING · native] Native layout" in t.screenText[1]
    check not t.anyRow(Banner)
    check not t.anyRow("Send Message")
    check not t.anyRow("Comment")
    check not t.anyRow("Messages (")
    check not t.anyRow("an earlier agent message")
    check not t.anyRow("^O")
    check t.anyRow("[ Send Answer (^S) ]")
    # ^O does nothing: nothing written, the reason on the status row.
    t.press("o", {modCtrl})
    check commentsLines(qdir) == 1
    check t.anyRow("takes no messages")
    check core.comment("q-b", "x", sfTui).message == BlockingNoMessages
    check commentsLines(qdir) == 1
    # Tab never reaches a Send Message.
    var kinds: seq[FieldKind] = @[]
    for _ in 0 ..< 12:
      t.press("tab")
      kinds.add t.focusedKind.get(fkLink)
    check fkSendMessage notin kinds and fkComment notin kinds

  test "a blocking page's own comment field stays a page field: no ^O label, no Send Message":
    let dir = freshDir("m19-tui-blocking-own-comment")
    discard addQuestion(dir, "q-b", "Native layout", html = NativePageWithComment,
                        createdAt = "2026-12-18T08:01:00Z", extra = native("s-b"))
    let (core, t) = tuiOn(dir)
    check core.priorityOf(core.find("q-b")).blocking
    check t.anyRow("Note")
    check not t.anyRow("alone as a message (^O)")
    check not t.anyRow("Send Message")

  test "negative control: the same page, not blocking, keeps the comment field, Send Message, thread":
    let dir = freshDir("m19-tui-normal")
    let qdir = addQuestion(dir, "q-n", "Normal layout", html = NativePage,
                           createdAt = "2026-12-18T08:01:00Z")
    agentReply(qdir, "an earlier agent message")
    let (core, t) = tuiOn(dir)
    check not core.priorityOf(core.find("q-n")).blocking
    check t.anyRow("[ Send Message (^O) ]")
    check t.anyRow("Messages (1)")
    check t.anyRow("an earlier agent message")
    check t.anyRow("^O")
    check t.tabTo("Comment — sent with the answer, or alone with Send Message (^O)")
    t.typ("a note for the asker")
    t.press("o", {modCtrl})
    check commentsLines(qdir) == 2
    check "a note for the asker" in readFile(qdir / "comments.jsonl")

  test "blocking still ranks above urgent":
    let dir = freshDir("m19-rank")
    discard addQuestion(dir, "q-u", "Urgent", createdAt = "2026-12-18T08:00:00Z",
                        extra = %*{"session_priority": "urgent", "ah_session_id": "s-u"})
    discard addQuestion(dir, "q-b", "Native", html = NativePage,
                        createdAt = "2026-12-18T08:05:00Z", extra = native("s-b"))
    let (core, _) = tuiOn(dir)
    check core.questions.mapIt(it.id) == @["q-b", "q-u"]

  test "HTTP: POST /api/comment on a blocking question is 409, nothing written":
    let dir = freshDir("m19-http-comment")
    let qb = addQuestion(dir, "q-b", "Native", html = NativePage,
                         createdAt = "2026-12-18T08:05:00Z", extra = native("s-b"))
    let qn = addQuestion(dir, "q-n", "Normal", createdAt = "2026-12-18T08:00:00Z")
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let base = "http://127.0.0.1:" & $srv.port.int & "/t/tok/"
    let (code, j) = post(base & "api/comment", $(%*{"id": "q-b", "text": "hello"}))
    check code == 409
    check "takes no messages" in j{"error"}.getStr
    check commentsLines(qb) == 0
    # The state says so: the shell hides the strip and the thread from it.
    let (c2, d) = get(base & "api/questions/q-b")
    check c2 == 200 and d["blocking"].getBool
    # Negative control: the non-blocking one takes a message.
    check post(base & "api/comment", $(%*{"id": "q-n", "text": "hello"}))[0] == 200
    check commentsLines(qn) == 1

suite "FHA-M19: the client pane on a blocking question":
  test "no comment field, Send Message or thread; ^O sends nothing; a normal one keeps them":
    let dir = freshDir("m19-client")
    let qb = addQuestion(dir, "q-20261218T080500-bbbbbb", "Native", html = NativePage,
                         createdAt = "2026-12-18T08:05:00Z", extra = native("s-b"))
    agentReply(qb, "an earlier agent message")
    let qn = addQuestion(dir, "q-20261218T080000-nnnnnn", "Normal", html = NativePage,
                         createdAt = "2026-12-18T08:00:00Z")
    agentReply(qn, "an earlier agent message")
    let clock = newFakeClock()
    let core = newAskCore(initStore(dir), 15, nil, clock.fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "tok-9")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    writeFile(dir / "url", "http://127.0.0.1:" & $srv.port.int & "/t/tok-9/\n")
    proc paneOn(id: string): AskClient =
      result = newAskClient(newTerminalTestHarness(100, 40), ClientOptions(id: id, dir: dir),
                            clock = clock.fn)
      result.connect()
      for _ in 0 ..< 60:
        try: poll(5) except ValueError: discard
        core.tick()
        srv.pump()
        result.pump()
      result.paint()
    let cb = paneOn("q-20261218T080500-bbbbbb")
    defer: cb.close()
    let sb = cb.screenText.join("\n")
    check "Native" in sb and "● live" in sb                     # vacuity guard
    check Banner notin sb
    check "Send Message" notin sb
    check "Messages (" notin sb and "an earlier agent message" notin sb
    cb.handleEvent(keyEvent("o", {modCtrl}))
    for _ in 0 ..< 20:
      try: poll(5) except ValueError: discard
      srv.pump()
      cb.pump()
    check commentsLines(qb) == 1
    # Negative control: the normal question in a pane keeps them.
    let cn = paneOn("q-20261218T080000-nnnnnn")
    defer: cn.close()
    let sn = cn.screenText.join("\n")
    check "[ Send Message (^O) ]" in sn
    check "Messages (1)" in sn

suite "FHA-M19: a Send moves on at once":
  test "the 202 carries the next question; one serialization for the 202 and the push":
    let dir = freshDir("m19-next-detail")
    for i in 0 ..< 200:
      discard addQuestion(dir, "q-" & align($i, 4, '0'),
                          "A question with a long enough title to make the state big " & $i,
                          createdAt = "2026-12-18T05:00:00Z")
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let base = "http://127.0.0.1:" & $srv.port.int & "/"
    # A browser holding the event stream.
    var sse = newAsyncHttpClient()
    let sseResp = sse.request(base & "api/events")
    for _ in 0 ..< 20: (try: poll(5) except ValueError: discard)
    srv.pump()
    let first = core.questions[0].id
    let before = srv.stateSerializations
    let (code, j) = post(base & "api/questions/" & first & "/answer",
                         $(%*{"response": {"budget": 4}, "tab": true, "seen": [first], "history": []}))
    check code == 202
    let nextId = j{"next_id"}.getStr
    check nextId.len > 0 and nextId != first                  # vacuity guard
    check j.hasKey("next_detail")
    check j{"next_detail", "id"}.getStr == nextId
    let (c2, d) = get(base & "api/questions/" & nextId)
    check c2 == 200
    check j{"next_detail"} == d
    check j["state"]["version"].getInt == core.version
    # The push after the Send reuses the 202's serialization.
    srv.pump()
    check srv.stateSerializations - before == 1
    sse.close()
    discard sseResp

suite "FHA-M19: a timed-out hook never stalls the loop":
  test "killed without waiting; reaped by a later poll":
    let r = newNotifyRunner("sleep 30", timeoutSecs = 0.2)
    r.enqueue NotifyJob(id: "q-1")
    let t0 = epochTime()
    check r.poll(t0).len == 0
    check r.busy                                              # vacuity guard: running
    let start = epochTime()
    let outs = r.poll(t0 + 1.0)
    let took = epochTime() - start
    check outs.len == 1 and not outs[0].delivered and "timed out" in outs[0].detail
    check took < 0.05
    let pids = r.reapingPids
    check pids.len == 1                                       # left for a later poll
    for _ in 0 ..< 200:
      discard r.poll()
      if r.reapingPids.len == 0: break
      sleep(5)
    check r.reapingPids.len == 0
    check not dirExists("/proc/" & $pids[0])                  # reaped, no zombie
    check not r.busy

suite "FHA-M19: Other is one of the choice's radios":
  proc otherQ(name: string; blocking = false): (string, AskCore, AskTui) =
    let dir = freshDir(name)
    discard addQuestion(dir, "q-o", "Layout", html = NativePage, qtype = "options",
                        createdAt = "2026-12-18T08:00:00Z",
                        extra = (if blocking: native("s-o") else: newJObject()))
    let (core, t) = tuiOn(dir)
    (dir, core, t)

  test "forms: the pair; the text counts only while Other is picked; a blank Other is empty":
    let doc = parseHtml(NativePage)
    let f = extractForm(doc)
    check f.otherFields == @[("answer", "answer_other")]
    var st = f.initialState
    let flat = f.controls.filterIt(it.value == "Flat")[0].index
    let other = f.otherRadio("answer")
    let text = f.otherField("answer")
    check other >= 0 and text >= 0
    st[text].text = "mine"
    st[flat].checked = true
    check f.collectValues(st) == %*{"answer": "Flat", "answer_other": ""}
    st[flat].checked = false
    st[other].checked = true
    check f.collectValues(st) == %*{"answer": "__other__", "answer_other": "mine"}
    let dir = freshDir("m19-empty-other")
    discard addQuestion(dir, "q-o", "Layout", html = NativePage, qtype = "options")
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let q = core.find("q-o")
    check q.emptyChoice(%*{"answer": "__other__", "answer_other": "  "}, "")
    check not q.emptyChoice(%*{"answer": "__other__", "answer_other": "mine"}, "")
    check not q.emptyChoice(%*{"answer": "Flat", "answer_other": ""}, "")
    check q.emptyChoice(%*{"answer": newJNull(), "answer_other": ""}, "")
    # The shell reads the pair from the question's JSON.
    check core.questionDetailJson(q)["other_fields"] == %*{"answer": "answer_other"}

  test "typing into Other picks it and unselects option 1; option 1 again leaves the text unsent":
    let (dir, core, t) = otherQ("m19-tui-other")
    check t.focusedKind.get(fkLink) == fkRadios
    t.press("1")
    check t.fieldValue("answer") == "Flat"                   # vacuity guard
    check t.tabTo("Another answer")
    t.typ("my own")
    check t.fieldValue("answer") == "Other"
    check t.fieldValue("Another answer") == "my own"
    # Back to the group, option 1: Other unselected, its text kept, unsent.
    t.press("escape")
    check t.focusedKind.get(fkLink) == fkRadios
    t.press("1")
    check t.fieldValue("answer") == "Flat"
    check t.fieldValue("Another answer") == "my own"
    check t.submitCurrent().status == ssHeld
    check core.held["q-o"].values == %*{"answer": "Flat", "answer_other": ""}
    discard dir

  test "picking Other takes the focus to its text; a click on an option picks it":
    let (_, core, t) = otherQ("m19-tui-other-pick")
    t.press("3")
    check t.fieldValue("answer") == "Other"
    check t.focusedLabel == "Another answer"
    t.typ("x")
    check t.fieldValue("Another answer") == "x"
    # A click on Nested: Other unselected.
    var row = -1
    for i, r in t.screenText:
      if "Nested" in r: row = i
    check row >= 0
    let col = t.screenText[row].find("Nested")
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
    t.paint()
    check t.fieldValue("answer") == "Nested"
    discard core

  test "a blank Other is refused as an empty choice; with text it is held":
    let (dir, core, t) = otherQ("m19-tui-other-blank")
    t.press("3")
    check t.fieldValue("answer") == "Other"
    check t.submitCurrent().status == ssEmptyChoice
    check not core.isHeld("q-o")
    t.typ("in my words")
    check t.submitCurrent().status == ssHeld
    check core.held["q-o"].values == %*{"answer": "__other__", "answer_other": "in my words"}
    check not fileExists(dir / "answers" / "q-o.json")

const MultiPage = """<!doctype html><html><head><meta charset="utf-8"><title>Multi</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Which targets?</h1>
<form class="ah-stack">
<fieldset data-ah-choice>
<label><input type="checkbox" name="pick" value="Linux"> Linux</label>
<label><input type="checkbox" name="pick" value="macOS"> macOS</label>
<label><input type="checkbox" name="pick" value="__other__"> Other</label>
<input type="text" name="pick_other" data-ah-other-for="pick" placeholder="Another answer">
</fieldset>
<div class="ah-actions"><button data-ah-submit>Send</button></div>
</form></body></html>
"""

suite "FHA-M19: Other in a multi-choice group (checkboxes)":
  test "typing into Other checks it beside the others; a blank Other alone is empty":
    let dir = freshDir("m19-tui-other-multi")
    discard addQuestion(dir, "q-m", "Targets", html = MultiPage, qtype = "options",
                        createdAt = "2026-12-18T08:00:00Z")
    let (core, t) = tuiOn(dir)
    let q = core.find("q-m")
    check q.emptyChoice(%*{"pick": ["__other__"], "pick_other": " "}, "")
    check not q.emptyChoice(%*{"pick": ["Linux", "__other__"], "pick_other": ""}, "")
    check not q.emptyChoice(%*{"pick": ["__other__"], "pick_other": "BSD"}, "")
    check t.focusedKind.get(fkLink) == fkCheckbox
    t.press("space")                                          # Linux
    check t.fieldValue("Linux") == "true"
    check t.tabTo("Another answer")
    t.typ("BSD")
    check t.fieldValue("Other") == "true"
    check t.fieldValue("Linux") == "true"                    # kept beside Other
    check t.submitCurrent().status == ssHeld
    check core.held["q-m"].values == %*{"pick": ["Linux", "__other__"], "pick_other": "BSD"}

suite "FHA-M19: blocking questions waiting while another is shown":
  test "the status row counts them; ^G and a click go to the first; never a jump by itself":
    let dir = freshDir("m19-chip")
    discard addQuestion(dir, "q-n", "Normal one", html = NativePage,
                        createdAt = "2026-12-18T08:00:00Z")
    let (core, t) = tuiOn(dir)
    check core.current == "q-n"
    check not t.screenText[^2].contains("blocking ▶")          # none waiting: no chip
    discard addQuestion(dir, "q-b1", "Native one", html = NativePage,
                        createdAt = "2026-12-18T08:05:00Z", extra = native("s-b1"))
    discard addQuestion(dir, "q-b2", "Native two", html = NativePage,
                        createdAt = "2026-12-18T08:06:00Z", extra = native("s-b2"))
    core.rescan()
    t.paint()
    check core.current == "q-n"                                  # never moved by itself
    check "[ 2 blocking ▶ ^G ]" in t.screenText[^2]
    let st = core.stateJson
    check st["blocking_waiting"] == %*{"count": 2, "next": "q-b1"}
    # A held blocking question is not waiting.
    t.press("g", {modCtrl})
    check core.current == "q-b1"
    check not t.screenText[^2].contains("blocking ▶")          # on a blocking question: hidden
    t.press("1")
    check t.submitCurrent().status == ssHeld
    t.paint()
    check core.isHeld("q-b1")
    discard core.select("q-n")
    t.paint()
    check "[ 1 blocking ▶ ^G ]" in t.screenText[^2]
    check core.stateJson["blocking_waiting"] == %*{"count": 1, "next": "q-b2"}
    # A click on the chip goes there.
    let row = t.h.rows - 2
    let col = t.screenText[row].find("[ 1 blocking")
    check col > 0
    t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col + 2)))
    t.paint()
    check core.current == "q-b2"
