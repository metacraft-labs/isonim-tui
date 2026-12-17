## test_fasthtml_ask_author_form — a structured type answered by the
## author's own form keeps its values (docs/fasthtml-ask.md, "Response
## shapes").
##
## Real state directories and question pages; the answer goes through the
## core's submit and commit to `answers/<id>.json`. Only the clock is the
## `FakeClock` stand-in.
##
## falsifying_mutation: drop the `hasOptionList` guard from `mapResponse` —
##   the answer becomes {"selectedOptions": []} and the first case fails.
## falsifying_mutation: drop `authorFormValues` from the `confirmation`
##   branch — "a confirmation page with its own form" fails.
## vacuity_guard: the fixture's request.json is asserted to have no
##   `options` key and its page to hold the `answer` radios, and no form is
##   synthesized for it, before anything is answered.
## negative_control: an `options` question with an options list still maps
##   to `selectedOptions` labels, and a synthesized `question` to `text`.

import std/[unittest, json, os, strutils]
import isonim_tui/fasthtml/ask/[store, core, question]
import ./fasthtml_ask_fixtures

const ChoicePage = """<!doctype html><html><head><meta charset="utf-8">
<link rel="stylesheet" href="feedback-kit.css"><script src="feedback-client.js"></script></head>
<body><h1>Which cache?</h1><form class="ah-stack">
<label><input type="radio" name="answer" value="lru"> LRU</label>
<label><input type="radio" name="answer" value="lfu"> LFU</label>
<label for="other">Other</label><input id="other" type="text" name="answer_other" value="">
<div class="ah-actions"><button data-ah-submit>Send</button></div></form></body></html>
"""

proc load(dir, id: string): Question = loadPage(initStore(dir).loadQuestion(id))

suite "FastHTML Ask: the author's own form on a structured type":
  test "options without an options list keeps {answer} instead of selectedOptions: []":
    let dir = freshDir("author-options")
    discard addQuestion(dir, "q-opt", "Which cache?", html = ChoicePage, qtype = "options")
    let req = parseFile(dir / "queue" / "q-opt" / "request.json")
    check not req.hasKey("options") and not req.hasKey("questions")
    check "name=\"answer\"" in readFile(dir / "queue" / "q-opt" / "index.html")
    let q = load(dir, "q-opt")
    check synthesizedForm(q.request) == ""          # the page is the form
    let values = %*{"answer": "lfu", "answer_other": ""}
    let r = q.mapResponse(values)
    check r == values
    check not r.hasKey("selectedOptions")
    # Through the core to the answer file.
    let clock = newFakeClock()
    let c = newAskCore(initStore(dir), 2, nil, clock.fn)
    c.rescan()
    check c.submit("q-opt", values, "", sfWeb).status == ssHeld
    clock.advance(3)
    c.tick()
    let ans = parseFile(dir / "answers" / "q-opt.json")
    check ans["response"]["answer"].getStr == "lfu"

  test "a confirmation page with its own form keeps its values":
    let dir = freshDir("author-confirm")
    discard addQuestion(dir, "q-c", "Ship it?", html = ChoicePage, qtype = "confirmation")
    let q = load(dir, "q-c")
    check q.mapResponse(%*{"answer": "lru"}) == %*{"answer": "lru"}
    # The synthesized buttons still map (negative control).
    check q.mapResponse(%*{"confirmed": "approve"}) == %*{"confirmed": true}
    check q.mapResponse(%*{"confirmed": "reject"}) == %*{"confirmed": false}

  test "a question page with its own form keeps its values; the synthesized one maps to text":
    let dir = freshDir("author-question")
    discard addQuestion(dir, "q-q", "Why?", html = ChoicePage, qtype = "question")
    let q = load(dir, "q-q")
    check q.mapResponse(%*{"answer": "lfu"}) == %*{"answer": "lfu"}
    check q.mapResponse(%*{"text": "because"}) == %*{"text": "because"}
    check q.mapResponse(newJObject()) == %*{"text": ""}

  test "options with an options list still maps to selectedOptions (negative control)":
    let dir = freshDir("author-listed")
    discard addQuestion(dir, "q-l", "Pick", html = "", qtype = "options",
      extra = %*{"options": [{"label": "Least recent", "value": "lru"}, {"label": "Least frequent", "value": "lfu"}]})
    let q = load(dir, "q-l")
    check synthesizedForm(q.request).len > 0
    check q.mapResponse(%*{"selectedOptions": "lfu"}) == %*{"selectedOptions": ["Least frequent"]}
