## Shared fixtures for the FastHTML Ask tests: a fresh state directory per
## test with synthetic questions, and a controllable clock.
##
## Everything is real — the filesystem, the HTML files, the hook command —
## except time: `FakeClock` stands in for the monotonic clock so a test can
## step through a 15-second undo window without sleeping. That is the only
## stand-in, and it is justified by determinism, not by cost.

import std/[json, os, times, strutils]

type FakeClock* = ref object
  now*: float

proc newFakeClock*(): FakeClock = FakeClock(now: 1000.0)
proc advance*(c: FakeClock; secs: float) = c.now += secs
proc fn*(c: FakeClock): proc(): float {.closure.} =
  (proc(): float = c.now)

proc freshDir*(name: string): string =
  ## An empty directory under the system temp dir, unique to this process.
  result = getTempDir() / ("fasthtml-ask-test-" & $getCurrentProcessId()) / name
  removeDir(result)
  createDir(result)

const SampleForm* = """<!doctype html>
<html><head><meta charset="utf-8"><title>Retry budget</title>
<link rel="stylesheet" href="feedback-kit.css">
<script src="feedback-client.js"></script></head>
<body>
<h1>Retry budget</h1>
<p>The <strong>importer</strong> retries failed uploads. How many retries should it allow?</p>
<form class="ah-stack">
  <label for="budget">Retries</label>
  <input id="budget" type="number" name="budget" value="3" data-ah-required>
  <label><input type="checkbox" name="alert" checked> Alert after the last retry</label>
  <label for="why">Why</label>
  <textarea id="why" name="why"></textarea>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
"""

proc addQuestion*(stateDir, id, title: string; html = SampleForm;
                  qtype = "custom_form"; createdAt = "";
                  extra: JsonNode = nil): string =
  ## Write `queue/<id>/` with a request.json and (when `html` is not
  ## empty) an index.html. Returns the question directory.
  let dir = stateDir / "queue" / id
  createDir(dir)
  var req = %*{"id": id, "title": title, "type": qtype,
               "created_at": (if createdAt.len > 0: createdAt
                              else: now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")),
               "asker": "host-a:window-1", "manager": "manager-x",
               "ah_session_id": "session-123", "html_entry": "index.html"}
  if extra != nil:
    for k, v in extra: req[k] = v
  writeFile(dir / "request.json", $req)
  if html.len > 0:
    writeFile(dir / "index.html", html)
  dir

proc readEvents*(stateDir: string): seq[JsonNode] =
  let p = stateDir / "events.jsonl"
  if not fileExists(p): return
  for line in readFile(p).splitLines():
    if line.strip.len > 0: result.add parseJson(line)

proc eventsNamed*(stateDir, name: string): seq[JsonNode] =
  for e in readEvents(stateDir):
    if e["event"].getStr == name: result.add e
