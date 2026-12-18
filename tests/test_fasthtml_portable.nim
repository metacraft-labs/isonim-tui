## test_fasthtml_portable — the portable-subset validator
## (fasthtml/portable.nim; docs/fasthtml-ask.md).
##
## Real files in a temporary directory; no stand-ins.
##
## negative_control: the "every allowlisted …" page is portable; each
##   later test adds one disallowed thing to an otherwise portable page
##   and expects exactly that violation.
## falsifying_mutation: remove `"script"` handling in `validateDocument` —
##   "a remote script, even one named like the kit" fails.
## falsifying_mutation: let `checkDecls` accept any property — the
##   `position` check fails.

import std/[unittest, os, json, strutils, sequtils]
import isonim_tui/fasthtml/[portable, dom]

proc page(body: string; head = ""): string =
  "<!doctype html><html lang=en><head><meta charset=utf-8><title>t</title>" &
  "<link rel=stylesheet href=feedback-kit.css><script src=feedback-client.js></script>" &
  head & "</head><body>\n" & body & "\n</body></html>"

proc only(vs: seq[Violation]): Violation =
  check vs.len == 1
  if vs.len > 0: vs[0] else: Violation()

suite "portable subset validator":
  test "every allowlisted element, attribute, input type and property passes":
    var body = ""
    for e in PortableElements:
      case e
      of "input":
        for t in PortableInputTypes:
          body.add "<input type=" & t & " name=n" & t & " value=1 min=0 max=9 step=1 " &
                   "placeholder=p required data-ah-required checked id=i" & t & " class=c>\n"
      of "button": body.add "<button data-ah-submit name=b value=v>Go</button>\n"
      of "img": body.add "<img src=assets/a.png alt=a>\n<img src=\"data:image/png;base64,AA\" alt=b>\n"
      of "a": body.add "<a href=\"https://example.com\">x</a>\n"
      of "td", "th": body.add "<table><tr><" & e & " colspan=2 rowspan=1>x</" & e & "></tr></table>\n"
      of "details": body.add "<details open><summary>s</summary>d</details>\n"
      of "select": body.add "<select name=s multiple><option value=a selected>A</option></select>\n"
      of "figure": body.add "<figure data-ah-chart='{\"type\":\"bar\"}'></figure>\n"
      of "label": body.add "<label for=itext>l</label>\n"
      else: body.add "<" & e & " class=k id=x" & e & ">t</" & e & ">\n"
    var css = ""
    for p in PortableCssProperties: css.add p & ": 1px; "
    css = css.replace("display: 1px", "display: flex")
    body.add "<div style=\"color: var(--ah-fg); " & css & "\">styled</div>"
    let style = "<style>body > .ah-card, #main p { color: var(--ah-fg); display: grid }\n" &
                "/* a comment { position: fixed } */ div p.x { gap: 4px }</style>"
    let vs = validateHtml(page(body, style), "index.html")
    if vs.len > 0: echo vs
    check vs.len == 0

  test "a page's own script is allowed and marks it scripted (FHA-AREQ24)":
    let doc = parseHtml(page("<p>x</p>\n<script>alert(1)</script>"))
    check validateDocument(doc, "index.html").len == 0
    check doc.isScripted
    check not parseHtml(page("<p>x</p>")).isScripted      # the kit's client alone is not

  test "a remote script, even one named like the kit":
    let v = only validateHtml(page("<script src=\"https://cdn.example/feedback-client.js\"></script>"), "f.html")
    check v.kind == "element" and v.name == "script"

  test "a disallowed element, attribute, input type and button":
    check only(validateHtml(page("<iframe src=x></iframe>"), "f")).name == "iframe"
    check only(validateHtml(page("<p onclick=x>t</p>"), "f")).name == "p[onclick]"
    check only(validateHtml(page("<input type=file name=f>"), "f")).name == "input[type=file]"
    check only(validateHtml(page("<button>x</button>"), "f")).name == "button without data-ah-submit"

  test "disallowed CSS: property, display value, url(), foreign var, at-rule, selector":
    check only(validateHtml(page("<p style=\"position: absolute\">x</p>"), "f")).name == "position"
    check only(validateHtml(page("<p style=\"display: table\">x</p>"), "f")).name == "display: table"
    check only(validateHtml(page("<p style=\"background-color: url(x.png)\">x</p>"), "f")).name ==
      "background-color: url()"
    check only(validateHtml(page("<p style=\"color: var(--brand)\">x</p>"), "f")).name == "var(--brand)"
    let at = only validateHtml(page("", "<style>\n@import url(a.css);\n</style>"), "f")
    check at.kind == "at-rule" and at.name == "@import"
    let sel = only validateHtml(page("", "<style>a:hover { color: red }</style>"), "f")
    check sel.kind == "selector" and sel.name == "a:hover"
    check only(validateHtml(page("<p style=\"colorred\">x</p>"), "f")).kind == "property"

  test "a remote image and a foreign stylesheet":
    check only(validateHtml(page("<img src=\"http://x/y.png\" alt=y>"), "f")).kind == "url"
    check only(validateHtml(page("", "<link rel=stylesheet href=\"site.css\">"), "f")).name ==
      "link site.css"

  test "a directory: every html file, relative names, sorted":
    let dir = getTempDir() / ("fh-portable-" & $getCurrentProcessId())
    removeDir(dir)
    createDir(dir / "sub")
    writeFile(dir / "index.html", page("<p>ok</p>"))
    writeFile(dir / "sub" / "b.html", page("<iframe></iframe>"))
    writeFile(dir / "notes.txt", "<script>not html</script>")
    let r = validatePath(dir)
    check not r.portable
    check r.violations.len == 1
    check r.violations[0].file == "sub/b.html"
    let j = r.toJson
    check j["portable"].getBool == false
    check j["violations"][0]["kind"].getStr == "element"
    check j["violations"][0].hasKey("line")
    expect IOError: discard validatePath(dir / "missing")
