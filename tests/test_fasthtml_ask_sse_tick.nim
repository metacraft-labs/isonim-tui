## test_fasthtml_ask_sse_tick — the event stream sends the whole state only
## when it changed (docs/fasthtml-ask.md, "Live updates"; spec §5.2).
##
## 2026-12-18, a real queue: with 624 questions pending `api/state` was 425 KB, and
## during a 15 s Undo countdown the server pushed all of it every second to
## every open tab (40 MB a socket, 555 MB resident). The countdown now goes
## out as `event: tick` (the version, the held sends and the pending count)
## and an idle stream as `event: ping`.
##
## One process: the core and the server on this test's asyncdispatch loop,
## a raw socket reading `GET api/events` as a browser would; 300 real
## question directories make the state large. `pump(now)` is driven with
## explicit times (the server's own parameter), the core's clock is the
## `FakeClock` stand-in.
##
## falsifying_mutation: in `server.pump`, send `stateEvent` for the
##   countdown again (the old `or (held and 1 s)` condition) — "the
##   countdown is ticks under 1 KB, never the whole state" fails.
## falsifying_mutation: in `server.tickEvent`, leave `held` out — "each tick
##   carries the held send, counting down" fails.
## vacuity_guard: the state is first checked to be over 60 KB and to be
##   what the stream sent on connect and after the Send, so small ticks are
##   not small by accident; at least ten ticks are read.
## negative_control: a change during the countdown (a message) still sends
##   the whole state at once.

import std/[unittest, asyncdispatch, asyncnet, json, os, strutils]
import isonim_tui/fasthtml/ask/[store, core, server]
import ./fasthtml_ask_fixtures

type Event = object
  name: string
  data: string
  size: int

proc parseEvents(buf: var string): seq[Event] =
  ## Complete events at the front of `buf` (removed from it).
  while true:
    let e = buf.find("\n\n")
    if e < 0: break
    let raw = buf[0 ..< e]
    buf = buf[e + 2 .. ^1]
    var ev = Event(size: raw.len + 2)
    for line in raw.splitLines:
      if line.startsWith("event: "): ev.name = line[7 .. ^1]
      elif line.startsWith("data: "): ev.data.add line[6 .. ^1]
      elif line.startsWith(":"): ev.name = "comment"
    result.add ev

suite "the event stream: the whole state only when it changed":
  test "the countdown is ticks under 1 KB, never the whole state; a change is the state":
    let dir = freshDir("sse-tick")
    for i in 0 ..< 300:
      discard addQuestion(dir, "q-" & align($i, 4, '0'),
                          "A question with a rather long title so the state is large, number " & $i,
                          createdAt = "2026-12-18T05:00:00Z")
    let clock = newFakeClock()
    let core = newAskCore(initStore(dir), 15, nil, clock.fn)
    core.rescan()
    let srv = newAskServer(core, "127.0.0.1", 0, "")
    asyncCheck srv.serve()
    defer: srv.close()
    let sock = newAsyncSocket(buffered = false)   # recv returns what has arrived
    waitFor sock.connect("127.0.0.1", srv.port)
    waitFor sock.send("GET /api/events HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n")
    var buf = ""
    var reading = sock.recv(1 shl 20)
    proc drain(rounds = 20): seq[Event] =
      for _ in 0 ..< rounds:
        try: poll(5) except ValueError: discard
        while reading.finished:
          let got = reading.read
          if got.len == 0: break
          buf.add got
          reading = sock.recv(1 shl 20)
      let h = buf.find("\r\n\r\n")
      if h >= 0 and buf.startsWith("HTTP/"): buf = buf[h + 4 .. ^1]
      parseEvents(buf)
    let first = drain(100)
    check first.len >= 1
    check first[0].name == "state"
    let stateSize = first[0].size
    check stateSize > 60_000                         # vacuity guard: the state is big
    # A Send: held for 15 s; the change goes out as the whole state.
    check core.submit("q-0007", %*{"budget": 4}, "", sfWeb).status == ssHeld
    var t = 5000.0
    srv.pump(t)
    let held = drain()
    check held.len == 1 and held[0].name == "state"
    check parseJson(held[0].data)["held"].len == 1
    # The countdown: one tick a second, each tiny and counting down.
    var ticks: seq[Event] = @[]
    var states = 0
    for i in 1 .. 12:
      t += 1.05
      clock.advance(1.05)
      srv.pump(t)
      for e in drain():
        if e.name == "tick": ticks.add e
        elif e.name == "state": inc states
    check states == 0
    check ticks.len >= 10
    var last = high(int)
    for e in ticks:
      check e.size < 1024
      let j = parseJson(e.data)
      check j["version"].getInt == core.version
      check j["held"].len == 1
      check j["held"][0]["id"].getStr == "q-0007"
      let rem = j["held"][0]["remaining_ms"].getInt
      check rem < last
      last = rem
      check j["pending"].getInt == 299
    # Negative control: a change during the countdown is the whole state.
    check core.comment("q-0010", "a note", sfWeb).ok
    t += 0.2
    srv.pump(t)
    let changed = drain()
    check changed.len == 1 and changed[0].name == "state"
    check changed[0].size > 60_000
    # Nothing held, nothing changed: a small ping every 15 s.
    discard core.undo("q-0007", selectInCore = false)
    t += 0.2
    srv.pump(t)
    discard drain()
    t += 16
    srv.pump(t)
    let idle = drain()
    check idle.len == 1 and idle[0].name == "ping"
    check idle[0].size < 100
    sock.close()
