## test_fasthtml_dom — the FastHTML parser (fasthtml/dom.nim).
##
## Pure input → tree checks; no stand-ins.
##
## falsifying_mutation: drop the `impliedEndFor` loop in `openElement` —
##   "implied end tags" fails (the second <li> nests in the first).
## falsifying_mutation: stop counting newlines in `advanceLines` — the
##   line-number checks fail.

import std/[unittest, strutils, sequtils]
import isonim_tui/fasthtml/dom

proc tags(n: FhNode): seq[string] =
  for c in n.children:
    if c.kind == fhElement: result.add c.tag

suite "FastHTML parser":
  test "elements, attributes and text":
    let d = parseHtml("<div class='a b' id=x data-ah-chart=\"{&quot;a&quot;:1}\">Hi <b>there</b></div>")
    let div0 = d.root.children[0]
    check div0.tag == "div"
    check div0.attr("class") == "a b"
    check div0.hasClass("b")
    check div0.attr("id") == "x"
    check div0.attr("data-ah-chart") == "{\"a\":1}"
    check div0.textContent == "Hi there"

  test "void and self-closing elements do not nest":
    let d = parseHtml("<p>a<br>b<img src=x.png>c<input type=text/>d</p>")
    let p = d.root.children[0]
    check p.tags == @["br", "img", "input"]
    check p.textContent == "abcd"

  test "implied end tags":
    let d = parseHtml("<ul><li>one<li>two</ul><p>x<p>y<select><option>a<option>b</select>")
    check d.root.children[0].tags == @["li", "li"]
    check d.root.tags == @["ul", "p", "p"]
    let sel = d.root.findFirst("select")
    check sel.tags == @["option", "option"]
    let t = parseHtml("<table><tr><td>1<td>2<tr><td>3</table>").root.children[0]
    check t.tags == @["tr", "tr"]
    check t.children[0].tags == @["td", "td"]

  test "character references":
    check decodeEntities("a &amp; b &lt;c&gt; &#65;&#x42; &nbsp;&mdash; &bogus; &") ==
      "a & b <c> AB  — &bogus; &"

  test "raw text: script, style, textarea":
    let d = parseHtml("<style>p > a { color: red }</style><script>if (a < b) {}</script>" &
                      "<textarea>\n&lt;keep&gt; <b>x</b></textarea>")
    check d.root.children[0].textContent == "p > a { color: red }"
    check d.root.children[1].textContent == "if (a < b) {}"
    check d.root.children[2].textContent == "<keep> <b>x</b>"

  test "line numbers":
    let d = parseHtml("<html>\n<body>\n<!-- c\n -->\n<p\n class=x>t</p>\n<input>\n</body></html>")
    check d.root.findFirst("body").line == 2
    check d.root.findFirst("p").line == 5
    check d.root.findFirst("input").line == 7

  test "comments and doctype are not content":
    let d = parseHtml("<!doctype html><!-- <p>no</p> --><p>yes</p>")
    check d.root.findFirst("p").textContent == "yes"
    check d.root.tags == @["p"]

  test "malformed input never raises":
    for s in ["<", "<<>>", "<div", "</div>", "<a href='x", "<!--", "<p class=>",
              "<1>", "<div><span></div></span>", "&#xZZ;", "<textarea>open",
              repeat("<div>", 500)]:
      let d = parseHtml(s)
      check d.root != nil

  test "bounds: depth and node count":
    let deep = parseHtml(repeat("<div>", MaxDepth + 10) & "x")
    check deep.errors.len > 0
    let many = parseHtml(repeat("<span></span>", MaxNodes + 5))
    check many.nodeCount <= MaxNodes
    check many.errors.anyIt(it.message.startsWith("node limit"))

  test "body and title":
    let d = parseHtml("<html><head><title> T </title></head><body><p>x</p></body></html>")
    check d.title == "T"
    check d.body.tag == "body"
