## test_fasthtml_ask_handoff — FHA-M8: a stable URL across restarts and the
## port handoff (docs/fasthtml-ask.md, "Restarting"; spec §2, §9).
##
## Real files with real modes, real loopback sockets, a real second
## listener holding the port (a raw socket closed by another thread). No
## stand-ins.
##
## falsifying_mutation: make `chooseToken` mint a fresh token on every call
##   (ignore `.web-token`) — "the token is kept in .web-token" and "two starts
##   serve the same URL" fail.
## falsifying_mutation: drop the EADDRINUSE retry in `newAskServer` — "a
##   held port is taken over once it is released" fails with OSError.
## falsifying_mutation: in `removeUrlFile`, skip the inode comparison — "a
##   successor's url file is left alone" fails.
## vacuity_guard: the retry case asserts the port is really held (a bind
##   without the retry window fails) and that the successful bind waited for
##   the release.
## negative_control: `--ephemeral-token` and `--no-token` leave the token
##   file exactly as it was.

import std/[unittest, asyncdispatch, httpclient, os, strutils, times, posix, nativesockets, json]
import isonim_tui/fasthtml/ask/[store, core, server, handoff]
import ./fasthtml_ask_fixtures

proc mode(path: string): int =
  var st: Stat
  doAssert stat(path.cstring, st) == 0
  int(st.st_mode) and 0o777

proc isHexToken(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc newCoreIn(dir: string): AskCore =
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  result = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
  result.rescan()

proc getCode(url: string): int =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let r = waitFor c.request(url, httpMethod = HttpGet)
  discard waitFor r.body
  r.code.int

proc holdPort(): (SocketHandle, int) =
  ## A plain listening socket on a free loopback port (no SO_REUSEPORT).
  let fd = posix.socket(posix.AF_INET, posix.SOCK_STREAM, 0)
  doAssert fd != osInvalidSocket
  var a: Sockaddr_in
  a.sin_family = typeof(a.sin_family)(posix.AF_INET)
  a.sin_port = 0
  a.sin_addr.s_addr = posix.htonl(0x7f000001'u32)
  doAssert posix.bindSocket(fd, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0
  doAssert posix.listen(fd, 8) == 0
  var got: Sockaddr_in
  var len = SockLen(sizeof(got))
  doAssert posix.getsockname(fd, cast[ptr SockAddr](addr got), addr len) == 0
  (fd, int(posix.ntohs(got.sin_port)))

proc releaseLater(fd: SocketHandle) {.thread.} =
  sleep(400)
  fd.close()

suite "FHA-M8: the URL token across restarts":
  test "the token is kept in .web-token (0600) and reused":
    let dir = freshDir("token-keep")
    let t1 = chooseToken(dir)
    check isHexToken(t1)
    let path = dir / ".web-token"
    check fileExists(path)
    check mode(path) == 0o600
    check readFile(path).strip == t1
    check chooseToken(dir) == t1
    check chooseToken(dir) == t1

  test "a malformed token file is replaced; loose permissions are reset":
    let dir = freshDir("token-bad")
    writeFile(dir / ".web-token", "not-a-token\n")
    let t = chooseToken(dir)
    check isHexToken(t)
    check readFile(dir / ".web-token").strip == t
    setFilePermissions(dir / ".web-token", {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check mode(dir / ".web-token") == 0o644
    check chooseToken(dir) == t
    check mode(dir / ".web-token") == 0o600

  test "--ephemeral-token rotates and --no-token uses none, the file untouched":
    let dir = freshDir("token-ephemeral")
    let kept = chooseToken(dir)
    let before = readFile(dir / ".web-token")
    let e1 = chooseToken(dir, ephemeral = true)
    let e2 = chooseToken(dir, ephemeral = true)
    check isHexToken(e1) and isHexToken(e2)
    check e1 != kept and e2 != kept and e1 != e2
    check chooseToken(dir, noToken = true) == ""
    check readFile(dir / ".web-token") == before
    let fresh = freshDir("token-none")
    check chooseToken(fresh, noToken = true) == ""
    check chooseToken(fresh, ephemeral = true).len == 32
    check not fileExists(fresh / ".web-token")

  test "two starts on one directory and port serve the same URL":
    let dir = freshDir("token-restart")
    let core = newCoreIn(dir)
    let s1 = newAskServer(core, "127.0.0.1", 0, chooseToken(dir))
    asyncCheck s1.serve()
    let url1 = s1.baseUrl
    check getCode(url1 & "api/state") == 200
    let port = s1.port.int
    s1.close()
    for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)
    let s2 = newAskServer(core, "127.0.0.1", port, chooseToken(dir), bindRetrySecs = 3)
    asyncCheck s2.serve()
    check s2.baseUrl == url1
    check getCode(url1 & "api/state") == 200      # the old tab's URL works again
    s2.close()
    for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

suite "FHA-M8: the url file":
  test "written 0600 with the served URL, removed on stop":
    let dir = freshDir("url-file")
    let f = writeUrlFile(dir, "http://h:1/t/abc/")
    check readFile(dir / "url") == "http://h:1/t/abc/\n"
    check mode(dir / "url") == 0o600
    removeUrlFile(f)
    check not fileExists(dir / "url")

  test "a successor's url file is left alone":
    let dir = freshDir("url-successor")
    let old = writeUrlFile(dir, "http://h:1/t/abc/")
    let successor = writeUrlFile(dir, "http://h:1/t/abc/")   # same URL, its own file
    removeUrlFile(old)
    check fileExists(dir / "url")
    check readFile(dir / "url") == "http://h:1/t/abc/\n"
    removeUrlFile(successor)
    check not fileExists(dir / "url")

suite "FHA-M8: the port handoff":
  test "a held port is taken over once it is released":
    let dir = freshDir("handoff")
    let core = newCoreIn(dir)
    let (fd, port) = holdPort()
    # Vacuity: the port is really held.
    expect OSError:
      discard newAskServer(core, "127.0.0.1", port, "tok", bindRetrySecs = 0)
    var th: Thread[SocketHandle]
    let t0 = epochTime()
    createThread(th, releaseLater, fd)
    let s = newAskServer(core, "127.0.0.1", port, chooseToken(dir), bindRetrySecs = 3)
    let waited = epochTime() - t0
    joinThread(th)
    check s.port.int == port
    check waited >= 0.3                       # it waited for the release
    check waited < 3.0
    asyncCheck s.serve()
    check getCode(s.baseUrl & "api/state") == 200
    s.close()
    for _ in 0 ..< 5: (try: poll(10) except ValueError: discard)

  test "a port that stays held fails after the window":
    let dir = freshDir("handoff-fail")
    let core = newCoreIn(dir)
    let (fd, port) = holdPort()
    let t0 = epochTime()
    expect OSError:
      discard newAskServer(core, "127.0.0.1", port, "tok", bindRetrySecs = 0.5)
    check epochTime() - t0 >= 0.4
    fd.close()
