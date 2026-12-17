## test_fasthtml_ask_choice_marker — `data-ah-choice` marks a page's choice, and
## an answer whose marked controls and comment are all empty is refused, for any
## question type (docs/fasthtml-ask.md, "An empty choice").
##
## A `custom_form` page, as `fleet-ask quick` writes it since it stopped sending
## `options`, carries no options list, so the `options` rule cannot see that its
## answer says nothing. The marker lets the page say which controls are its
## choice.
##
## One process: the server and the core run on this test's asyncdispatch loop
## and the HTTP client talks to them over real loopback sockets; the state
## directory, the question pages and the answer files are real. The clock is the
## `FakeClock` stand-in (fasthtml_ask_fixtures.nim), so the undo window is
## stepped without sleeping.
##
## falsifying_mutation: make `emptyChoice` ignore the marker (check `options`
##   questions only) — the marked `custom_form` refusals fail (202 instead of
##   400).
## falsifying_mutation: drop the ancestor inheritance in `extractForm` (only a
##   control carrying `data-ah-choice` itself is marked) — the fieldset-marked
##   page then counts as unmarked, its empty answer is accepted, and the
##   refusal and choice_fields cases fail.
## vacuity_guard: the fixtures' request.json is asserted `custom_form` with no
##   options list, and each marked page to carry `data-ah-choice`; every refused
##   question is also asserted to take a filled answer.
## negative_control: an unmarked `custom_form` page with every field empty is
##   accepted, as before.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, tables]
import isonim_tui/fasthtml/ask/[store, core, server, question]
import ./fasthtml_ask_fixtures

const Head = """<!doctype html><html><head><meta charset="utf-8">
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head><body>"""

const MarkedPage = Head & """<h1>Merge it?</h1><form>
<fieldset data-ah-choice>
<label><input type="radio" name="answer" value="Merge"> Merge</label>
<label><input type="radio" name="answer" value="Hold"> Hold</label>
<label for="other">Other</label><input id="other" type="text" name="answer_other">
</fieldset>
<label for="note">Note to self (not part of the choice)</label><input id="note" type="text" name="note">
<label for="comment">Comment</label><textarea id="comment" name="comment"></textarea>
<button data-ah-submit>Send</button></form></body></html>
"""

const ControlMarkedPage = Head & """<h1>Retries?</h1><form>
<label for="n">Retries</label><input id="n" type="number" name="retries" data-ah-choice>
<label for="why">Why</label><textarea id="why" name="why"></textarea>
<button data-ah-submit>Send</button></form></body></html>
"""

const TwoGroupsPage = Head & """<h1>Two questions</h1><form>
<div data-ah-choice><label><input type="radio" name="q1" value="a"> A</label>
<input type="text" name="q1_other"></div>
<div data-ah-choice><label><input type="radio" name="q2" value="b"> B</label>
<input type="text" name="q2_other"></div>
<button data-ah-submit>Send</button></form></body></html>
"""

const UnmarkedPage = Head & """<h1>Plain</h1><form>
<label><input type="radio" name="answer" value="Merge"> Merge</label>
<input type="text" name="answer_other"><textarea name="comment"></textarea>
<button data-ah-submit>Send</button></form></body></html>
"""

type Fixture = object
  dir: string
  core: AskCore
  server: AskServer
  clock: FakeClock
  api: string

proc start(name: string): Fixture =
  result.dir = freshDir(name)
  discard addQuestion(result.dir, "q-marked", "Merge it?", html = MarkedPage,
                      createdAt = "2026-12-17T10:00:00Z")
  discard addQuestion(result.dir, "q-control", "Retries?", html = ControlMarkedPage,
                      createdAt = "2026-12-17T10:01:00Z")
  discard addQuestion(result.dir, "q-two", "Two questions", html = TwoGroupsPage,
                      createdAt = "2026-12-17T10:02:00Z")
  discard addQuestion(result.dir, "q-plain", "Plain", html = UnmarkedPage,
                      createdAt = "2026-12-17T10:03:00Z")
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

proc call(f: Fixture; path: string; meth = HttpGet; body = ""): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(f.api & path, httpMethod = meth, body = body,
                            headers = newHttpHeaders({"Content-Type": "application/json"}))
  let text = waitFor r.body
  Resp(code: r.code.int, body: (try: parseJson(text) except JsonParsingError: newJNull()))

proc answer(f: Fixture; id: string; values: JsonNode; comment = ""): Resp =
  f.call("/questions/" & id & "/answer", HttpPost, $(%*{"response": values, "comment": comment}))

proc expire(f: Fixture) =
  f.clock.advance(16)
  for _ in 0 ..< 20:
    f.core.tick()
    f.server.pump()
    poll(5)

proc answerFile(f: Fixture; id: string): JsonNode =
  let p = f.dir / "answers" / (id & ".json")
  if fileExists(p): parseJson(readFile(p)) else: nil

suite "FastHTML Ask: the data-ah-choice marker":
  test "the fixtures are what the marker needs (vacuity guard)":
    let dir = freshDir("marker-shape")
    let qdir = addQuestion(dir, "q-marked", "Merge it?", html = MarkedPage)
    let req = parseJson(readFile(qdir / "request.json"))
    check req["type"].getStr == "custom_form"
    check not req.hasKey("options") and not req.hasKey("questions")
    for page in [MarkedPage, ControlMarkedPage, TwoGroupsPage]:
      check "data-ah-choice" in page
    check "data-ah-choice" notin UnmarkedPage

  test "a marked page is portable, and its choice fields are in the question JSON":
    let f = start("marker-state")
    defer: f.stop()
    let q = f.core.find("q-marked")
    check q != nil and q.portable
    let r = f.call("/questions/q-marked")
    check r.code == 200
    let fields = r.body{"choice_fields"}
    check fields != nil and fields.kind == JArray
    var names: seq[string]
    if fields != nil:
      for x in fields: names.add x.getStr
    check "answer" in names and "answer_other" in names
    check "note" notin names and "comment" notin names
    check f.call("/questions/q-plain").body{"choice_fields"} == %*[]

  test "nothing chosen and no comment is refused on a marked custom_form page":
    let f = start("marker-refused")
    defer: f.stop()
    # The unmarked note is filled: it is not part of the choice.
    let r = f.answer("q-marked", %*{"answer": nil, "answer_other": " ", "note": "remember",
                                    "comment": ""}, comment = "  ")
    check r.code == 400
    check r.body{"reason"}.getStr == "empty_choice"
    check "nothing chosen" in r.body{"error"}.getStr
    let st = f.core.submit("q-marked", %*{"answer": nil, "answer_other": "", "note": "",
                                          "comment": ""}, "", sfTui)
    check st.status == ssEmptyChoice
    check f.core.held.len == 0
    f.expire()
    check f.answerFile("q-marked") == nil
    check eventsNamed(f.dir, "question.answered").len == 0
    # The same question takes an answer that says something (vacuity guard).
    check f.answer("q-marked", %*{"answer": "Merge", "answer_other": "", "note": "",
                                  "comment": ""}).code == 202

  test "a pick, another answer, a strip comment or a page comment is accepted":
    for (label, values, comment) in [
        ("pick", %*{"answer": "Hold", "answer_other": "", "note": "", "comment": ""}, ""),
        ("other", %*{"answer": nil, "answer_other": "after the freeze", "note": "", "comment": ""}, ""),
        ("strip comment", %*{"answer": nil, "answer_other": "", "note": "", "comment": ""}, "ask the owner"),
        ("page comment", %*{"answer": nil, "answer_other": "", "note": "", "comment": "neither"}, "")]:
      let f = start("marker-ok-" & label.replace(" ", "-"))
      defer: f.stop()
      let r = f.answer("q-marked", values, comment)
      checkpoint label
      check r.code == 202
      f.expire()
      let a = f.answerFile("q-marked")
      check a != nil and a{"values"} == values

  test "the marker on a control itself":
    let f = start("marker-control")
    defer: f.stop()
    check f.answer("q-control", %*{"retries": nil, "why": "unsure"}).code == 400
    check f.answer("q-control", %*{"retries": 3, "why": ""}).code == 202

  test "two marked groups are refused only when both are empty":
    let f = start("marker-two")
    defer: f.stop()
    check f.answer("q-two", %*{"q1": nil, "q1_other": "", "q2": nil, "q2_other": ""}).code == 400
    check f.answer("q-two", %*{"q1": nil, "q1_other": "", "q2": "b", "q2_other": ""}).code == 202

  test "an unmarked custom_form page is unaffected (negative control)":
    let f = start("marker-plain")
    defer: f.stop()
    let r = f.answer("q-plain", %*{"answer": nil, "answer_other": "", "comment": ""})
    check r.code == 202
    check r.body{"reason"} == nil
