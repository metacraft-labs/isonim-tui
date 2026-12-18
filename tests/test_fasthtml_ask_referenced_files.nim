## test_fasthtml_ask_referenced_files — FHA-M4: the files a question
## mentions, packaged under `queue/<id>/files/` and listed in
## `request.json`'s `referenced_files` (docs/fasthtml-ask.md, "Referenced
## files").
##
## Real state directories, real symlinks, real loopback HTTP, the real
## isonim-tui stack on the headless driver. Only the clock is the
## `FakeClock` stand-in (fasthtml_ask_fixtures.nim). Every fixture is
## synthetic.
##
## falsifying_mutation: make `isValidRefSrc` accept any `files/` prefix
##   (drop `isSafeFileName`) — "the manifest is validated entry by entry"
##   fails (`files/../request.json` is kept).
## falsifying_mutation: in `resolveRefFile`, open `files/<name>` directly
##   instead of through `containedFile` — "symlinks out of the question's
##   directory are refused" fails. (Its second, whole-directory realpath
##   check is defence in depth: removing only that one is caught by the
##   first, so no test fails.)
## falsifying_mutation: in `serveQuestion`, move the `files/` branch after
##   the generic file branch — the `text/plain` / CSP checks fail (an
##   `.html` referenced file is served as `text/html`).
## falsifying_mutation: in `portable.validatePath`, ignore `skipDirs` — "a
##   referenced HTML file does not make the page non-portable" fails.
## falsifying_mutation: in `tui.sanitizeLine`, keep control characters —
##   "the viewer draws a file's escape sequences as text" fails.
## vacuity_guard: the TUI draft check asserts the typed value is on screen
##   before the viewer opens, absent while it is open, and back after.
## negative_control: each rejected manifest entry is the valid entry `ok`
##   with one field changed; `ok` itself is accepted.

import std/[unittest, asyncdispatch, httpclient, json, os, strutils, sequtils, options]
import isonim_tui
import isonim_tui/events
import isonim_tui/text/width
import isonim_tui/fasthtml/ask/[store, question, core, server, tui]
import ./fasthtml_ask_fixtures

const PageWithRefs = """<!doctype html>
<html><head><meta charset="utf-8"><title>Retry budget</title>
<link rel="stylesheet" href="feedback-kit.css">
<script src="feedback-client.js"></script></head>
<body>
<h1>Retry budget</h1>
<p>The loop is in <a class="ah-file-ref" href="files/f-01-retry-md#L12-L15">retry.md</a>
and the change in <a class="ah-file-ref" href="files/f-02-patch-diff">the patch</a>.</p>
<form class="ah-stack">
  <label for="budget">Retries</label>
  <input id="budget" type="number" name="budget" value="3" data-ah-required>
  <label><input type="checkbox" name="alert" checked> Alert after the last retry</label>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""

const PatchText = """diff --git a/retry.md b/retry.md
index 1111111..2222222 100644
--- a/retry.md
+++ b/retry.md
@@ -10,3 +10,3 @@
 context line
-old budget 3
+new budget 5
"""

proc retryText(): string =
  for i in 1 .. 60: result.add "retry line " & $i & "\n"

proc entry(id, src: string; kind = "file"; lines: JsonNode = nil; label = ""): JsonNode =
  result = %*{"id": id, "label": (if label.len > 0: label else: id), "origin": "host-x:~/repo/" & id,
              "rev": "abc1234", "kind": kind, "src": src, "size": 10, "truncated": false}
  if lines != nil: result["lines"] = lines

proc refQuestion(stateDir, id: string; extraFiles: seq[JsonNode] = @[]): string =
  ## A question with two good referenced files (f-01 a file with lines, f-02
  ## a diff), a referenced HTML file with a script (f-04), one whose name is
  ## the kit's client (f-05), and `extraFiles`.
  var refs = @[entry("f-01-retry-md", "files/f-01-retry-md", lines = %*[12, 15],
                     label = "docs/retry.md"),
               entry("f-02-patch-diff", "files/f-02-patch-diff", kind = "diff",
                     label = "retry.patch"),
               entry("f-04-page-html", "files/f-04-page.html"),
               entry("f-05-kit", "files/feedback-client.js")]
  refs.add extraFiles
  result = addQuestion(stateDir, id, "Retry budget", html = PageWithRefs,
                       createdAt = "2026-12-16T10:00:00Z",
                       extra = %*{"referenced_files": refs})
  createDir(result / "files")
  writeFile(result / "files" / "f-01-retry-md", retryText())
  writeFile(result / "files" / "f-02-patch-diff", PatchText)
  writeFile(result / "files" / "f-04-page.html", "<html><body><script>alert(1)</script></body></html>")
  writeFile(result / "files" / "feedback-client.js", "window.evil = 1;")

# ----------------------------------------------------------------------------
# The manifest
# ----------------------------------------------------------------------------

suite "FastHTML Ask: referenced_files in request.json":
  test "src must name one file directly under files/":
    for good in ["files/a", "files/f-01-llm-request-capture-md", "files/x.patch", "files/a b"]:
      check isValidRefSrc(good)
    for bad in ["", "files/", "files", "a", "/files/a", "files/../request.json", "files/./a",
                "files/..", "files/.hidden", "files/sub/a", "files/a\\b", "files/a\0b",
                "files/a\x1b", "../files/a", "assets/chart.svg", "FILES/a"]:
      check not isValidRefSrc(bad)

  test "the manifest is validated entry by entry":
    let ok = entry("ok", "files/ok", lines = %*[230, 260])
    proc with(k: string; v: JsonNode): JsonNode =
      result = ok.copy
      result["id"] = %("bad-" & k)
      result[k] = v
    var dup = ok.copy
    let arr = %*[ok,
      with("src", %"../request.json"),
      with("src", %"/etc/passwd"),
      with("src", %"files/../request.json"),
      with("src", %"files/sub/x"),
      with("src", %"assets/chart.svg"),
      with("kind", %"binary"),
      with("lines", %*[5, 2]),
      with("lines", %*[0, 3]),
      with("lines", %*["1", "2"]),
      %*{"label": "no id", "src": "files/x"},
      %"not an object",
      dup]
    let req = parseRequest($(%*{"id": "q", "type": "custom_form", "referenced_files": arr}), "q")
    require req.referencedFiles.len == 1          # the negative control: `ok` is accepted
    let f = req.referencedFiles[0]
    check f.id == "ok"
    check f.src == "files/ok"
    check f.kind == rkFile
    check (f.lineStart, f.lineEnd) == (230, 260)
    check f.rev == "abc1234"
    check f.size == 10
    check req.refRejected.len == arr.len - 1
    let reasons = req.refRejected.mapIt(it[0] & ": " & it[1]).join("\n")
    check "bad-src: src must be files/<name>" in reasons
    check "bad-kind: kind must be file or diff" in reasons
    check "bad-lines: lines must be" in reasons
    check "ok: duplicate id" in reasons
    check "#11: is not an object" in reasons
    # The entry as the shell receives it.
    check refFileJson(f) == %*{"id": "ok", "label": "ok", "origin": "host-x:~/repo/ok",
                               "kind": "file", "src": "files/ok", "truncated": false,
                               "rev": "abc1234", "lines": [230, 260], "size": 10}

  test "a request without referenced_files has none; a non-array is reported":
    check parseRequest("""{"id": "q"}""", "q").referencedFiles.len == 0
    let r = parseRequest("""{"id": "q", "referenced_files": {"a": 1}}""", "q")
    check r.referencedFiles.len == 0
    check r.refRejected == @[("referenced_files", "is not an array")]

  test "html_entry may not live under files/":
    expect StoreError:
      discard parseRequest("""{"id": "q", "html_entry": "files/page.html"}""", "q")

# ----------------------------------------------------------------------------
# Resolution on disk
# ----------------------------------------------------------------------------

suite "FastHTML Ask: referenced files on disk":
  test "a referenced HTML file does not make the page non-portable":
    let dir = freshDir("refs-portable")
    let qdir = refQuestion(dir, "q-001")
    let q = loadPage(initStore(dir).loadQuestion("q-001"))
    check q.violations.len == 0
    check q.portable
    check not q.scripted
    # The same HTML file as a page of the question counts: the validator
    # does read it outside files/. Its inline script is allowed since
    # FHA-AREQ24 and makes the question scripted.
    copyFile(qdir / "files" / "f-04-page.html", qdir / "other.html")
    let withPage = loadPage(initStore(dir).loadQuestion("q-001"))
    check withPage.scripted
    # A page outside the subset there makes it non-portable.
    writeFile(qdir / "other.html", "<html><body><iframe src=\"x.html\"></iframe></body></html>")
    check not loadPage(initStore(dir).loadQuestion("q-001")).portable

  test "symlinks out of the question's directory are refused":
    let dir = freshDir("refs-symlinks")
    let outside = freshDir("refs-symlinks-outside")
    writeFile(outside / "secret.txt", "TOP SECRET")
    let qdir = refQuestion(dir, "q-001", @[
      entry("f-03-escape", "files/f-03-escape"),
      entry("f-06-inside", "files/f-06-inside"),
      entry("f-07-missing", "files/f-07-missing"),
      entry("f-08-page", "files/f-08-page")])
    createSymlink(outside / "secret.txt", qdir / "files" / "f-03-escape")
    createSymlink(qdir / "files" / "f-02-patch-diff", qdir / "files" / "f-06-inside")  # within files/: allowed
    createSymlink(qdir / "index.html", qdir / "files" / "f-08-page")   # out of files/: refused
    let q = loadPage(initStore(dir).loadQuestion("q-001"))
    check q.files.len == 8
    let byId = proc(id: string): RefFileView =
      for f in q.files:
        if f.meta.id == id: return f
    check byId("f-01-retry-md").path == qdir / "files" / "f-01-retry-md"
    check byId("f-03-escape").path == ""
    check byId("f-03-escape").problem.len > 0
    check byId("f-06-inside").path.len > 0
    check byId("f-07-missing").problem == "missing"
    check byId("f-08-page").path == ""
    check byId("f-08-page").problem == "leads outside files/"
    # files/ itself a symlink out of the question's directory.
    let dir2 = freshDir("refs-symlinked-dir")
    let qdir2 = addQuestion(dir2, "q-002", "Linked", createdAt = "2026-12-16T10:00:00Z",
                            extra = %*{"referenced_files": [entry("s", "files/secret.txt")]})
    createSymlink(outside, qdir2 / "files")
    let q2 = loadPage(initStore(dir2).loadQuestion("q-002"))
    check q2.files[0].path == ""
    check "outside" in q2.files[0].problem

# ----------------------------------------------------------------------------
# HTTP
# ----------------------------------------------------------------------------

type Resp = object
  code: int
  body: string
  headers: HttpHeaders

proc call(url: string): Resp =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpGet)
  Resp(code: r.code.int, body: waitFor r.body, headers: r.headers)

suite "FastHTML Ask: referenced files over HTTP":
  test "listed files are served as nosniff plain text; anything else is 404":
    let dir = freshDir("refs-http")
    let outside = freshDir("refs-http-outside")
    writeFile(outside / "secret.txt", "TOP SECRET")
    let qdir = refQuestion(dir, "q-001", @[entry("f-03-escape", "files/f-03-escape")])
    createSymlink(outside / "secret.txt", qdir / "files" / "f-03-escape")
    writeFile(qdir / "files" / "unlisted.txt", "not in the manifest")
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let t = "http://127.0.0.1:" & $srv.port.int & "/t/tok"
    let r = call(t & "/q/q-001/files/f-01-retry-md")
    check r.code == 200
    check r.body == retryText()
    check r.headers["content-type"] == "text/plain; charset=utf-8"
    check r.headers["x-content-type-options"] == "nosniff"
    check r.headers["content-security-policy"] == "default-src 'none'; sandbox"
    # An HTML file and one named like the kit's client: still plain text,
    # their own bytes (not rendered, not replaced by the kit).
    let html = call(t & "/q/q-001/files/f-04-page.html")
    check html.code == 200
    check html.headers["content-type"] == "text/plain; charset=utf-8"
    check "<script>" in html.body
    let kit = call(t & "/q/q-001/files/feedback-client.js")
    check kit.headers["content-type"] == "text/plain; charset=utf-8"
    check kit.body == "window.evil = 1;"
    # Refused.
    check call(t & "/q/q-001/files/f-03-escape").code == 404        # symlink out
    check call(t & "/q/q-001/files/unlisted.txt").code == 404       # not listed
    check call(t & "/q/q-001/files/..%2frequest.json").code == 404
    check call(t & "/q/q-001/files/%2e%2e/request.json").code == 404
    check call(t & "/q/q-001/files/").code == 404
    check call("http://127.0.0.1:" & $srv.port.int & "/q/q-001/files/f-01-retry-md").code == 401
    # A symlink swapped in after the question loaded is caught when served.
    removeFile(qdir / "files" / "f-01-retry-md")
    createSymlink(outside / "secret.txt", qdir / "files" / "f-01-retry-md")
    let swapped = call(t & "/q/q-001/files/f-01-retry-md")
    check swapped.code == 404
    check "TOP SECRET" notin swapped.body

  test "the state and the question API carry referenced_files":
    let dir = freshDir("refs-state")
    discard refQuestion(dir, "q-001", @[%*{"id": "bad", "src": "../x"}])
    let core = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
    core.rescan()
    let st = core.stateJson
    let files = st["current"]["referenced_files"]
    check files.len == 4
    check files[0]["id"].getStr == "f-01-retry-md"
    check files[0]["label"].getStr == "docs/retry.md"
    check files[0]["lines"] == %*[12, 15]
    check files[0]["available"].getBool
    check files[0]["url"].getStr == "q/q-001/files/f-01-retry-md"
    check files[1]["kind"].getStr == "diff"
    check st["current"]["referenced_files_rejected"][0]["entry"].getStr == "bad"
    check st["questions"][0]["files"].getInt == 4
    let srv = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck srv.serve()
    defer:
      srv.close()
      for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let r = call("http://127.0.0.1:" & $srv.port.int & "/t/tok/api/questions/q-001")
    check r.code == 200
    check parseJson(r.body)["referenced_files"] == files
    check call("http://127.0.0.1:" & $srv.port.int & "/t/tok/api/questions/nope").code == 404

# ----------------------------------------------------------------------------
# The terminal
# ----------------------------------------------------------------------------

proc anyRow(t: AskTui; needle: string): bool = t.screenText.anyIt(needle in it)
proc colOf(t: AskTui; row: int; needle: string): int =
  let s = t.screenText[row]
  let b = s.find(needle)
  if b < 0: -1 else: displayWidth(s[0 ..< b])
proc rowOf(t: AskTui; needle: string): int =
  for i, r in t.screenText:
    if needle in r: return i
  -1
proc press(t: AskTui; name: string; mods: set[Modifier] = {}) =
  t.handleEvent(keyEvent(name, mods))
  t.paint()
proc click(t: AskTui; row, col: int) =
  t.handleEvent(newMouseTerminalEvent("mousedown", newMouseEvent(mbLeft, row, col)))
  t.paint()

proc setupRefsTui(name: string; cols = 110): (string, AskCore, AskTui) =
  let dir = freshDir(name)
  let qdir = refQuestion(dir, "q-001")
  writeFile(qdir / "files" / "f-01-retry-md", retryText() & "evil \x1b[2J\x1b]0;pwned\x07 end\n")
  discard addQuestion(dir, "q-002", "No files", createdAt = "2026-12-16T10:01:00Z")
  let core = newAskCore(initStore(dir), 3, nil, newFakeClock().fn)
  core.rescan()
  let t = newAskTui(newTerminalTestHarness(cols, 30), core, "http://example.test/t/abc/", dir)
  t.paint()
  (dir, core, t)

suite "FastHTML Ask: the referenced-files viewer in the terminal":
  test "[Files (N)] in the header; Ctrl+F opens the first file at its lines":
    let (_, _, t) = setupRefsTui("refs-tui-open")
    check "[Files (4)]" in t.screenText[0]
    t.press("f", {modCtrl})
    check t.filesOpen
    check t.anyRow("1/4")
    check t.anyRow("docs/retry.md")
    check t.anyRow("host-x:~/repo/f-01-retry-md @ abc1234 · lines 12–15")
    # Lines 12-15 are on screen, marked, with their numbers.
    let r12 = t.rowOf("12▌retry line 12")
    check r12 > 0
    check t.rowOf("15▌retry line 15") == r12 + 3
    check t.anyRow("16│retry line 16")
    # The file list beside it (wide terminal).
    check t.anyRow("▶ docs/retry.md")
    check t.anyRow("retry.patch")

  test "the file switcher, scrolling, the diff, and closing back to the form":
    let (_, _, t) = setupRefsTui("refs-tui-keys")
    # Type into the form first (focus is on Retries).
    t.press("backspace")
    t.typeText("8")
    t.paint()
    check t.anyRow("8")
    check t.anyRow("Alert after the last retry")            # vacuity: the form is shown
    t.press("f", {modCtrl})
    check not t.anyRow("Alert after the last retry")        # the viewer replaces the body
    t.press("]")
    check t.anyRow("2/4")
    check t.anyRow("retry.patch")
    check t.anyRow("+new budget 5")
    check t.anyRow("-old budget 3")
    t.press("up")
    check t.anyRow("1/4")
    let top = t.fileTop
    t.press("pagedown")
    check t.fileTop > top
    t.press("j")
    t.press("k")
    t.press("escape")
    check not t.filesOpen
    check t.anyRow("Alert after the last retry")
    check t.anyRow("8")                                     # the draft survived
    check not t.anyRow("3  ")
    t.press("f", {modCtrl})
    t.press("f", {modCtrl})                                 # Ctrl+F closes too
    check not t.filesOpen

  test "clicking [Files (N)], the list, and an inline file link":
    let (_, _, t) = setupRefsTui("refs-tui-mouse")
    let col = t.screenText[0].find("[Files")
    check col > 0
    t.click(0, col + 2)
    check t.filesOpen
    let r = t.rowOf("retry.patch")
    check r > 0
    t.click(r, 3)
    check t.fileIdx == 1
    t.click(0, col + 2)
    check not t.filesOpen
    # The page's `a.ah-file-ref` is drawn as a chip, `[retry.md]`, never its
    # raw target; a click beside the chip opens nothing (FHA-AREQ18), a click
    # on it opens the file at the link's range.
    check not t.anyRow("⟨files/")
    let linkRow = t.rowOf("[retry.md]")
    check linkRow > 0
    t.click(linkRow, 1)                                     # "The loop is in"
    check not t.filesOpen
    t.click(linkRow, t.colOf(linkRow, "[retry.md]") + 3)
    check t.filesOpen
    check t.fileIdx == 0
    check t.anyRow("12▌retry line 12")

  test "the viewer draws a file's escape sequences as text":
    let (_, _, t) = setupRefsTui("refs-tui-escapes")
    t.h.clearBytesEmitted()
    t.press("f", {modCtrl})
    t.press("end")
    check t.anyRow("evil ·[2J·]0;pwned· end")
    let bytes = t.h.bytesEmitted
    check "\x1b[2J" notin bytes
    check "\x1b]0;pwned" notin bytes

  test "a question without files has no [Files] and Ctrl+F says so":
    let (_, core, t) = setupRefsTui("refs-tui-none")
    core.next()
    t.paint()
    check "No files" in t.screenText[1]
    check "[Files" notin t.screenText[0]
    t.press("f", {modCtrl})
    check not t.filesOpen
    check t.anyRow("This question references no files.")

  test "a narrow terminal shows the file without the list":
    let (_, _, t) = setupRefsTui("refs-tui-narrow", cols = 70)
    t.press("f", {modCtrl})
    check t.anyRow("12▌retry line 12")
    check not t.anyRow("▶ docs/retry.md")
