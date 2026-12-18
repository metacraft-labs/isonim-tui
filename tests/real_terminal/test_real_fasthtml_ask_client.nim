## test_real_fasthtml_ask_client — `fasthtml-ask client` in a real pty
## beside a running `fasthtml-ask` (docs/fasthtml-ask.md, "One question in a
## pane of its own"; spec FHA-AREQ19 §6.4).
##
## Builds the binary, starts it as the app (`--no-tui`, a 2 s undo window)
## on a temporary state directory, then spawns `fasthtml-ask client` under
## TermAssert (a real pty, the screen decoded by libvterm) on a pending, an
## answered and an unknown question. The client finds the app through
## `<dir>/url`, as the tmux split does. The app's `api/state` is read over
## HTTP before and after. No stand-ins.
##
## falsifying_mutation: in `client.applyRecord`, skip the answered banner —
##   the "ALREADY ANSWERED" wait times out.
## falsifying_mutation: in `client.remoteFor`'s submit, drop
##   `"keep_current": true` while the app's terminal shows the question —
##   "the app's current is unchanged" fails.
## vacuity_guard: the answer file is checked absent before the Send and
##   present (with the pick and surface "tui") after it; the pane is checked
##   to show the pending form first.

import std/[unittest, times, os, osproc, json, strutils, httpclient, options]
import term_assert
import ./test_helpers
import ./diagnostics

const
  P = "q-20261218T050000-aaaaaa"
  A = "q-20261218T040000-cccccc"
  X = "q-20991231T000000-ffffff"

proc buildAskBinary(): string =
  let here = currentSourcePath().parentDir()
  let repoRoot = here.parentDir().parentDir()
  let src = repoRoot / "tools" / "fasthtml_ask" / "fasthtml_ask.nim"
  result = realTerminalBinDir() / "fasthtml-ask"
  let cmd = "nim c --styleCheck:usages --styleCheck:error --mm:orc -d:release " &
            "--hints:off --warnings:off -o:" & quoteShell(result) & " " & quoteShell(src)
  let (output, code) = execCmdEx(cmd, workingDir = repoRoot)
  if code != 0:
    raise newException(IOError, "failed to compile fasthtml-ask:\n" & output)

proc writeState(state: string) =
  for (id, title, at) in [(P, "Pick a rollout", "2026-12-18T05:00:00Z"),
                          (A, "Old rollout", "2026-12-18T04:00:00Z"),
                          ("q-20261218T051000-bbbbbb", "Something else", "2026-12-18T05:10:00Z")]:
    let dir = state / "queue" / id
    createDir(dir / "files")
    writeFile(dir / "files" / "plan.md", "# Plan\nthe plan for " & title & "\n")
    writeFile(dir / "request.json", $(%*{"id": id, "title": title, "type": "options",
      "options": ["Rolling", "Blue-green"], "created_at": at, "asker": "host-a:w1",
      "ah_session_id": "s-" & id,
      "referenced_files": [{"id": "f-plan", "label": "docs/plan.md", "src": "files/plan.md"}]}))
  createDir(state / "answers")
  writeFile(state / "answers" / (A & ".json"), $(%*{"id": A, "answered_at": "2026-12-18T03:26:00Z",
    "surface": "web", "response": {"selectedOptions": ["Rolling"]},
    "values": {"selectedOptions": "Rolling"}, "comment": "go slow", "revision": 1}))

proc currentOf(url: string): string =
  let c = newHttpClient()
  defer: c.close()
  let st = parseJson(c.getContent(url & "api/state"))
  if st["current"].kind == JObject: st["current"]["id"].getStr else: ""

suite "real terminal: fasthtml-ask client":
  test "test_real_fasthtml_ask_client_pending_answered_unknown":
    let bin = buildAskBinary()
    let root = getTempDir() / ("fasthtml-ask-client-pty-" & $getCurrentProcessId())
    removeDir(root)
    let state = root / "state"
    writeState(state)
    let app = startProcess(bin, args = ["--dir", state, "--host", "127.0.0.1", "--no-tui",
                                        "--undo-window-secs", "2"], options = {poStdErrToStdOut})
    defer:
      app.terminate()                # our own child only
      discard app.waitForExit(5000)
      app.close()
    var waited = 0
    while not fileExists(state / "url") and waited < 10000:
      sleep(50)
      waited += 50
    let url = readFile(state / "url").strip
    let before = currentOf(url)
    check before.len > 0
    # 1. A pending question: answered in the pane.
    var sess = newTuiTest(bin, @["client", "--dir", state, "--question", P, "--graphics", "off"])
               .width(100).height(30).spawn()
    var name = "test_real_fasthtml_ask_client_pending"
    try:
      sess.waitForText("Pick a rollout", initDuration(seconds = 10))
      sess.waitForText("● live", initDuration(seconds = 5))
      sess.waitForText("( ) Blue-green", initDuration(seconds = 5))
      check sess.screenContents().contains("[ Send Answer (^S) ]")
      check currentOf(url) == before
      check not fileExists(state / "answers" / (P & ".json"))
      sess.sendKey("down")
      sess.send(" ")
      sess.waitForText("(•) Blue-green", initDuration(seconds = 5))
      sess.sendControl('s')
      sess.waitForText("This answer is being sent", initDuration(seconds = 5))
      sess.waitForText("ANSWERED", initDuration(seconds = 10))
      let a = parseFile(state / "answers" / (P & ".json"))
      check a["surface"].getStr == "tui"
      check a["response"]["selectedOptions"][0].getStr == "Blue-green"
      check sess.screenContents().contains("Recorded Answer")
      check currentOf(url) == before or before == P
      sess.send("q")
      check sess.waitExit(initDuration(seconds = 5)) == some(0)
      check app.running
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()
    # 2. An answered question: the banner, the recorded answer, its file.
    sess = newTuiTest(bin, @["client", "--dir", state, "--question", A, "--graphics", "off"])
           .width(100).height(30).spawn()
    name = "test_real_fasthtml_ask_client_answered"
    try:
      sess.waitForText("ALREADY ANSWERED", initDuration(seconds = 10))
      let s = sess.screenContents()
      check s.contains("Recorded Answer")
      check s.contains("Rolling")
      check s.contains("go slow")
      check s.contains("(web)")
      check not s.contains("Send Answer")
      sess.sendControl('f')
      sess.waitForText("the plan for Old rollout", initDuration(seconds = 5))
      sess.sendKey("escape")
      # Wait for the viewer to close: ESC and ^Q in one read are Alt+^Q.
      sess.waitForText("Recorded Answer", initDuration(seconds = 5))
      sess.sendControl('q')
      check sess.waitExit(initDuration(seconds = 5)) == some(0)
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()
    # 3. An unknown id.
    sess = newTuiTest(bin, @["client", "--dir", state, "--question", X, "--graphics", "off"])
           .width(100).height(20).spawn()
    name = "test_real_fasthtml_ask_client_unknown"
    try:
      sess.waitForText("QUESTION NOT FOUND: " & X, initDuration(seconds = 10))
      check sess.screenContents().contains("[q / Ctrl+Q to close]")
      sess.sendControl('q')
      check sess.waitExit(initDuration(seconds = 5)) == some(0)
    except CatchableError as e:
      writeFailureBundle(sess, name, e.msg)
      sess.terminate()
      sess.close()
      raise
    sess.close()
    check app.running
    check currentOf(url).len > 0
