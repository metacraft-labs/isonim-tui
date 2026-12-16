// test_fasthtml_ask_browser.mjs — the web surface of FastHTML Ask in a real
// browser (docs/fasthtml-ask.md).
//
// Runs the built `fasthtml-ask` binary (`--no-tui`, a 2 s undo window) on a
// temporary state directory and drives headless Chromium over the Chrome
// DevTools Protocol (https://chromedevtools.github.io/devtools-protocol/),
// with Node's built-in WebSocket: no npm packages. Nothing is a stand-in:
// real server, real browser, real files, real hook.
//
//   node tests/browser/test_fasthtml_ask_browser.mjs [path/to/fasthtml-ask]
//
// Environment: FASTHTML_ASK_BIN (default build/fasthtml-ask), CHROMIUM
// (default `chromium` on PATH).
//
// Proves: the shell loads the question in its iframe with the kit; the
// kit's client types every control exactly as the Nim model does (the
// shared fixture tests/fasthtml_fixtures/parity.html); Send holds the
// answer (banner, no file); Undo restores the draft into the page and
// writes nothing; Prev / Next move the shared current question; a second
// Send commits after the window, with question.answered and the hook.
//
// falsifying_mutation: in kit/feedback-client.js make number inputs
//   collect strings — the parity check fails.
// falsifying_mutation: drop the `ah.fasthtml.restore` handler — the draft
//   check after Undo fails.

import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, cpSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, "../..");
const bin = process.argv[2] || process.env.FASTHTML_ASK_BIN || join(repo, "build/fasthtml-ask");
const chromium = process.env.CHROMIUM || "chromium";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// --- the state directory ----------------------------------------------------
const root = mkdtempSync(join(tmpdir(), "fasthtml-ask-browser-"));
const state = join(root, "state");
const marker = join(root, "hook-ran");
function question(id, title, createdAt, html) {
  const dir = join(state, "queue", id);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "request.json"), JSON.stringify({
    id, title, type: "custom_form", created_at: createdAt, asker: "host-a:w1",
    manager: "m", ah_session_id: "s-1", html_entry: "index.html" }));
  writeFileSync(join(dir, "index.html"), html);
}
const parityHtml = readFileSync(join(repo, "tests/fasthtml_fixtures/parity.html"), "utf8");
const parityExpected = JSON.parse(readFileSync(join(repo, "tests/fasthtml_fixtures/parity.expected.json"), "utf8"));
question("q-001", "Every control", "2026-12-16T10:00:00Z", parityHtml);
question("q-002", "Second", "2026-12-16T10:01:00Z",
  "<!doctype html><html><head><link rel=stylesheet href=feedback-kit.css>" +
  "<script src=feedback-client.js></script></head><body><h1>Second</h1>" +
  "<button data-ah-submit>Send</button></body></html>");

// --- processes --------------------------------------------------------------
const children = [];
function cleanup() {
  for (const c of children) { try { c.kill("SIGTERM"); } catch {} }
}
process.on("exit", cleanup);

function firstLine(stream, pattern, timeoutMs) {
  return new Promise((resolveP, reject) => {
    let buf = "";
    const timer = setTimeout(() => reject(new Error("timed out waiting for " + pattern + "; got: " + buf)), timeoutMs);
    stream.on("data", (d) => {
      buf += d.toString();
      const m = buf.match(pattern);
      if (m) { clearTimeout(timer); resolveP(m[1] || m[0]); }
    });
  });
}

const app = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state,
  "--undo-window-secs", "2", "--on-answer-cmd", `printf '%s' > ${JSON.stringify(marker)}`],
  { stdio: ["ignore", "pipe", "inherit"] });
children.push(app);
const url = await firstLine(app.stdout, /(http:\/\/\S+)/, 10000);

const profile = join(root, "profile");
// The browser only loads this test's own local pages. Its sandbox needs
// user namespaces, which CI containers and sandboxed shells often lack, so
// it is off unless FASTHTML_ASK_BROWSER_SANDBOX=1.
const sandboxArgs = process.env.FASTHTML_ASK_BROWSER_SANDBOX === "1" ? [] : ["--no-sandbox"];
const browser = spawn(chromium, [...sandboxArgs, "--headless=new", "--remote-debugging-port=0", "--no-first-run",
  "--no-default-browser-check", `--user-data-dir=${profile}`, "--disable-gpu", "about:blank"],
  { stdio: ["ignore", "ignore", "pipe"] });
children.push(browser);
const wsUrl = await firstLine(browser.stderr, /DevTools listening on (ws:\/\/\S+)/, 20000);

// --- a minimal CDP client ---------------------------------------------------
const ws = new WebSocket(wsUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
let nextId = 1;
const pending = new Map();
ws.onmessage = (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) {
    const { resolveP, reject } = pending.get(m.id);
    pending.delete(m.id);
    m.error ? reject(new Error(JSON.stringify(m.error))) : resolveP(m.result);
  }
};
function send(method, params = {}, sessionId) {
  const id = nextId++;
  ws.send(JSON.stringify({ id, method, params, sessionId }));
  return new Promise((resolveP, reject) => pending.set(id, { resolveP, reject }));
}
const { targetId } = await send("Target.createTarget", { url: "about:blank" });
const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true });
await send("Page.enable", {}, sessionId);
await send("Runtime.enable", {}, sessionId);

async function evaluate(expr) {
  const r = await send("Runtime.evaluate", { expression: expr, returnByValue: true, awaitPromise: true }, sessionId);
  if (r.exceptionDetails) throw new Error("evaluate failed: " + expr + "\n" + JSON.stringify(r.exceptionDetails));
  return r.result.value;
}
async function waitFor(expr, what, timeoutMs = 8000) {
  const stop = Date.now() + timeoutMs;
  let last;
  while (Date.now() < stop) {
    try { last = await evaluate(expr); if (last) return last; } catch (e) { last = e.message; }
    await sleep(50);
  }
  throw new Error("timed out: " + what + " (last: " + JSON.stringify(last) + ")");
}
const F = "document.getElementById('frame').contentWindow";
const FD = "document.getElementById('frame').contentDocument";

// --- the scenario -----------------------------------------------------------
let passed = 0;
function ok(name) { passed++; console.log("  [OK] " + name); }
console.log("[Suite] FastHTML Ask: the web surface in a browser");

try {
  await send("Page.navigate", { url }, sessionId);
  await waitFor(`document.getElementById('title') && document.getElementById('title').textContent === 'Every control'`, "shell title");
  await waitFor(`${FD} && ${FD}.querySelector('[name=budget]') && ${F}.AhFeedback`, "question page with the kit");
  const bg = await evaluate(`getComputedStyle(${FD}.querySelector('button[data-ah-submit]')).backgroundColor`);
  assert.notEqual(bg, "rgba(0, 0, 0, 0)");               // the kit's stylesheet applied
  ok("the shell shows the question in its iframe with the kit");

  const collected = await evaluate(`${F}.AhFeedback.collect(${FD}.querySelector('[data-ah-submit]'))`);
  assert.deepEqual(collected, parityExpected);
  ok("feedback-client.js types every control as the Nim model does");

  // Edit and Send.
  await evaluate(`(() => { const d = ${FD}; d.querySelector('[name=budget]').value = '11';
    d.querySelector('[name=alert]').checked = false; d.querySelector('[data-ah-submit]').click(); return true; })()`);
  await waitFor(`document.getElementById('banner').classList.contains('on')`, "undo banner");
  const bannerText = await evaluate(`document.getElementById('banner-text').textContent`);
  assert.match(bannerText, /Sending “Every control” in [12] s/);
  assert.equal(existsSync(join(state, "answers", "q-001.json")), false);
  await waitFor(`document.getElementById('title').textContent === 'Second'`, "moved on to the next question");
  ok("Send holds the answer and moves on; nothing is written");

  // Undo: back on q-001 with the draft restored in the page.
  await evaluate(`document.getElementById('undo').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'Every control' && !document.getElementById('banner').classList.contains('on')`, "undo");
  await waitFor(`${FD}.querySelector('[name=budget]') && ${FD}.querySelector('[name=budget]').value === '11' && ${FD}.querySelector('[name=alert]').checked === false`,
                "draft restored into the page");
  await sleep(2600);
  assert.equal(existsSync(join(state, "answers", "q-001.json")), false);
  assert.equal(existsSync(join(state, "events.jsonl")), false);
  ok("Undo restores the draft and writes nothing");

  // Prev / Next.
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'Second'`, "Next");
  await evaluate(`document.getElementById('prev').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'Every control'`, "Prev");
  ok("Prev and Next move the shared current question");

  // Send again and let it expire.
  await waitFor(`${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "page reloaded");
  await evaluate(`(() => { const d = ${FD}; d.querySelector('[name=budget]').value = '12';
    d.querySelector('[data-ah-submit]').click(); return true; })()`);
  await waitFor(`document.getElementById('banner').classList.contains('on')`, "banner again");
  const stop = Date.now() + 8000;
  while (!existsSync(marker) && Date.now() < stop) await sleep(100);
  const answer = JSON.parse(readFileSync(join(state, "answers", "q-001.json"), "utf8"));
  assert.equal(answer.surface, "web");
  assert.equal(answer.response.budget, 12);
  assert.equal(answer.response.alert, false);   // the restored draft survived Next/Prev
  const events = readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.ok(events.some((e) => e.event === "question.answered" && e.id === "q-001"));
  assert.equal(readFileSync(marker, "utf8"), "q-001");
  await waitFor(`!document.getElementById('banner').classList.contains('on') && document.getElementById('pos').textContent.endsWith('/1')`,
                "the shell drops the answered question");
  ok("after the window the answer is written, logged and the hook runs");

  console.log(`${passed} passed`);
} catch (e) {
  console.error("  [FAILED] " + (e && e.stack || e));
  process.exitCode = 1;
} finally {
  try { ws.close(); } catch {}
  cleanup();
  try { rmSync(root, { recursive: true, force: true }); } catch {}
}
