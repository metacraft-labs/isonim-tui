## test_fasthtml_ask_empty_choice — answers keep what the operator entered,
## and an empty choice is refused (docs/fasthtml-ask.md, "Response shapes" and
## "An empty choice").
##
## The defect this guards against: an `options` question whose request.json
## lists no options, and whose page is its own form (`answer` radios, an
## `answer_other` field and a `comment` textarea), was answered
## `{"selectedOptions": []}` whatever the operator chose, because the
## response was mapped from a `selectedOptions` field the page does not have
## and only the mapped response was written. `QuickPage` and `quickRequest`
## below reproduce that page and request.json shape exactly.
##
## One process: the server and the core run on this test's asyncdispatch
## loop and the HTTP client talks to them over real loopback sockets; the
## state directory, question files and answer files are real. The clock is
## the `FakeClock` stand-in (fasthtml_ask_fixtures.nim), so the undo window is
## stepped without sleeping. The terminal cases use the headless terminal
## harness, the same one the terminal surface's own tests use.
##
## falsifying_mutation: in `question.mapResponse`, map an `options` question
##   without an options list through `selectedOptions` as before — "a choice
##   page without an options list keeps the pick" fails (the pick is lost).
## falsifying_mutation: drop the `emptyChoice` check from `AskCore.submit` —
##   the 400 and terminal refusal cases fail (the empty answer is held).
## falsifying_mutation: leave `values` out of the answer file in `commit` —
##   the `values` assertions fail (as checks: answer lookups are nil-safe).
## vacuity_guard: the quick fixture's request.json is asserted to have no
##   `options` key and its page to hold the `answer` radios before anything is
##   answered; the refusal cases assert that a non-empty answer to the same
##   question is held, so the refusal is not a question that refuses
##   everything.
## negative_control: an empty choice with a comment (in the comment strip, or
##   in the page's own `comment` field) is accepted and written with it.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, tables]
import isonim_tui
import isonim_tui/fasthtml/ask/[store, core, server, tui]
import ./fasthtml_ask_fixtures

const QuickPage = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Merge it?</title>
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><section class="ah-stack">
<h1>Merge it?</h1>
<form>
<fieldset class="ah-card"><legend>Question</legend>
<p>Merge the pull request?</p>
<div class="ah-stack">
<label><input type="radio" name="answer" value="Merge"> <strong>Merge</strong></label>
<label><input type="radio" name="answer" value="Split it"> <strong>Split it</strong></label>
<label><input type="radio" name="answer" value="Hold"> <strong>Hold</strong></label>
<label for="answer-other">Other</label>
<input type="text" name="answer_other" id="answer-other" placeholder="Another answer, in your words">
</div>
</fieldset>
<label for="comment">Comment</label>
<textarea name="comment" id="comment"></textarea>
<div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</section></body></html>
"""

proc addQuick(dir, id: string): string =
  ## The request.json a quick choice question has: type `options`, no
  ## `options` list, the page as its form.
  addQuestion(dir, id, "Merge it?", html = QuickPage, qtype = "options",
              createdAt = "2026-12-17T08:57:23Z")

proc addSynth(dir, id: string): string =
  ## A structured `options` question with its options in request.json: the
  ## app synthesizes the choice group.
  addQuestion(dir, id, "Colour", html = "", qtype = "options",
              createdAt = "2026-12-17T09:00:00Z",
              extra = %*{"options": ["Red", "Green"], "prompt": "Pick a colour"})

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  api: string             ## http://127.0.0.1:<port>/t/<token>/api

proc start(name: string): Fixture =
  result.dir = freshDir(name)
  discard addQuick(result.dir, "q-quick")
  discard addSynth(result.dir, "q-synth")
  discard addQuestion(result.dir, "q-confirm", "Deploy?", html = "", qtype = "confirmation",
                      createdAt = "2026-12-17T09:01:00Z")
  discard addQuestion(result.dir, "q-text", "Why?", html = "", qtype = "question",
                      createdAt = "2026-12-17T09:02:00Z")
  result.clock = newFakeClock()
  result.core = newAskCore(initStore(result.dir), 15, nil, result.clock.fn)
  result.core.rescan()
  result.server = newAskServer(result.core, "127.0.0.1", 0, "tok")
  asyncCheck result.server.serve()
  result.api = "http://127.0.0.1:" & $result.server.port.int & "/t/tok/api"

proc stop(f: Fixture) =
  f.server.close()
  for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

type Resp = object
  code: int
  body: JsonNode

proc answer(f: Fixture; id: string; response: JsonNode; comment = ""): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(f.api & "/questions/" & id & "/answer", httpMethod = HttpPost,
                            body = $(%*{"response": response, "comment": comment}),
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  let text = waitFor r.body
  Resp(code: r.code.int, body: (try: parseJson(text) except JsonParsingError: newJNull()))

proc expire(f: Fixture) =
  ## Step past the undo window and let the core commit.
  f.clock.advance(16)
  for _ in 0 ..< 20:
    f.core.tick()
    f.server.pump()
    poll(5)

proc answerFile(f: Fixture; id: string): JsonNode =
  let p = f.dir / "answers" / (id & ".json")
  if fileExists(p): parseJson(readFile(p)) else: nil

suite "FastHTML Ask: answers keep their values; an empty choice is refused":
  test "the quick fixture is the shape the defect needs (vacuity guard)":
    let dir = freshDir("shape")
    let qdir = addQuick(dir, "q-quick")
    let req = parseJson(readFile(qdir / "request.json"))
    check req["type"].getStr == "options"
    check not req.hasKey("options")
    check not req.hasKey("questions")
    check "name=\"answer\"" in readFile(qdir / "index.html")

  test "a choice page without an options list keeps the pick, the other answer and its comment":
    let f = start("keeps")
    defer: f.stop()
    let values = %*{"answer": "Hold", "answer_other": "after the freeze", "comment": "page note"}
    let r = f.answer("q-quick", values, comment = "strip note")
    check r.code == 202
    check f.answerFile("q-quick") == nil       # held, not yet written
    f.expire()
    let a = f.answerFile("q-quick")
    # `{}` is nil-safe, so a failed check never crashes the run and hides the rest.
    check a != nil and a.hasKey("values")
    check a{"response"} == values
    check a{"response", "answer"}.getStr == "Hold"
    check a{"response", "answer_other"}.getStr == "after the freeze"
    check a{"values"} == values
    check a{"comment"}.getStr == "strip note"
    check eventsNamed(f.dir, "question.answered").len == 1

  test "a synthesized options question still maps to selectedOptions, and keeps its values":
    let f = start("synth")
    defer: f.stop()
    let r = f.answer("q-synth", %*{"selectedOptions": "Green"})
    check r.code == 202
    f.expire()
    let a = f.answerFile("q-synth")
    check a != nil and a.hasKey("values")
    check a{"response"} == %*{"selectedOptions": ["Green"]}
    check a{"values"} == %*{"selectedOptions": "Green"}

  test "nothing chosen and no comment is refused with 400 empty_choice; nothing is held or written":
    let f = start("refused")
    defer: f.stop()
    let empties = [
      %*{"answer": nil, "answer_other": "", "comment": ""},
      %*{"answer": nil, "answer_other": "   ", "comment": " \n "},   # whitespace is empty
      %*{},
    ]
    for v in empties:
      let r = f.answer("q-quick", v, comment = "  ")
      check r.code == 400
      check r.body{"reason"}.getStr == "empty_choice"
      check "nothing chosen" in r.body{"error"}.getStr
    let rs = f.answer("q-synth", %*{"selectedOptions": nil})
    check rs.code == 400
    check rs.body{"reason"}.getStr == "empty_choice"
    check f.core.held.len == 0
    f.expire()
    check f.answerFile("q-quick") == nil
    check f.answerFile("q-synth") == nil
    check eventsNamed(f.dir, "question.answered").len == 0
    # The same question takes an answer that says something (vacuity guard).
    check f.answer("q-quick", %*{"answer": "Merge", "answer_other": "", "comment": ""}).code == 202

  test "an empty choice with a comment is accepted (negative control)":
    let f = start("comment")
    defer: f.stop()
    let strip = f.answer("q-quick", %*{"answer": nil, "answer_other": "", "comment": ""},
                         comment = "none of these: ask the owner")
    check strip.code == 202
    let page = f.answer("q-synth", %*{"selectedOptions": nil, "comment": "neither"})
    check page.code == 202
    f.expire()
    check f.answerFile("q-quick"){"comment"}.getStr == "none of these: ask the owner"
    check f.answerFile("q-synth"){"values", "comment"}.getStr == "neither"

  test "question and confirmation keep their own rules":
    let f = start("others")
    defer: f.stop()
    check f.answer("q-confirm", %*{"confirmed": "reject"}).code == 202
    let t = f.answer("q-text", %*{"text": ""})
    check t.code == 422                       # its required field, not empty_choice
    check t.body{"reason"} == nil

  test "the terminal refuses an empty choice with the reason and keeps the question":
    let dir = freshDir("tui")
    discard addQuick(dir, "q-quick")
    let clock = newFakeClock()
    let core = newAskCore(initStore(dir), 15, nil, clock.fn)
    core.rescan()
    let t = newAskTui(newTerminalTestHarness(100, 40), core, "http://example.test/t/abc/", dir)
    t.paint()
    let r = t.submitCurrent()
    # Refused, whatever the status is called (the test compiles before the fix).
    check r.status notin {ssHeld, ssCommitted}
    check "nothing chosen" in r.message
    t.paint()
    check t.screenText.anyIt("nothing chosen" in it)
    check core.held.len == 0
    check core.current == "q-quick"
