## test_fasthtml_form_values — typed form values (fasthtml/forms.nim;
## docs/fasthtml-ask.md, "Writing a question page").
##
## No stand-ins: real parsed pages.
##
## falsifying_mutation: make `controlValue` return a string for
##   `fcNumber` — "numbers" fails.
## falsifying_mutation: treat a repeated checkbox like a lone one — the
##   "repeated names" check fails.

import std/[unittest, json, os]
import isonim_tui/fasthtml/[dom, forms]

proc formOf(html: string): FhForm = extractForm(parseHtml(html))

suite "typed form values":
  test "numbers, ranges, text, textarea":
    let f = formOf("""<input type=number name=n value="12"><input type=range name=r value="2.5">
      <input type=number name=empty><input type=number name=bad value="x">
      <input name=t value="hi"><input type=email name=e value="a@b"><textarea name=ta>multi
line</textarea>""")
    let v = f.collectValues(f.initialState)
    check v == %*{"n": 12, "r": 2.5, "empty": nil, "bad": nil, "t": "hi", "e": "a@b",
                  "ta": "multi\nline"}

  test "a lone checkbox is a boolean":
    let f = formOf("<input type=checkbox name=a checked><input type=checkbox name=b>")
    check f.collectValues(f.initialState) == %*{"a": true, "b": false}

  test "repeated names collect arrays":
    let f = formOf("""<input type=checkbox name=tags value=x checked>
      <input type=checkbox name=tags value=y><input type=checkbox name=tags value=z checked>
      <input name=pair value=1><input name=pair value=2>""")
    check f.collectValues(f.initialState) == %*{"tags": ["x", "z"], "pair": ["1", "2"]}

  test "radios: the checked value, or null":
    let f = formOf("""<input type=radio name=r value=a><input type=radio name=r value=b checked>
      <input type=radio name=none value=x>""")
    check f.collectValues(f.initialState) == %*{"r": "b", "none": nil}

  test "selects: single and multiple":
    let f = formOf("""<select name=s><option>a</option><option value=bv>b</option></select>
      <select name=s2><option>a<option selected>b</select>
      <select name=m multiple><option selected>a<option>b<option selected value=cv>c</select>""")
    check f.collectValues(f.initialState) == %*{"s": "a", "s2": "b", "m": ["a", "cv"]}

  test "the submitter's name and value":
    let f = formOf("""<input name=x value=1><button data-ah-submit name=confirmed value=approve>Yes</button>
      <button data-ah-submit name=confirmed value=reject>No</button><button data-ah-submit>Plain</button>""")
    let buttons = f.submitButtons
    check buttons.len == 3
    check f.collectValues(f.initialState, buttons[1].index) == %*{"x": "1", "confirmed": "reject"}
    check f.collectValues(f.initialState, buttons[2].index) == %*{"x": "1"}

  test "unnamed and excluded controls contribute nothing":
    let f = formOf("<input value=x><input type=hidden name=h value=1><input type=file name=f>")
    check f.collectValues(f.initialState) == newJObject()

  test "data-ah-required and required":
    let f = formOf("""<label for=a>Alpha</label><input id=a name=a data-ah-required>
      <label><input type=checkbox name=agree required> I agree</label>
      <input type=radio name=pick value=1 data-ah-required><input type=radio name=pick value=2>
      <select name=m multiple data-ah-required><option>x</select>
      <input name=opt>""")
    let v = f.collectValues(f.initialState)
    check f.missingRequired(v) == @["Alpha", "I agree", "pick", "m"]
    var st = f.initialState
    st[0].text = "filled"
    st[1].checked = true
    st[3].checked = true
    st[4].selected = @[0]
    check f.missingRequired(f.collectValues(st)).len == 0

  test "labels: for=, wrapping, placeholder, name":
    let f = formOf("""<label for=x>By for</label><input id=x name=x>
      <label>Wrapped <input name=y></label><input name=z placeholder="Ph"><input name=w>""")
    check f.controls[0].label == "By for"
    check f.controls[1].label == "Wrapped"
    check f.controls[2].label == "Ph"
    check f.controls[3].label == "w"

  test "a draft round-trips through stateFromValues":
    let f = formOf("""<input type=number name=n value=1><input type=checkbox name=c>
      <input type=checkbox name=t value=a><input type=checkbox name=t value=b>
      <input type=radio name=r value=x><input type=radio name=r value=y>
      <select name=m multiple><option>p<option>q</select><textarea name=ta></textarea>
      <input name=pair><input name=pair>""")
    let draft = %*{"n": 7, "c": true, "t": ["b"], "r": "y", "m": ["q"], "ta": "note",
                   "pair": ["1", "2"]}
    check f.collectValues(f.stateFromValues(draft)) == draft

  test "the browser parity fixture (also checked by the browser test)":
    # tests/fasthtml_fixtures/parity.html is submitted in a real browser by
    # tests/browser/test_fasthtml_ask_browser.mjs, which expects the same JSON from
    # feedback-client.js: the two implementations of the typing rules must agree.
    let here = currentSourcePath().parentDir / "fasthtml_fixtures"
    let f = formOf(readFile(here / "parity.html"))
    let expected = parseFile(here / "parity.expected.json")
    check f.collectValues(f.initialState, f.submitButtons[0].index) == expected
