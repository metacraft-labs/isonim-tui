## test_fasthtml_ask_server_close — `AskServer.close` finishes a pending
## accept and leaves the port free.
##
## `close` is synchronous. Callers include test fixtures, the app loop
## after its last `poll`, and (in this suite) a dispatcher callback while
## a handler is in flight. After `close`, `serve` must have left its
## accept loop and the listen socket must be closed.
##
## Everything is real: loopback sockets, the async HTTP server, the core.
##
## falsifying_mutation: in `close`, close the listen socket while the
##   accept is still pending and do not drive the loop — "close while an
##   accept is pending" fails (`serve` is still unfinished).
## falsifying_mutation: drop the `closed` guard — "close twice" raises
##   from the second `http.close`.
## vacuity_guard: "close while an accept is pending" first asserts
##   `serve` is unfinished and a request on the port succeeds.
## negative_control: `close` without `serve` does not raise, and a
##   request after `close` is refused.

import std/[unittest, asyncdispatch, asyncnet, httpclient]
import isonim_tui/fasthtml/ask/[store, core, server]
import ./fasthtml_ask_fixtures

proc newCoreIn(name: string): AskCore =
  let dir = freshDir(name)
  discard addQuestion(dir, "q-001", "Retry budget", createdAt = "2026-12-16T10:00:00Z")
  result = newAskCore(initStore(dir), 15, nil, newFakeClock().fn)
  result.rescan()

proc getCode(port: Port; token = "tok"): int =
  let c = newAsyncHttpClient(maxRedirects = 0)
  defer: c.close()
  let url = "http://127.0.0.1:" & $port.int & "/t/" & token & "/api/state"
  let r = waitFor c.request(url, httpMethod = HttpGet)
  discard waitFor r.body
  r.code.int

proc refused(port: Port): bool =
  try:
    discard getCode(port)
    false
  except CatchableError:
    true

suite "AskServer.close":
  test "close while an accept is pending":
    let core = newCoreIn("close-pending-accept")
    let s = newAskServer(core, "127.0.0.1", 0, "tok")
    let serving = s.serve()
    asyncCheck serving
    check getCode(s.port) == 200
    check not serving.finished
    s.close()
    check serving.finished
    check refused(s.port)

  test "close twice":
    let core = newCoreIn("close-twice")
    let s = newAskServer(core, "127.0.0.1", 0, "tok")
    let serving = s.serve()
    asyncCheck serving
    check getCode(s.port) == 200
    s.close()
    s.close()
    check serving.finished
    check refused(s.port)

  test "close without serve":
    let core = newCoreIn("close-without-serve")
    let s = newAskServer(core, "127.0.0.1", 0, "tok")
    let port = s.port
    s.close()
    s.close()
    check refused(port)
    let s2 = newAskServer(core, "127.0.0.1", port.int, "tok")
    asyncCheck s2.serve()
    check getCode(s2.port) == 200
    s2.close()

  test "close from inside a handler":
    let core = newCoreIn("close-from-handler")
    let s = newAskServer(core, "127.0.0.1", 0, "tok")
    let serving = s.serve()
    asyncCheck serving
    check getCode(s.port) == 200
    # Keep a handler in flight: SSE stays in `serveEvents` until `close`.
    let sock = waitFor asyncnet.dial("127.0.0.1", s.port)
    waitFor sock.send("GET /t/tok/api/events HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                      "Authorization: Bearer tok\r\n\r\n")
    for _ in 0 ..< 10:
      try: poll(10) except ValueError: discard
    check not serving.finished
    var closed = false
    let srv = s
    proc closeFromCallback() {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        srv.close()
        closed = true
    callSoon(closeFromCallback)
    try: poll(50) except ValueError: discard
    check closed
    check serving.finished
    sock.close()
    check refused(s.port)

  test "a new server on the same port afterwards":
    let core = newCoreIn("close-reuse-port")
    let s = newAskServer(core, "127.0.0.1", 0, "tok")
    asyncCheck s.serve()
    check getCode(s.port) == 200
    let port = s.port
    s.close()
    let s2 = newAskServer(core, "127.0.0.1", port.int, "tok-2")
    asyncCheck s2.serve()
    check s2.port.int == port.int
    check getCode(s2.port, token = "tok-2") == 200
    s2.close()
