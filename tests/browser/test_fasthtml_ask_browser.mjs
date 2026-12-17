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
// answer (a compact `Undo (Ns)` chip beside the pending count, no file);
// Undo restores the draft into the page and writes nothing; Prev / Next
// move the shared current question; a second Send commits after the
// window, with question.answered and the hook. FHA-M4: the Referenced
// Files drawer opens from its toggle and from an inline `a.ah-file-ref`
// link, scrolls to and highlights `#L12-L15`, colours a diff, and the
// form's draft and the frame's page survive all of it. FHA-M5: Send
// message appends to the thread without answering, an agent's reply shows
// live, and editing index.html + bumping `revision` on disk reloads the
// question in place keeping what was typed and taking the new defaults.
//
// falsifying_mutation: in kit/feedback-client.js make number inputs
//   collect strings — the parity check fails.
// falsifying_mutation: drop the `ah.fasthtml.restore` handler — the draft
//   check after Undo fails.
// falsifying_mutation: drop the `a.ah-file-ref` click handler from
//   feedback-client.js and the shell's same-origin fallback
//   (`hookFrameLinks`) — the inline-link check fails (the frame navigates
//   to the text file). Either one alone still opens the drawer: they are
//   two paths on purpose (the fallback covers pages without the kit).
// falsifying_mutation: in shell.html, ignore a changed `page_key` — the
//   in-place reload check times out.
//
// FHA-M8 (a second app on a fixed port): the connection pill; two held
// sends shown as `Undo (Ns · +1)`; a blocked required field reported in the
// shell and scrolled into view; the server killed — the disconnect banner
// (with the launcher's --reconnect-hint) and a VISIBLE error when Send is
// pressed; the server restarted on the same directory and port — the same
// URL (the token kept in .web-token), the banner gone and the state
// resynchronised without reloading the tab.
// falsifying_mutation: in shell.html drop the rejection handler of send()'s
//   api() call (the 18:46 behaviour) — "Send while disconnected shows an
//   error" times out.
// falsifying_mutation: in shell.html keep ignoring states whose version is
//   lower than the last one seen — "the restarted server's state is shown"
//   times out (a restarted core counts its version from 0 again).
// falsifying_mutation: make the app mint a fresh token per start — the
//   restarted app's URL differs and the banner never clears.
//
// FHA-M9 (a third app with --on-priority-cmd): a boosted question arriving
// is ranked first without replacing the one on screen; Next goes to it
// before the older normal one, with the +boost pill and its reason; Prev
// after a Send lands on the held question; the top-bar selector and the
// key 4 set the session's priority, keeping the question on screen, and a
// digit typed in the comment box stays text.
// falsifying_mutation: in shell.html make go() select the neighbour in the
//   list instead of POSTing api/next — "Next prefers the boosted question"
//   times out (it shows "Normal two").
// falsifying_mutation: in shell.html drop the IFRAME/INPUT/TEXTAREA guard
//   of the 1–4 keys — the comment-box digit changes the priority.

import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, cpSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { createServer } from "node:net";
import { statSync } from "node:fs";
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
function question(id, title, createdAt, html, extra = {}) {
  const dir = join(state, "queue", id);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "request.json"), JSON.stringify({
    id, title, type: "custom_form", created_at: createdAt, asker: "host-a:w1",
    manager: "m", ah_session_id: "s-1", html_entry: "index.html", ...extra }));
  writeFileSync(join(dir, "index.html"), html);
}
const parityHtml = readFileSync(join(repo, "tests/fasthtml_fixtures/parity.html"), "utf8");
const parityExpected = JSON.parse(readFileSync(join(repo, "tests/fasthtml_fixtures/parity.expected.json"), "utf8"));
question("q-001", "Every control", "2026-12-16T10:00:00Z", parityHtml);
question("q-002", "Second", "2026-12-16T10:01:00Z",
  "<!doctype html><html><head><link rel=stylesheet href=feedback-kit.css>" +
  "<script src=feedback-client.js></script></head><body><h1>Second</h1>" +
  "<button data-ah-submit>Send</button></body></html>");

// FHA-M4: a question with referenced files (synthetic).
const kitHead = "<!doctype html><html><head><meta charset=utf-8><link rel=stylesheet href=feedback-kit.css>" +
  "<script src=feedback-client.js></script></head><body>";
question("q-003", "With files", "2026-12-16T10:02:00Z", kitHead +
  "<h1>With files</h1><p>See <a class=\"ah-file-ref\" href=\"files/f-01-retry-md#L12-L15\">retry.md</a> " +
  "and <a class=\"ah-file-ref\" href=\"files/f-02-patch\">the patch</a>.</p>" +
  "<form class=ah-stack><label for=note>Note</label><input id=note type=text name=note value=''>" +
  "<label><input type=checkbox name=ok> OK</label>" +
  "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>",
  { referenced_files: [
    { id: "f-01-retry-md", label: "docs/retry.md", origin: "host-x:~/repo/docs/retry.md", rev: "abc1234",
      lines: [12, 15], kind: "file", src: "files/f-01-retry-md", size: 1000, truncated: false },
    { id: "f-02-patch", label: "retry.patch", origin: "host-x:~/repo", kind: "diff",
      src: "files/f-02-patch", size: 120, truncated: false }] });
mkdirSync(join(state, "queue", "q-003", "files"));
writeFileSync(join(state, "queue", "q-003", "files", "f-01-retry-md"),
  Array.from({ length: 200 }, (_, i) => "retry line " + (i + 1)).join("\n") + "\n");
writeFileSync(join(state, "queue", "q-003", "files", "f-02-patch"),
  "--- a/retry.md\n+++ b/retry.md\n@@ -10,2 +10,2 @@\n context\n-old budget 3\n+new budget 5\n");

// FHA-M5: a question to message about and to edit in place.
const cachePage = (version, policyDefault, extra) => kitHead +
  "<h1>Cache</h1><p id=version>Version " + version + "</p><form class=ah-stack>" +
  "<label for=size>Size</label><input id=size type=number name=size value=64>" +
  "<label for=policy>Policy</label><select id=policy name=policy>" +
  "<option value=lru" + (policyDefault === "lru" ? " selected" : "") + ">LRU</option>" +
  "<option value=lfu" + (policyDefault === "lfu" ? " selected" : "") + ">LFU</option></select>" +
  extra + "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>";
question("q-004", "Cache", "2026-12-16T10:03:00Z", cachePage("one", "lru", ""));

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
  await waitFor(`!document.getElementById('undo').hidden`, "the Undo chip");
  const chip = await evaluate(`(() => { const u = document.getElementById('undo'), p = document.getElementById('pending'),
      bar = document.getElementById('bar').getBoundingClientRect(), ur = u.getBoundingClientRect(),
      pr = p.getBoundingClientRect();
    return { text: u.textContent, title: u.title, parent: u.parentElement.id,
             prev: u.previousElementSibling && u.previousElementSibling.id,
             rightOfPending: ur.left >= pr.right, inRightHalf: ur.left > bar.left + bar.width / 2,
             sameRow: Math.abs((ur.top + ur.bottom) / 2 - (pr.top + pr.bottom) / 2) < 8,
             chipHeight: ur.height, prevHeight: document.getElementById('prev').getBoundingClientRect().height,
             banner: !!document.getElementById('banner') }; })()`);
  assert.match(chip.text, /^Undo \([12]s\)$/);
  assert.match(chip.title, /Sending “Every control” in [12] s/);
  assert.equal(chip.parent, "right");                    // the top bar's right cluster
  assert.equal(chip.prev, "pending");                    // right beside "N pending"
  assert.ok(chip.rightOfPending && chip.inRightHalf && chip.sameRow, JSON.stringify(chip));
  assert.ok(chip.chipHeight < chip.prevHeight, "the chip is smaller than a regular button");
  assert.equal(chip.banner, false);                      // no heavy banner any more
  assert.equal(existsSync(join(state, "answers", "q-001.json")), false);
  await waitFor(`document.getElementById('title').textContent === 'Second'`, "moved on to the next question");
  ok("Send holds the answer behind a compact Undo chip beside the pending count; nothing is written");

  // Undo: back on q-001 with the draft restored in the page.
  await evaluate(`document.getElementById('undo').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'Every control' && document.getElementById('undo').hidden`, "undo");
  await waitFor(`${FD}.querySelector('[name=budget]') && ${FD}.querySelector('[name=budget]').value === '11' && ${FD}.querySelector('[name=alert]').checked === false`,
                "draft restored into the page");
  await sleep(2600);
  assert.equal(existsSync(join(state, "answers", "q-001.json")), false);
  assert.equal(existsSync(join(state, "events.jsonl")), false);
  ok("Undo restores the draft and writes nothing");

  // Prev / Next. Second was already seen in this sweep (the move after the
  // Send showed it), so Next goes on to the next unseen question (FHA-M9);
  // Prev walks back to the question visited before.
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'With files'`, "Next");
  await evaluate(`document.getElementById('prev').click(), true`);
  await waitFor(`document.getElementById('title').textContent === 'Every control'`, "Prev");
  ok("Prev and Next move the shared current question");

  // Send again and let it expire.
  await waitFor(`${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "page reloaded");
  await evaluate(`(() => { const d = ${FD}; d.querySelector('[name=budget]').value = '12';
    d.querySelector('[data-ah-submit]').click(); return true; })()`);
  await waitFor(`!document.getElementById('undo').hidden`, "Undo chip again");
  const stop = Date.now() + 8000;
  while (!existsSync(marker) && Date.now() < stop) await sleep(100);
  const answer = JSON.parse(readFileSync(join(state, "answers", "q-001.json"), "utf8"));
  assert.equal(answer.surface, "web");
  assert.equal(answer.response.budget, 12);
  assert.equal(answer.response.alert, false);   // the restored draft survived Next/Prev
  const events = readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.ok(events.some((e) => e.event === "question.answered" && e.id === "q-001"));
  assert.equal(readFileSync(marker, "utf8"), "q-001");
  await waitFor(`document.getElementById('undo').hidden && document.getElementById('pos').textContent.endsWith('/3')`,
                "the shell drops the answered question");
  ok("after the window the answer is written, logged and the hook runs");

  // --- FHA-M4: the Referenced Files drawer -------------------------------
  const select = (id) => evaluate(`fetch('api/select', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: ${JSON.stringify(id)} }) }).then(r => r.status)`);
  assert.equal(await select("q-003"), 200);
  await waitFor(`document.getElementById('title').textContent === 'With files' && ${FD} && ${FD}.querySelector('[name=note]') && ${F}.AhFeedback`,
                "the question with files");
  assert.equal(await evaluate(`document.getElementById('files-toggle').hidden`), false);
  assert.equal(await evaluate(`document.getElementById('files-toggle').textContent`), "Files (2)");
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`), false);
  // A draft in the form, then the inline link.
  await evaluate(`(() => { const d = ${FD}; d.querySelector('[name=note]').value = 'draft-typed';
    d.querySelector('[name=ok]').checked = true; window.__shellMarker = 1; return true; })()`);
  await evaluate(`${FD}.querySelector('a.ah-file-ref[href*="#L"]').click(), true`);
  await waitFor(`document.getElementById('files').classList.contains('on') && document.querySelector('#file-view #L15')`,
                "the drawer opened at the linked file");
  const hl = await evaluate(`(() => {
    const rows = Array.from(document.querySelectorAll('#file-view .ln.hl')).map(r => r.id);
    const view = document.getElementById('file-view').getBoundingClientRect();
    const r12 = document.getElementById('L12').getBoundingClientRect();
    return { rows, visible: r12.top >= view.top && r12.bottom <= view.bottom,
             scrolled: document.getElementById('file-view').scrollTop > 0,
             no: document.querySelector('#L12 .no').textContent, tx: document.querySelector('#L12 .tx').textContent,
             meta: document.getElementById('file-meta').textContent,
             sel: document.querySelector('#file-list button.sel').getAttribute('data-src') }; })()`);
  assert.deepEqual(hl.rows, ["L12", "L13", "L14", "L15"]);
  assert.ok(hl.visible, "line 12 is scrolled into view");
  assert.equal(hl.no, "12");
  assert.equal(hl.tx, "retry line 12");
  assert.match(hl.meta, /docs\/retry\.md.*host-x:~\/repo\/docs\/retry\.md · @ abc1234 · lines 12–15/);
  assert.equal(hl.sel, "files/f-01-retry-md");
  const kept = await evaluate(`({ note: ${FD}.querySelector('[name=note]').value, ok: ${FD}.querySelector('[name=ok]').checked,
    path: ${F}.location.pathname, marker: window.__shellMarker })`);
  assert.deepEqual(kept, { note: "draft-typed", ok: true, path: kept.path, marker: 1 });
  assert.match(kept.path, /\/q\/q-003\/$/);            // the frame never navigated away
  ok("an inline a.ah-file-ref opens the drawer at #L12-L15, highlighted and in view; the draft is kept");

  await evaluate(`document.querySelector('#file-list button[data-src="files/f-02-patch"]').click(), true`);
  await waitFor(`document.querySelector('#file-view .ln.add')`, "the diff");
  const diff = await evaluate(`(() => { const t = (sel) => Array.from(document.querySelectorAll('#file-view ' + sel)).map(r => r.querySelector('.tx').textContent);
    const plain = getComputedStyle(document.querySelector('#file-view .ln:not(.add):not(.del):not(.hunk):not(.meta) .tx')).color;
    return { add: t('.ln.add'), del: t('.ln.del'), hunk: t('.ln.hunk'), meta: t('.ln.meta'),
             addColor: getComputedStyle(document.querySelector('#file-view .ln.add .tx')).color,
             delColor: getComputedStyle(document.querySelector('#file-view .ln.del .tx')).color, plain }; })()`);
  assert.deepEqual(diff.add, ["+new budget 5"]);
  assert.deepEqual(diff.del, ["-old budget 3"]);
  assert.deepEqual(diff.hunk, ["@@ -10,2 +10,2 @@"]);
  assert.deepEqual(diff.meta, ["--- a/retry.md", "+++ b/retry.md"]);
  assert.notEqual(diff.addColor, diff.plain);
  assert.notEqual(diff.delColor, diff.plain);
  assert.notEqual(diff.addColor, diff.delColor);
  // The drawer collapses and opens again from its toggle.
  await evaluate(`document.getElementById('files-toggle').click(), true`);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`), false);
  await evaluate(`document.getElementById('files-toggle').click(), true`);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`), true);
  assert.equal(await evaluate(`${FD}.querySelector('[name=note]').value`), "draft-typed");
  ok("the drawer lists the files, colours a diff and collapses, the draft untouched");

  // --- FHA-M5: messages and in-place edits --------------------------------
  assert.equal(await select("q-004"), 200);
  await waitFor(`document.getElementById('title').textContent === 'Cache' && ${FD} && ${FD}.querySelector('[name=size]') && ${F}.AhFeedback`,
                "the cache question");
  assert.equal(await evaluate(`document.getElementById('files-toggle').hidden`), true);   // no files: no toggle
  await evaluate(`(() => { ${FD}.querySelector('[name=size]').value = '99';
    document.getElementById('comment').value = 'Is 99 MiB too much?';
    document.getElementById('send-message').click(); return true; })()`);
  await waitFor(`document.querySelector('#thread.on .msg.operator .text') &&
                 document.querySelector('#thread .msg.operator .text').textContent === 'Is 99 MiB too much?'`, "the message in the thread");
  const c4 = readFileSync(join(state, "queue", "q-004", "comments.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(c4.length, 1);
  assert.equal(c4[0].text, "Is 99 MiB too much?");
  assert.equal(c4[0].surface, "web");
  assert.equal(existsSync(join(state, "answers", "q-004.json")), false);
  assert.equal(await evaluate(`document.getElementById('comment').value`), "");
  assert.equal(await evaluate(`document.getElementById('undo').hidden`), true);          // no undo window
  assert.equal(await evaluate(`${FD}.querySelector('[name=size]').value`), "99");
  const evs = readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.ok(evs.some((e) => e.event === "question.commented" && e.id === "q-004"));
  assert.ok(!evs.some((e) => e.event === "question.answered" && e.id === "q-004"));
  // The asker replies on disk; the thread shows it live.
  writeFileSync(join(state, "queue", "q-004", "comments.jsonl"),
    readFileSync(join(state, "queue", "q-004", "comments.jsonl"), "utf8") +
    JSON.stringify({ id: "c-agent-1", ts: "2026-12-16T11:00:00.000Z", author: "agent", text: "No, it fits." }) + "\n");
  await waitFor(`document.querySelector('#thread .msg.agent .text') && document.querySelector('#thread .msg.agent .text').textContent === 'No, it fits.'`,
                "the agent's reply, live");
  ok("Send message appends to the thread without answering; the asker's reply shows live");

  // The asker edits the question in place: a new page and revision 2.
  await evaluate(`window.__shellMarker = 2, true`);
  writeFileSync(join(state, "queue", "q-004", "index.html"),
    cachePage("two", "lfu", "<label for=ttl>TTL</label><input id=ttl type=number name=ttl value=30>"));
  const reqPath = join(state, "queue", "q-004", "request.json");
  writeFileSync(reqPath, JSON.stringify({ ...JSON.parse(readFileSync(reqPath, "utf8")), revision: 2,
                                          updated_at: "2026-12-16T11:05:00Z" }));
  await waitFor(`${FD} && ${FD}.getElementById('version') && ${FD}.getElementById('version').textContent === 'Version two' &&
                 ${FD}.querySelector('[name=ttl]') && ${FD}.querySelector('[name=size]').value === '99'`,
                "the question reloaded in place with the draft", 10000);
  const after = await evaluate(`({ size: ${FD}.querySelector('[name=size]').value, policy: ${FD}.querySelector('[name=policy]').value,
    ttl: ${FD}.querySelector('[name=ttl]').value, marker: window.__shellMarker,
    updated: document.getElementById('updated').hidden ? '' : document.getElementById('updated').textContent,
    thread: document.querySelectorAll('#thread .msg').length })`);
  assert.deepEqual(after, { size: "99", policy: "lfu", ttl: "30", marker: 2, updated: "Updated (rev 2)", thread: 2 });
  ok("editing index.html + revision on disk reloads the question in place, keeping what was typed");

  // --- FHA-M8: connection indicators, no silent Send, the URL handoff ---
  const freePort = await new Promise((r) => { const srv = createServer(); srv.listen(0, "127.0.0.1",
    () => { const p = srv.address().port; srv.close(() => r(p)); }); });
  const state2 = join(root, "state2");
  const q2 = (id, title, at, body) => {
    const dir = join(state2, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      asker: "host-a:w1", html_entry: "index.html" }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1>" + body + "</body></html>");
  };
  // A tall page so the required field starts below the fold.
  q2("q-101", "Deploy", "2026-12-16T12:00:00Z", "<form class=ah-stack>" +
    "<p style='height:1600px'>Read this first.</p>" +
    "<label for=region>Region</label><input id=region type=text name=region value='' data-ah-required>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form>");
  q2("q-102", "Second plan", "2026-12-16T12:01:00Z", "<button data-ah-submit>Send</button>");
  q2("q-103", "Third plan", "2026-12-16T12:02:00Z", "<button data-ah-submit>Send</button>");
  const HINT = "Check the questions window if it restarted on another port";
  const startApp2 = async () => {
    const p = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", String(freePort), "--dir", state2,
      "--undo-window-secs", "30", "--reconnect-hint", HINT], { stdio: ["ignore", "pipe", "inherit"] });
    children.push(p);
    return { proc: p, url: await firstLine(p.stdout, /(http:\/\/\S+)/, 10000) };
  };
  const stopApp = (p) => new Promise((r) => { p.once("exit", r); p.kill("SIGTERM"); });
  let a2 = await startApp2();
  const url2 = a2.url;
  assert.equal(statSync(join(state2, ".web-token")).mode & 0o777, 0o600);
  assert.ok(url2.includes("/t/" + readFileSync(join(state2, ".web-token"), "utf8").trim() + "/"));
  assert.equal(readFileSync(join(state2, "url"), "utf8"), url2 + "\n");
  assert.equal(statSync(join(state2, "url")).mode & 0o777, 0o600);
  await send("Page.navigate", { url: url2 }, sessionId);
  await waitFor(`document.getElementById('title').textContent === 'Deploy' && ${FD} && ${FD}.querySelector('[name=region]') && ${F}.AhFeedback`,
                "the second app's first question");
  await waitFor(`document.getElementById('conn') && /Connected/.test(document.getElementById('conn').textContent)`, "the pill: connected");
  assert.equal(await evaluate(`document.getElementById('offline').classList.contains('on')`), false);
  ok("the connection pill shows Connected, no banner");

  // A required field blocks Send: shown in the page and the shell, in view.
  assert.equal(await evaluate(`${F}.scrollY`), 0);
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/Required: Region/.test(document.getElementById('notice').textContent)`, "the shell says what is required");
  const req = await evaluate(`({ err: (${FD}.getElementById('ah-client-error') || {}).textContent,
    focused: ${FD}.activeElement && ${FD}.activeElement.name, scrolled: ${F}.scrollY > 0,
    cls: document.getElementById('notice').className })`);
  assert.equal(req.err, "Required: Region");
  assert.equal(req.focused, "region");
  assert.ok(req.scrolled, "the missing field was scrolled into view");
  assert.match(req.cls, /error/);
  ok("a blocked required field is reported in the shell and scrolled into view");

  // Two held sends: the chip counts the second one.
  await evaluate(`(() => { ${FD}.querySelector('[name=region]').value = 'eu-1';
    ${FD}.querySelector('[data-ah-submit]').click(); return true; })()`);
  await waitFor(`document.getElementById('title').textContent === 'Second plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`,
                "on to the second plan");
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/^Undo \\(\\d+s · \\+1\\)$/.test(document.getElementById('undo').textContent)`, "Undo (Ns · +1)");
  await waitFor(`document.getElementById('title').textContent === 'Third plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`,
                "on to the third plan");
  ok("two held sends read Undo (Ns · +1)");

  // Move about so the old server's state version is well above what a fresh
  // one starts at; ends on the third plan.
  for (const id of ["q-102", "q-103", "q-101", "q-103", "q-102", "q-103", "q-101", "q-103"]) assert.equal(await select(id), 200);
  await waitFor(`document.getElementById('title').textContent === 'Third plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`,
                "back on the third plan");
  const oldVersion = await evaluate(`fetch('api/state').then(r => r.json()).then(j => j.version)`);
  // The server goes away: banner, pill, and Send fails visibly.
  await stopApp(a2.proc);
  assert.equal(existsSync(join(state2, "url")), false);          // removed on a clean exit
  assert.ok(existsSync(join(state2, "answers", "q-101.json")));  // held sends committed on quit
  await waitFor(`document.getElementById('offline').classList.contains('on') &&
                 /Disconnected/.test(document.getElementById('conn').textContent)`, "the disconnect banner");
  const banner = await evaluate(`document.getElementById('offline').textContent`);
  assert.match(banner, /Disconnected from Questions server — reconnecting…/);
  assert.ok(banner.includes(HINT), banner);
  await evaluate(`document.getElementById('notice').textContent = '', true`);
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/Send failed/.test(document.getElementById('notice').textContent) &&
                 /error/.test(document.getElementById('notice').className)`, "Send while disconnected shows an error");
  ok("with the server gone: a disconnect banner, and Send shows an error instead of nothing");

  // Vacuity for the resync below: the tab still shows the old server's view.
  assert.equal(await evaluate(`document.getElementById('pos').textContent`), "3/3");
  assert.equal(await evaluate(`document.getElementById('undo').hidden`), false);
  // The same directory and port again: the same URL; the tab recovers.
  a2 = await startApp2();
  assert.equal(a2.url, url2);
  const newVersion = JSON.parse(await (await fetch(url2 + "api/state")).text()).version;
  assert.ok(newVersion < oldVersion, `the restarted core's version (${newVersion}) is below the old one (${oldVersion})`);
  await waitFor(`!document.getElementById('offline').classList.contains('on') &&
                 /Connected/.test(document.getElementById('conn').textContent)`, "the banner cleared", 10000);
  // Only the restarted server's state has these: its two answers were
  // committed at quit (1 question left, nothing held); the old one had 3 and 2.
  await waitFor(`document.getElementById('pos').textContent === '1/1' && document.getElementById('undo').hidden &&
                 document.getElementById('title').textContent === 'Third plan'`, "the restarted server's state is shown");
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/^Undo \\(\\d+s\\)$/.test(document.getElementById('undo').textContent) && !document.getElementById('undo').hidden`,
                "Send works again in the same tab (one held send)");
  ok("restarted on the same directory and port: same URL, banner gone, state resynchronised, Send works");
  await stopApp(a2.proc);

  // --- FHA-M9: session priority, the boost, priority-preferring Next ------
  const state3 = join(root, "state3");
  const prioMarker = join(root, "priority-hook");
  const q3 = (id, title, at, session, extra = {}) => {
    const dir = join(state3, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      asker: "host-p:" + session, ah_session_id: session, html_entry: "index.html", ...extra }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1><button data-ah-submit>Send</button></body></html>");
  };
  q3("q-301", "Normal one", "2026-12-16T13:00:00Z", "s-301");
  q3("q-302", "Normal two", "2026-12-16T13:01:00Z", "s-302");
  const a3 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state3, "--undo-window-secs", "30",
    "--on-priority-cmd", `f() { printf '%s %s' "$1" "$FASTHTML_ASK_ID" > ${JSON.stringify(prioMarker)}; }; f`],
    { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a3);
  const url3 = await firstLine(a3.stdout, /(http:\/\/\S+)/, 10000);
  await send("Page.navigate", { url: url3 }, sessionId);
  const T = (t) => `document.getElementById('title').textContent === ${JSON.stringify(t)}`;
  await waitFor(`${T("Normal one")} && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "the oldest normal question");
  assert.equal(await evaluate(`document.getElementById('priority').value`), "normal");
  assert.equal(await evaluate(`document.getElementById('boost').hidden`), true);
  assert.equal(await evaluate(`document.getElementById('prio-why').hidden`), true);
  // A boosted question arrives: it outranks both, but the screen stays put.
  q3("q-303", "Hot fix", "2026-12-16T13:05:00Z", "s-303", { priority_boost: true, boost_reason: "prod is down" });
  await waitFor(`document.getElementById('pos').textContent === '2/3'`, "the arrival ranked first, current kept");
  assert.equal(await evaluate(`document.getElementById('title').textContent`), "Normal one");
  ok("a boosted arrival is ranked first but never replaces the question on screen");

  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(`${T("Hot fix")} && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "Next prefers the boosted question");
  const badge = await evaluate(`({ sel: document.getElementById('priority').value, cls: document.getElementById('priority').className,
    boost: !document.getElementById('boost').hidden && document.getElementById('boost').textContent,
    boostTitle: document.getElementById('boost').title,
    why: !document.getElementById('prio-why').hidden && document.getElementById('prio-why').textContent,
    inBar: document.getElementById('priority').parentElement.id })`);
  assert.deepEqual(badge, { sel: "normal", cls: "p-normal", boost: "+boost",
    boostTitle: "High priority · boosted from normal: prod is down",
    why: "High priority · boosted from normal: prod is down", inBar: "bar" });
  ok("Next prefers the high (boosted) question over the older normal one; the +boost pill and reason show");

  // Send it: the shell moves to the top unheld question; Prev comes back to the held one.
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`!document.getElementById('undo').hidden && ${T("Normal one")}`, "auto-advance after Send");
  await evaluate(`document.getElementById('prev').click(), true`);
  await waitFor(`${T("Hot fix")} && document.getElementById('held').classList.contains('on')`, "Prev back to the held question");
  await evaluate(`document.getElementById('cancel-send').click(), true`);
  await waitFor(`document.getElementById('undo').hidden && !document.getElementById('held').classList.contains('on') && ${T("Hot fix")}`,
                "the send cancelled");
  assert.equal(existsSync(join(state3, "answers", "q-303.json")), false);
  ok("Prev after a Send lands on the held question, where Cancel send works");

  // The top-bar selector sets the session's priority; the question stays on screen.
  // Normal one and Hot fix were seen in this sweep: Next goes to Normal two.
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(`${T("Normal two")} && ${FD} && ${F}.AhFeedback`, "Next goes on to the unseen normal question");
  await evaluate(`(() => { const s = document.getElementById('priority'); s.value = 'urgent';
    s.dispatchEvent(new Event('change')); return true; })()`);
  await waitFor(`document.getElementById('pos').textContent === '1/3' && document.getElementById('priority').className === 'p-urgent'`,
                "urgent: ranked first, still on screen");
  assert.equal(await evaluate(`document.getElementById('title').textContent`), "Normal two");
  assert.equal(await evaluate(`document.getElementById('prio-why').textContent`), "Urgent priority");
  const sp = JSON.parse(readFileSync(join(state3, "session-priorities.json"), "utf8"));
  assert.equal(sp.by_session["s-302"], "urgent");
  assert.equal(sp.by_asker["host-p:s-302"], "urgent");
  assert.equal(statSync(join(state3, "session-priorities.json")).mode & 0o777, 0o600);
  ok("the top-bar selector sets the session's priority; the question stays on screen");

  // Key 4 (low) outside a text field; a digit typed in the comment box is just text.
  const key = async (k) => {
    const code = "Digit" + k, vk = 48 + Number(k);
    await send("Input.dispatchKeyEvent", { type: "keyDown", key: k, code, text: k, windowsVirtualKeyCode: vk }, sessionId);
    await send("Input.dispatchKeyEvent", { type: "keyUp", key: k, code, windowsVirtualKeyCode: vk }, sessionId);
  };
  await evaluate(`document.getElementById('comment').focus(), true`);
  await key("4");
  await sleep(400);
  assert.equal(await evaluate(`document.getElementById('comment').value`), "4");
  assert.equal(await evaluate(`document.getElementById('priority').value`), "urgent");
  await evaluate(`(document.getElementById('comment').value = '', document.activeElement.blur(), document.body.focus(), true)`);
  await key("4");
  await waitFor(`document.getElementById('priority').value === 'low' && document.getElementById('pos').textContent === '3/3'`,
                "key 4: low, ranked last");
  assert.equal(await evaluate(`document.getElementById('title').textContent`), "Normal two");
  const stopAt = Date.now() + 5000;
  while (!(existsSync(prioMarker) && readFileSync(prioMarker, "utf8") === "low q-302") && Date.now() < stopAt) await sleep(100);
  assert.equal(readFileSync(prioMarker, "utf8"), "low q-302");
  const ev3 = readFileSync(join(state3, "events.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.deepEqual(ev3.filter((e) => e.event === "priority.changed").map((e) => e.detail), ["normal -> urgent", "urgent -> low"]);
  ok("key 4 (outside text fields) sets low and keeps the question; --on-priority-cmd gets the level");
  await stopApp(a3);

  console.log(`${passed} passed`);
} catch (e) {
  console.error("  [FAILED] " + (e && e.stack || e));
  process.exitCode = 1;
} finally {
  try { ws.close(); } catch {}
  cleanup();
  try { rmSync(root, { recursive: true, force: true }); } catch {}
}
