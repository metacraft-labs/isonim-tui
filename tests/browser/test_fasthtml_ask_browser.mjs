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

// FHA-M12 (a fourth app, two and then three tabs at once): each tab shows the
// question its ?q= names, with its title in the document title; Next and Send
// in one tab move that tab and its URL only, never the other tab or the
// terminal's question (POST /api/select moves no tab); no Undo button on any
// tab, the held send counted, Prev to it showing a live countdown and Cancel
// send restoring the draft; an on-disk edit reloading only the tab showing
// it; a failed notify hook shown in the error colour on every tab, dismissed
// per tab, a newer error showing again; /question/<answered> landing on the
// already-answered banner, whose button goes to the top pending question.
// falsifying_mutation: in shell.html make reconcile() adopt
//   state.current.id whenever it differs from tabId — "POST /api/select moves
//   no tab" fails (tab 2 jumps to Charlie).
// falsifying_mutation: in shell.html drop history.replaceState from syncUrl
//   — "Next in one tab moves that tab and its ?q=" fails.
// falsifying_mutation: in shell.html drop drawError() from draw() — the
//   error case times out.

// FHA-M13 (a fifth app, a 1000x760 viewport so the drawer is ~460 px wide):
// a question with files opens with the drawer on and its first AVAILABLE file
// (the first entry is listed but missing) selected and drawn, no click
// needed; a 300-character line wraps to the right of the gutter with no
// horizontal scroll, the Wrap chip turning wrapping off and on again; a file
// whose directory is far wider than the list shows its whole file name, the
// directory cut with an ellipsis; × closes the drawer and it stays closed
// while the state is pushed again for that question; Next to another question
// with files opens it at that question's first file; a question without
// files has no drawer and no Files chip.
// falsifying_mutation: in shell.html leave filesOpen false in renderFiles'
//   auto-open — the FHA-M4 case's "the drawer open by default at the first
//   file" times out (and this case's "the drawer is open at the first
//   available file").
// falsifying_mutation: in shell.html put `.ln .tx` back to `white-space: pre`
//   — the wrap assertions fail (one row tall, horizontal overflow).
// falsifying_mutation: in shell.html render the list entry as one text node
//   (no .dir / .base) — "the file name stays whole" fails.
// falsifying_mutation: in shell.html drop the `filesAutoOpenedFor !== id`
//   guard — every redraw opens the drawer again: the FHA-M4 case's collapse
//   check fails first (and this case's "× keeps the drawer closed").
//
// FHA-M10 / FHA-M11 (a sixth app): Send with nothing chosen and no comment is
// refused by the shell itself — the notice is the bare reason, where a post
// the server refuses would read "Send failed: …" — and nothing is held; on an
// `options` question, and on a `custom_form` page marked with
// `data-ah-choice` (an unmarked field filled not counting); with a comment or
// a pick it is held; an unmarked page with every field empty is held
// (negative control).
// falsifying_mutation: in shell.html drop the emptyChoice check in send() —
//   the notice reads "Send failed: nothing chosen: …" and "the shell's own
//   refusal" times out.
// falsifying_mutation: in shell.html ignore `choice_fields` (check `options`
//   questions only) — "refused on a marked page" times out.
//
// FHA-M15 (a seventh and eighth app): the top bar's Go to box takes a pasted
// id (backticks), a quoted whole URL and a /question/<id> URL; a pending id is
// interactive, an answered one shows the ALREADY ANSWERED banner, the
// Recorded Answer card and the page read-only with the recorded pick and its
// file, a withdrawn one its banner and note, an unknown one QUESTION NOT
// FOUND; text naming no id is an inline error. Nine tabs on one app all load
// and update live over ONE event stream (exactly one leader); the leader tab
// closed, another takes over; without Web Locks, eight tabs elect a leader by
// heartbeat and all update live.
// falsifying_mutation: in shell.html make startStream open a stream in every
//   tab (`sse.mode = "own"; connect(); return;`) — the 7th tab's navigation
//   never completes (CDP Page.navigate gets no answer): the hang this fixes.
// falsifying_mutation: in shell.html make parseQuestionId take the text as
//   it is — "the answered banner" times out for the pasted URL.
//
// FHA-M17 (a ninth app, a 15 s undo window; a 390x844 then a 375x812 phone
// with mobile emulation and real taps): a question with files fills the
// width with the drawer shut and a `Files (2)` chip on screen in the bar;
// the chip opens the
// drawer over the whole screen with wrapped lines and a 44px `× Close`, which
// gives the question back; going to another question closes it; no sideways
// scrolling in the shell or the page (a ten-column table, a 400-character
// code line); the bars compact (see below); the bar's controls 36px tall,
// the comment strip's 40px, every control of the page and of the open Go to
// strip 44px, every field 16px;
// pick, Send, Prev to the Undo Send strip, Cancel send, a message, Send again
// (written) and the Go to box, all by taps; a 1000x760 desktop still opening
// the drawer by itself beside the question (negative control).
// falsifying_mutation: in shell.html make isMobileViewport() return false —
//   "the drawer waits behind a 44px Files (2) chip" fails (the drawer is on).
// falsifying_mutation: in shell.html drop the `#files.on` overlay rule of the
//   phone query — "the drawer covers the screen" fails.
// falsifying_mutation: drop the 16px font-size rules of the phone query
//   (shell.html) — "every field at least 16px" fails on the comment box.
// falsifying_mutation: drop the 36px min-height of the bar's buttons in
//   shell.html's phone query — the phone's general 44px rule applies:
//   "the bars are compact" fails (a 53px bar).
// falsifying_mutation: in feedback-kit.css drop the 44px min-height of a
//   label holding a radio or checkbox — "every control at least 44px tall"
//   fails on the page's checkbox label (26px).
// Option labels as a generated question page writes them (`<label><input>
// <strong>…</strong> - text <code>…</code></label>`, radios and checkboxes,
// long option text and code spans): on the phone each wraps inside the
// screen, is at least 44px tall with its box inside it; on a 1000x760
// desktop the label keeps the desktop rule (block, no padding).
// falsifying_mutation: in feedback-kit.css make the phone rule's option label
//   `display: flex; align-items: center` again — "generated option labels
//   wrap" fails (the <code> items do not wrap: the page is 548px wide).
// vacuity_guard: one line of the first label's text is wider than the phone.
// The bars on the phone, on a question with a long title and session, six
// messages and a fieldset holding a 300-character code line and a wide
// table: the top bar is one row (Prev, the position, Next, the session pill
// cut with "…" and the title on one line, all on screen) at most 48px with
// Prev and Next 36-40px, the comment strip at most 52px with its box one
// 40px line, the two together at most 100px; the messages at most a fifth of
// the screen and 112px; the question at least 60% of the screen; nothing sideways in the shell or the page. Go to is hidden behind
// its toggle (aria-expanded false); a tap opens it as a strip under the bar,
// focused, 44px, on screen; a bad id shows its notice under the strip; the
// toggle closes it; Go by taps goes there and closes it. A tap on the pill
// filters to its session, staying in the row (FHA-M22); another clears it. On
// a 1280x800 desktop the bar, Go to, Prev / Next, the pill, the notice, the
// comment strip and the messages keep their desktop styles (negative
// control).
// vacuity_guard: the messages, the title and the code line are each longer
//   than the phone gives them.
// falsifying_mutation: drop `flex-wrap: nowrap; overflow-x: auto` from the
//   phone #bar rule (shell.html) — "the bars are compact" fails (the bar
//   wraps: 116px).
// falsifying_mutation: drop the phone `#foot` padding rule (shell.html) —
//   "the bars are compact" fails (the strip 57px).
// falsifying_mutation: make the phone `#foot textarea` 44px again
//   (shell.html) — "the bars are compact" fails (the strip 53px).
// falsifying_mutation: drop the phone #thread rule (shell.html) — "the
//   messages take a few lines" fails (135px).
// falsifying_mutation: drop the phone `#goto { display: none; }` (shell.html)
//   — "Go to waits behind its toggle" fails.
// falsifying_mutation: drop `#goto.open` from the phone strip rule
//   (shell.html) — "Go to opened" times out.
// falsifying_mutation: drop `min-width: 0` from the fieldset rule
//   (feedback-kit.css) — "nothing sideways" fails (the page is wider than
//   the phone).
// falsifying_mutation: give the desktop the phone's `#foot { padding: 4px
//   8px; }` (outside the phone query, shell.html) — "the desktop keeps its
//   bars" fails.
// falsifying_mutation: drop the phone `#bar { margin-bottom:
//   var(--ah-notice-space) }` (shell.html) — the notice strip covers the
//   Undo Send strip: "something else is drawn over cancel-send" fails.
//
// FHA-M19 (a tenth app, a 2 s undo window, 1000x760): a blocking native
// question ranked above an urgent one shows no banner, no comment strip, no
// Send message and no thread (its agent message on disk), the selector
// locked on Blocking; Ctrl+Enter sends nothing, the digit keys set no
// priority, POST api/comment is 409. "Other" is one of the radios: Option 1,
// then typing in Other picks Other and unselects Option 1, Option 1 again
// unselects Other (its text kept, unsent); the Other radio focuses its text;
// a blank Other is refused; with text the answer is written and the tab
// shows the next question with no GET api/questions/<id> (`next_detail`)
// while the terminal shows a third question (so `current` cannot stand in).
// Negative control: the urgent, non-blocking question keeps the strip, the
// thread and Send message, which work by Ctrl+Enter and by the button. A
// blocking question arriving then shows a "1 blocking ▶" chip and moves
// nothing; a click on it goes there, where the chip is gone.
// falsifying_mutation: in shell.html never show #blocking-chip
//   (`chip.hidden = true`) — "the blocking chip" times out.
// falsifying_mutation: in shell.html show #foot on a blocking question
//   (`missing ? "none" : ""`) — "no Comment, no Send message" fails.
// falsifying_mutation: in shell.html pass `adopt(j.next_id, null)` — "no
//   GET api/questions/<id>" fails.
// falsifying_mutation: in feedback-client.js drop the `input` / `focusin`
//   listeners — "typing in Other picks Other" fails.
// falsifying_mutation: in shell.html put the `#blocking` banner back
//   ("BLOCKING · native question — answering unblocks notifications") —
//   "no banner" fails.
//
// FHA-M18 (an eleventh app; FHA-AREQ24): a page with a real PCM WAV in
// <audio>, an MP4 in <video>, an inline SVG chart and an <img> of an .svg
// file: each served with its type and Accept-Ranges, `Range: bytes=0-15`
// answered 206 with the file's first 16 bytes; the SVG's box non-empty and
// the .svg image decoded; the audio element ready with its 0.5 s and
// seeking to 0.25 s; a page's own inline script runs, and the shell frames
// that page without allow-same-origin while a script-free page keeps it.
// falsifying_mutation: in server.serveFile ignore the Range header — the
//   206 assertion fails (200, the whole file).
// falsifying_mutation: in shell.html make trusted() ignore `scripted` —
//   the scripted page's frame gets "allow-scripts allow-same-origin".
//
// FHA-M20 (a twelfth app; FHA-AREQ25), 1000x760 then a 390x844 phone: the
// top bar's #origin pill reads "From <label>" beside the title, its tooltip
// the full session id, pane and manager, its aria-label naming the session,
// selectable, in its own teal colours; still there beside a 180-character
// title; following Next, Prev and Go to; on an answered question opened by
// Go to; cut with "…" on a very long label; hidden on a question with no
// origin metadata (negative control); on the phone in the bar's one row, the
// whole label in its aria-label, a tap filtering to its session (FHA-M22), no
// sideways scrolling.
// falsifying_mutation: in shell.html make renderOrigin() always hide the
//   pill (`el.hidden = true`) — "#origin reads From <label>" times out.
// falsifying_mutation: in lookup.recordJson drop `result.addOrigin(req)` —
//   "#origin on an answered question opened by Go to" times out.
//
// FHA-M21 (a thirteenth app; FHA-AREQ26), 1000x760 then a 390x844 phone: any
// part of an id in the Go to box. `2230a1` + Enter goes straight to
// q-…-2230a1 (pending, interactive; ?q= the whole id; Prev back to where the
// tab was), a unique part of an answered or a withdrawn id to its banner; a
// part three questions share lists them live below the box (id, status pill,
// origin, title) once three characters are typed, ↓ ↓ Enter goes to the
// second, Enter before the list opens it with the first picked, a click on a
// row goes to it, Esc closes it; `zzzzzz` says "No question matches: zzzzzz"
// with the box outlined and the tab where it was; `../secret` is "Not a
// question id"; the server's own answers (200 / 400). On the phone, by taps:
// the same jumps, the picker's rows at least 44 px tall inside the screen,
// no sideways scrolling with it open, a tapped row going there.
// falsifying_mutation: in shell.html make goTo() adopt the parsed token
//   directly (the FHA-M15 strict-id behaviour, no api/questions/resolve) —
//   "2230a1 + Enter goes to q-…-2230a1" times out (QUESTION NOT FOUND: 2230a1).
// falsifying_mutation: in shell.html keep the picker hidden (showGotoList
//   never clears `hidden`) — "the picker lists the three" times out, on the
//   desktop and the phone.
//
// FHA-M22 (a fourteenth app; FHA-REQ27), 1000x760 then a 390x844 phone:
// free-form tags. The tab shows its question's tags as #pills (buttons)
// beside From <session> (a button too), in #tagbar under the bar; none on a
// question without tags (negative control). A tag pill filters to
// tag:<t> (?filter=, "1/3 matching (6 pending)", the pill pressed) and Next
// / Prev cycle only its matches; the active pill again clears; From
// <session> filters to session:<key>; a tag with a space is quoted. Typing
// a tag name or a session name counts the matches live without moving the
// tab; Enter goes to the first match; terms AND; Esc clears. A tags-only
// rewrite of request.json shows the new pills without reloading the page
// (a marker on its window and the typed draft survive). tag:none-such says
// 0 matches for "tag:none-such", keeps the text, and Next moves nothing
// (negative control); Clear filter clears. ?q=&filter= opens with the
// filter on; Send within it goes to the next unheld match and Prev still
// reaches the held send. On the phone the tagbar is its own row, the box
// 44 px, nothing sideways; taps filter by tag and by session.
// vacuity_guard: three of the six carry the desk tag on disk (two
//   spellings), tq-04 none.
// falsifying_mutation: in shell.html make matchingIds() return every
//   pending id — "Next and Prev cycle only its three questions" fails
//   (Laptop one after Desk one).
// falsifying_mutation: in shell.html make renderTags() never add a pill —
//   "the tags of tq-01" times out.
// falsifying_mutation: in core.rescan drop the tags-only branch — "the page
//   is not reloaded and the typed draft stays" fails (__notReloaded gone).
//
// FHA-M22 XSS (a fifteenth app): a question whose tags are
// `<img src=x onerror="window.__xssTag=1">` and `&<b>tag</b>` and whose
// asker is `<svg onload="window.__xssSession=1">`, and
// `<script>window.__xssFilter=1</script>` typed into the filter box (the
// 0-match banner) and carried in ?filter=: no script runs (the three
// window flags stay undefined), no img / svg / b / script element appears
// in the pills, #origin .label or #search-zero-text, and their innerHTML is
// the escaped text; the pills still filter to the exact values.
// falsifying_mutation: in shell.html renderTags() set `b.innerHTML` instead
//   of `b.textContent` — "render as text" fails (window.__xssTag set, an
//   img element in the pill).
// Then a 500-character CJK filter (1500 bytes of UTF-8): the tab keeps 341
// characters (1023 bytes), cutFilter never splits a surrogate pair, and Send
// with the filter on is taken.
// falsifying_mutation: in shell.html make cutFilter cut at 1024 UTF-16 code
//   units (`s.slice(0, 1024)`) — "cut to 1024 UTF-8 bytes" fails (500
//   characters, 1500 bytes kept).
//
// The CDP client: a tab whose renderer is killed (chrome://kill) fails the call waiting on it
// at once (not after its 30 s deadline), while another tab's call in flight
// is answered.
// falsifying_mutation: drop the Inspector.targetCrashed handler — the
//   killed tab's call waits for its 30 s deadline ("got no answer").
// falsifying_mutation: make failPending ignore the sessionId (fail every
//   pending call) — the killed tab's crash fails the other tab's call too
//   ("failed: Inspector.targetCrashed"), and "still here" fails.
//
// The suite runs in a loopback-only network namespace of its own (netns.mjs,
// test_netns.mjs; isonim-pm spec/FastHTML-Ask.md §11), or exits 77 with a
// SKIP line where none can be made.

import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, readdirSync, existsSync, rmSync, cpSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, resolve } from "node:path";
import { createServer } from "node:net";
import { statSync } from "node:fs";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { enterLoopbackNetns } from "./netns.mjs";

// The suite runs in a network namespace of its own with only loopback
// (isonim-pm spec/FastHTML-Ask.md §11, "Running the browser suite";
// netns.mjs): it re-executes itself there, or exits 77 with a SKIP line
// where no such namespace can be made. Nothing below runs in the host's
// namespace.
const netns = await enterLoopbackNetns("test_fasthtml_ask_browser");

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
  "--no-default-browser-check", `--user-data-dir=${profile}`, "--disable-gpu",
  "--disable-background-timer-throttling", "--disable-renderer-backgrounding",
  "--disable-backgrounding-occluded-windows", "about:blank"],
  { stdio: ["ignore", "ignore", "pipe"] });
children.push(browser);
const wsUrl = await firstLine(browser.stderr, /DevTools listening on (ws:\/\/\S+)/, 20000);

// --- a minimal CDP client ---------------------------------------------------
const ws = new WebSocket(wsUrl);
await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
// Every call has a deadline, and a crashed or detached target, or a closed
// socket, fails the calls still waiting on it: without that one unanswered
// call (a dead renderer never answers Runtime.evaluate) hangs the suite
// forever, and no waitFor timeout ever fires.
let nextId = 1;
const pending = new Map();
const CDP_TIMEOUT_MS = Number(process.env.FASTHTML_ASK_CDP_TIMEOUT_MS || 30000);
function failPending(why, sessionId) {
  for (const [id, p] of pending) {
    // A session's crash or detach fails that session's calls only: never
    // another session's, nor a browser-level call (no session).
    if (sessionId && p.sessionId !== sessionId) continue;
    pending.delete(id);
    clearTimeout(p.timer);
    p.reject(new Error(`CDP ${p.method} (#${id}) failed: ${why}`));
  }
}
ws.onmessage = (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) {
    const p = pending.get(m.id);
    pending.delete(m.id);
    clearTimeout(p.timer);
    m.error ? p.reject(new Error(`CDP ${p.method}: ${JSON.stringify(m.error)}`)) : p.resolveP(m.result);
  } else if (m.method === "Inspector.targetCrashed") {
    // Sent on the crashed tab's session. (Target.targetCrashed is not
    // handled: Chromium sends it only with target discovery on, which this
    // client does not use.)
    failPending(`${m.method} ${JSON.stringify(m.params || {})}`, m.sessionId);
  } else if (m.method === "Target.detachedFromTarget") {
    failPending(`target detached ${JSON.stringify(m.params || {})}`, (m.params || {}).sessionId);
  }
};
ws.onclose = () => failPending("the DevTools socket closed");
function send(method, params = {}, sessionId, timeoutMs = CDP_TIMEOUT_MS) {
  const id = nextId++;
  ws.send(JSON.stringify({ id, method, params, sessionId }));
  return new Promise((resolveP, reject) => {
    const timer = setTimeout(() => {
      if (!pending.has(id)) return;
      pending.delete(id);
      reject(new Error(`CDP ${method} (#${id}) got no answer in ${timeoutMs} ms`));
    }, timeoutMs);
    pending.set(id, { resolveP, reject, method, sessionId, timer });
  });
}
const { targetId } = await send("Target.createTarget", { url: "about:blank" });
async function attach(tid) {
  const { sessionId: sid } = await send("Target.attachToTarget", { targetId: tid, flatten: true });
  await send("Page.enable", {}, sid);
  await send("Runtime.enable", {}, sid);
  return sid;
}
const sessionId = await attach(targetId);

async function evaluate(expr, sid = sessionId) {
  const r = await send("Runtime.evaluate", { expression: expr, returnByValue: true, awaitPromise: true }, sid);
  if (r.exceptionDetails) throw new Error("evaluate failed: " + expr + "\n" + JSON.stringify(r.exceptionDetails));
  return r.result.value;
}
async function waitFor(expr, what, timeoutMs = 8000, sid = sessionId) {
  const stop = Date.now() + timeoutMs;
  let last;
  while (Date.now() < stop) {
    try { last = await evaluate(expr, sid); if (last) return last; } catch (e) { last = e.message; }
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
console.log(`  (in ${netns.netns}, interfaces: ${netns.interfaces.join(", ")})`);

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
  await waitFor(`/· 1 sending$/.test(document.getElementById('pending').textContent)`, "the sending count");
  const chip = await evaluate(`(() => { const p = document.getElementById('pending');
    return { text: p.textContent, title: p.title, parent: p.parentElement.id, tag: p.tagName,
             undo: !!document.getElementById('undo'),
             undoButtons: Array.from(document.querySelectorAll('button')).filter(b => /undo/i.test(b.textContent) &&
               b.offsetParent !== null).length }; })()`);
  assert.equal(chip.text, "3 pending · 1 sending");      // plain text in the right cluster
  assert.match(chip.title, /“Every control” in [12] s/);
  assert.equal(chip.parent, "right");
  assert.equal(chip.tag, "SPAN");
  assert.equal(chip.undo, false);                        // no Undo chip (FHA-AREQ14)
  assert.equal(chip.undoButtons, 0);
  assert.equal(existsSync(join(state, "answers", "q-001.json")), false);
  await waitFor(`document.getElementById('title').textContent === 'Second'`, "moved on to the next question");
  ok("Send holds the answer with no Undo button, counted beside the pending count; nothing is written");

  // Ctrl+Z (no button for it): back on q-001 with the draft restored in the page.
  await evaluate(`document.activeElement && document.activeElement.blur(), true`);
  await send("Input.dispatchKeyEvent", { type: "keyDown", key: "z", code: "KeyZ", modifiers: 2, windowsVirtualKeyCode: 90 }, sessionId);
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "z", code: "KeyZ", modifiers: 2, windowsVirtualKeyCode: 90 }, sessionId);
  await waitFor(`document.getElementById('title').textContent === 'Every control' && !/sending/.test(document.getElementById('pending').textContent)`, "undo");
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
  ok("Prev and Next move this tab's question");

  // Send again and let it expire.
  await waitFor(`${FD}.querySelector('[name=budget]') && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "page reloaded");
  await evaluate(`(() => { const d = ${FD}; d.querySelector('[name=budget]').value = '12';
    d.querySelector('[data-ah-submit]').click(); return true; })()`);
  await waitFor(`/1 sending/.test(document.getElementById('pending').textContent)`, "held again");
  const stop = Date.now() + 8000;
  while (!existsSync(marker) && Date.now() < stop) await sleep(100);
  const answer = JSON.parse(readFileSync(join(state, "answers", "q-001.json"), "utf8"));
  assert.equal(answer.surface, "web");
  assert.equal(answer.response.budget, 12);
  assert.equal(answer.response.alert, false);   // the restored draft survived Next/Prev
  const events = readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.ok(events.some((e) => e.event === "question.answered" && e.id === "q-001"));
  assert.equal(readFileSync(marker, "utf8"), "q-001");
  await waitFor(`!/sending/.test(document.getElementById('pending').textContent) && document.getElementById('pos').textContent.endsWith('/3')`,
                "the shell drops the answered question");
  ok("after the window the answer is written, logged and the hook runs");

  // --- FHA-M4: the Referenced Files drawer -------------------------------
  // `api/select` moves the terminal only (FHA-AREQ13); a tab goes to a
  // question by its URL.
  const select = (id) => evaluate(`fetch('api/select', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: ${JSON.stringify(id)} }) }).then(r => r.status)`);
  const open = async (base, id, sid = sessionId) => { await send("Page.navigate", { url: base + "?q=" + id }, sid); };
  await open(url, "q-003");
  await waitFor(`document.getElementById('title').textContent === 'With files' && ${FD} && ${FD}.querySelector('[name=note]') && ${F}.AhFeedback`,
                "the question with files");
  assert.equal(await evaluate(`document.getElementById('files-toggle').hidden`), false);
  assert.equal(await evaluate(`document.getElementById('files-toggle').textContent`), "Files (2)");
  // Open by itself at the first available file (FHA-AREQ16).
  await waitFor(`document.getElementById('files').classList.contains('on') &&
                 document.querySelector('#file-list button.sel[data-src="files/f-01-retry-md"]') && document.querySelector('#file-view #L15')`,
                "the drawer open by default at the first file");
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
  await open(url, "q-004");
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
  assert.ok(!/sending/.test(await evaluate(`document.getElementById('pending').textContent`)));   // no undo window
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
  await waitFor(`document.getElementById('title').textContent === 'Second plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === 'Second plan'`,
                "on to the second plan");
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/· 2 sending$/.test(document.getElementById('pending').textContent)`, "2 sending");
  await waitFor(`document.getElementById('title').textContent === 'Third plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === 'Third plan'`,
                "on to the third plan");
  ok("two held sends read 2 sending");

  // Move about so the old server's state version is well above what a fresh
  // one starts at; ends on the third plan.
  for (const id of ["q-102", "q-103", "q-101", "q-103", "q-102", "q-103", "q-101", "q-103"]) assert.equal(await select(id), 200);
  await waitFor(`document.getElementById('title').textContent === 'Third plan' && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === 'Third plan'`,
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
  assert.match(await evaluate(`document.getElementById('pending').textContent`), /2 sending/);
  // The same directory and port again: the same URL; the tab recovers.
  a2 = await startApp2();
  assert.equal(a2.url, url2);
  const newVersion = JSON.parse(await (await fetch(url2 + "api/state")).text()).version;
  assert.ok(newVersion < oldVersion, `the restarted core's version (${newVersion}) is below the old one (${oldVersion})`);
  await waitFor(`!document.getElementById('offline').classList.contains('on') &&
                 /Connected/.test(document.getElementById('conn').textContent)`, "the banner cleared", 10000);
  // Only the restarted server's state has these: its two answers were
  // committed at quit (1 question left, nothing held); the old one had 3 and 2.
  await waitFor(`document.getElementById('pos').textContent === '1/1' && !/sending/.test(document.getElementById('pending').textContent) &&
                 document.getElementById('title').textContent === 'Third plan'`, "the restarted server's state is shown");
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`);
  await waitFor(`/· 1 sending$/.test(document.getElementById('pending').textContent)`,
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
  await waitFor(`${T("Hot fix")} && ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback &&
    ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === 'Hot fix'`, "Next prefers the boosted question");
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
  await waitFor(`/1 sending/.test(document.getElementById('pending').textContent) && ${T("Normal one")}`, "auto-advance after Send");
  await evaluate(`document.getElementById('prev').click(), true`);
  await waitFor(`${T("Hot fix")} && document.getElementById('held').classList.contains('on')`, "Prev back to the held question");
  await evaluate(`document.getElementById('cancel-send').click(), true`);
  await waitFor(`!/sending/.test(document.getElementById('pending').textContent) && !document.getElementById('held').classList.contains('on') && ${T("Hot fix")}`,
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

  // Normal one was shown before its session's priority rose: it is new again,
  // so Next goes to it and not on to the lower question never shown.
  // falsifying_mutation: drop the unseeRisen call (shell.html) — Next shows
  //   "Normal three", this case fails.
  q3("q-304", "Normal three", "2026-12-16T13:06:00Z", "s-304");
  await waitFor(`/\\/4$/.test(document.getElementById('pos').textContent)`, "the fourth question arrived");
  const levels3 = join(state3, "session-priorities.json"), raised3 = JSON.parse(readFileSync(levels3, "utf8"));
  raised3.by_session["s-301"] = "high";
  writeFileSync(levels3, JSON.stringify(raised3));
  await sleep(2500);                         // several scans (0.5 s each) and their pushes
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(T("Normal one"), "Next goes back to the risen question");
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(T("Normal three"), "then on to the one not yet shown");
  ok("a question whose priority rose after it was shown comes before the lower ones on Next");

  // The rise arrives while a Next is on its way: its reply repeats the ids
  // the tab sent, and must not make the risen question seen again.
  // falsifying_mutation: in takeSeen (shell.html) keep every id of `got` —
  //   the second Next shows "Normal five", this case fails.
  q3("q-305", "Normal four", "2026-12-16T13:07:00Z", "s-305");
  q3("q-306", "Normal five", "2026-12-16T13:08:00Z", "s-306");
  await waitFor(`/\\/6$/.test(document.getElementById('pos').textContent)`, "six questions");
  await evaluate(`(() => { const real = window.fetch; window.fetch = (u, o) => /\\/next/.test(String(u))
    ? real(u, o).then((r) => new Promise((done) => setTimeout(() => { window.fetch = real; done(r); }, 3000))) : real(u, o); return true; })()`);
  await evaluate(`document.getElementById('next').click(), true`);
  await sleep(300);
  raised3.by_session["s-302"] = "urgent"; raised3.by_asker["host-p:s-302"] = "urgent";
  writeFileSync(levels3, JSON.stringify(raised3));
  assert.equal(await evaluate(`document.getElementById('title').textContent`), "Normal three");  // vacuity: the reply is still on its way
  await waitFor(T("Normal four"), "the delayed Next", 8000);
  await evaluate(`document.getElementById('next').click(), true`);
  await waitFor(T("Normal two"), "then the question that rose meanwhile");
  ok("a rise that arrives while a Next is on its way is not lost");
  await stopApp(a3);

  // --- FHA-M12: question URLs, independent tabs, no Undo button, errors -----
  const state4 = join(root, "state4");
  const q4 = (id, title, at, extra = "") => {
    const dir = join(state4, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      asker: "host-t:" + id, ah_session_id: "s-" + id, html_entry: "index.html" }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1>" + extra +
      "<form class=ah-stack><label for=note>Note</label><input id=note type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  };
  q4("q-400", "Old one", "2026-12-16T14:00:00Z");
  mkdirSync(join(state4, "answers"), { recursive: true });
  writeFileSync(join(state4, "answers", "q-400.json"), JSON.stringify({ id: "q-400",
    answered_at: "2026-12-16T14:05:00Z", surface: "web", response: {}, comment: "", revision: 1 }));
  q4("q-401", "Alpha", "2026-12-16T14:01:00Z");
  q4("q-402", "Bravo", "2026-12-16T14:02:00Z");
  q4("q-403", "Charlie", "2026-12-16T14:03:00Z");
  q4("q-404", "Delta", "2026-12-16T14:04:00Z", "<p id=ver>Version one</p>");
  // A notify hook that fails: its error must reach every tab (FHA-AREQ15).
  const a4 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state4,
    "--undo-window-secs", "6", "--on-answer-cmd", "exit 3"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a4);
  const url4 = await firstLine(a4.stdout, /(http:\/\/\S+)/, 10000);
  const newTab = async () => {
    const { targetId: tid } = await send("Target.createTarget", { url: "about:blank" });
    return attach(tid);
  };
  const tab1 = await newTab(), tab2 = await newTab();
  const shows = (title, sid) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1').textContent === ${JSON.stringify(title)}`,
    "tab shows " + title, 8000, sid);
  const tabView = (sid) => evaluate(`({ title: document.getElementById('title').textContent, search: location.search,
    doc: document.title, pos: document.getElementById('pos').textContent,
    pending: document.getElementById('pending').textContent })`, sid);
  await open(url4, "q-404", tab1);
  await open(url4, "q-401", tab2);
  await shows("Delta", tab1);
  await shows("Alpha", tab2);
  let v1 = await tabView(tab1), v2 = await tabView(tab2);
  assert.deepEqual(v1, { title: "Delta", search: "?q=q-404", doc: "Delta — FastHTML Ask", pos: "4/4", pending: "4 pending" });
  assert.deepEqual(v2, { title: "Alpha", search: "?q=q-401", doc: "Alpha — FastHTML Ask", pos: "1/4", pending: "4 pending" });
  ok("two tabs at once, each on the question its ?q= names, with its title in the document title");

  // The terminal's selection (api/select, what a tmux click does) moves no tab.
  const stateOf = () => fetch(url4 + "api/state").then((r) => r.json());
  assert.equal((await stateOf()).current.id, "q-401");
  assert.equal(await evaluate(`fetch('api/select', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: 'q-403' }) }).then(r => r.status)`, tab2), 200);
  assert.equal((await stateOf()).current.id, "q-403");
  await sleep(600);
  assert.equal((await tabView(tab1)).title, "Delta");
  assert.equal((await tabView(tab2)).title, "Alpha");
  ok("POST /api/select moves the terminal's question and no tab");

  // Next in tab 2 moves tab 2 (and its URL) only.
  await evaluate(`document.getElementById('next').click(), true`, tab2);
  await shows("Bravo", tab2);
  v2 = await tabView(tab2);
  assert.equal(v2.search, "?q=q-402");
  assert.equal(v2.doc, "Bravo — FastHTML Ask");
  assert.equal(v2.pos, "2/4");
  assert.deepEqual(await tabView(tab1), v1);
  assert.equal((await stateOf()).current.id, "q-403");
  ok("Next in one tab moves that tab and its ?q= only; the other tab and the terminal stay");

  // Send in tab 2: it moves on; tab 1 and the terminal stay, tab 1's counts update live.
  await evaluate(`(() => { ${FD}.querySelector('[name=note]').value = 'tab2-note';
    ${FD}.querySelector('[data-ah-submit]').click(); return true; })()`, tab2);
  await shows("Alpha", tab2);
  assert.equal((await tabView(tab2)).search, "?q=q-401");
  await waitFor(`document.getElementById('pending').textContent === '3 pending · 1 sending'`, "tab 1's counts, live", 8000, tab1);
  assert.equal((await tabView(tab1)).title, "Delta");
  assert.equal((await stateOf()).current.id, "q-403");
  const noUndo = (sid) => evaluate(`({ el: !!document.getElementById('undo'),
    buttons: Array.from(document.querySelectorAll('button')).filter(b => /undo/i.test(b.textContent) && b.offsetParent !== null).length,
    held: document.getElementById('held').classList.contains('on') })`, sid);
  assert.deepEqual(await noUndo(tab2), { el: false, buttons: 0, held: false });
  assert.deepEqual(await noUndo(tab1), { el: false, buttons: 0, held: false });
  ok("Send in one tab moves it on; the other tab keeps its question and sees the counts live; no Undo button anywhere");

  // Prev in tab 2: the held question, its countdown ticking, Cancel send with the draft.
  await evaluate(`document.getElementById('prev').click(), true`, tab2);
  await waitFor(`document.getElementById('title').textContent === 'Bravo' && document.getElementById('held').classList.contains('on')`,
                "Prev back to the held question", 8000, tab2);
  const secs = () => evaluate(`(/in (\\d+) s/.exec(document.getElementById('held-text').textContent) || [])[1]`, tab2);
  const s0 = Number(await secs());
  await sleep(2100);
  const s1 = Number(await secs());
  assert.ok(s0 >= 3 && s1 < s0 && s1 >= 1, `the countdown ticks down live: ${s0} → ${s1}`);
  await waitFor(`${FD} && ${FD}.querySelector('[name=note]') && ${FD}.querySelector('[name=note]').value === 'tab2-note'`,
                "the held answer shown", 8000, tab2);
  await evaluate(`document.getElementById('cancel-send').click(), true`, tab2);
  await waitFor(`!document.getElementById('held').classList.contains('on') && !/sending/.test(document.getElementById('pending').textContent)`,
                "cancelled", 8000, tab2);
  await waitFor(`${FD}.querySelector('[name=note]').value === 'tab2-note' && !${FD}.querySelector('[name=note]').readOnly`,
                "the draft restored, editable", 8000, tab2);
  assert.equal(existsSync(join(state4, "answers", "q-402.json")), false);
  assert.equal((await stateOf()).current.id, "q-403");
  ok("Prev lands on the held question with its countdown ticking live; Cancel send restores the draft");

  // An in-place edit of Delta reloads tab 1 only.
  writeFileSync(join(state4, "queue", "q-404", "index.html"), kitHead + "<h1>Delta</h1><p id=ver>Version two</p>" +
    "<form class=ah-stack><label for=note>Note</label><input id=note type=text name=note value=''>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  const rq = join(state4, "queue", "q-404", "request.json");
  writeFileSync(rq, JSON.stringify({ ...JSON.parse(readFileSync(rq, "utf8")), revision: 2 }));
  await waitFor(`${FD} && ${FD}.getElementById('ver') && ${FD}.getElementById('ver').textContent === 'Version two' &&
                 document.getElementById('updated').textContent === 'Updated (rev 2)'`, "tab 1 reloaded in place", 10000, tab1);
  assert.equal(await evaluate(`document.getElementById('updated').hidden`, tab2), true);
  assert.equal((await tabView(tab2)).title, "Bravo");
  ok("an on-disk edit reloads the tab showing that question; the other tab is undisturbed");

  // FHA-AREQ15: Bravo sent from tab 2; its notify hook fails after the window;
  // both tabs — on Delta and on Alpha — show the error.
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`, tab2);
  await shows("Alpha", tab2);
  const errOn = (sid) => evaluate(`(() => { const e = document.getElementById('srv-error');
    return e.classList.contains('on') ? { text: document.getElementById('srv-error-text').textContent,
      bg: getComputedStyle(e).backgroundColor, color: getComputedStyle(e).color } : null; })()`, sid);
  await waitFor(`document.getElementById('srv-error').classList.contains('on')`, "the error on tab 1", 15000, tab1);
  await waitFor(`document.getElementById('srv-error').classList.contains('on')`, "the error on tab 2", 8000, tab2);
  const e1 = await errOn(tab1), e2 = await errOn(tab2);
  assert.match(e1.text, /^⚠ Notification for q-402 failed/);
  assert.equal(e2.text, e1.text);
  const okBg = await evaluate(`getComputedStyle(document.getElementById('bar')).backgroundColor`, tab1);
  assert.notEqual(e1.bg, okBg);
  assert.equal(e1.bg, await evaluate(`getComputedStyle(document.getElementById('offline')).backgroundColor`, tab1)); // the danger colour
  assert.equal((await tabView(tab1)).title, "Delta");
  assert.equal((await tabView(tab2)).title, "Alpha");
  assert.ok(existsSync(join(state4, "answers", "q-402.json")));
  // Dismiss in tab 2 only; a newer error shows again there.
  await evaluate(`document.getElementById('srv-error-dismiss').click(), true`, tab2);
  assert.equal(await errOn(tab2), null);
  await sleep(1200);
  assert.equal(await errOn(tab2), null);
  assert.notEqual(await errOn(tab1), null);
  writeFileSync(join(state4, "session-priorities.json"), "{not json");
  await waitFor(`document.getElementById('srv-error').classList.contains('on') &&
                 /session-priorities\.json/.test(document.getElementById('srv-error-text').textContent)`, "a newer error, tab 2", 8000, tab2);
  await waitFor(`/session-priorities\.json/.test(document.getElementById('srv-error-text').textContent)`, "a newer error, tab 1", 8000, tab1);
  ok("a failed hook for a question answered in one tab shows in the error colour on both tabs; Dismiss is per tab; a newer error shows again");

  // A third tab from a terminal link to an answered question.
  const tab3 = await newTab();
  await send("Page.navigate", { url: url4 + "question/q-400" }, tab3);
  await waitFor(`document.getElementById('missing').classList.contains('on') &&
    document.getElementById('record-banner').classList.contains('answered')`, "the already-answered banner", 8000, tab3);
  const m = await evaluate(`({ search: location.search, text: document.getElementById('missing-text').textContent,
    t: document.getElementById('missing-title').textContent, title: document.getElementById('title').textContent,
    pos: document.getElementById('pos').textContent, frame: document.getElementById('frame').style.display,
    doc: document.title })`, tab3);
  assert.equal(m.search, "?q=q-400");
  assert.match(m.text, /^This question was answered at .+\.$/);
  assert.equal(m.t, "“Old one” · q-400");
  assert.equal(m.title, "Old one");
  assert.equal(m.doc, "Old one — FastHTML Ask");
  assert.match(m.pos, /^—\/\d$/);
  // Since FHA-M15 the answered question's page is shown too, read-only.
  assert.equal(m.frame, "block");
  await sleep(500);
  assert.equal(await evaluate(`location.search`, tab3), "?q=q-400");   // it did not jump away by itself
  await evaluate(`document.getElementById('missing-next').click(), true`, tab3);
  await shows("Alpha", tab3);
  assert.equal(await evaluate(`location.search`, tab3), "?q=q-401");
  ok("/question/<answered> redirects to ?q=, says it was answered and when, and Next pending question goes to the top one");
  await stopApp(a4);

  // --- FHA-M13: files open by default, wrapped lines, whole file names ----
  const state5 = join(root, "state5");
  const q5 = (id, title, at, files = []) => {
    const dir = join(state5, "queue", id);
    mkdirSync(join(dir, "files"), { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      asker: "host-f:w1", ah_session_id: "s-5", html_entry: "index.html",
      referenced_files: files.map((f) => ({ id: f.name, label: f.label, kind: "file", src: "files/" + f.name,
        ...(f.lines ? { lines: f.lines } : {}) })) }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1>" +
      "<form class=ah-stack><label for=note>Note</label><input id=note type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
    for (const f of files) if (f.text !== undefined) writeFileSync(join(dir, "files", f.name), f.text);
  };
  const longLabel = "/very/deeply/nested/workspace/directory/structure/that/exceeds/drawer/width/my-important-target-file.nim";
  const longLine = Array.from({ length: 33 }, (_, i) => "word" + String(i).padStart(3, "0")).join(" ").padEnd(300, "x");
  assert.equal(longLine.length, 300);
  q5("q-501", "Files one", "2026-12-16T15:01:00Z", [
    { name: "f-00-gone", label: "notes/gone.md" },                                  // listed, not on disk
    { name: "f-01-long", label: longLabel, lines: [2, 2], text: "short line\n" + longLine + "\nlast line\n" }]);
  q5("q-502", "Files two", "2026-12-16T15:02:00Z", [
    { name: "f-11-other", label: "src/other.nim", text: "other file line 1\n" }]);
  q5("q-503", "No files", "2026-12-16T15:03:00Z");
  const a5 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state5,
    "--undo-window-secs", "6"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a5);
  const url5 = await firstLine(a5.stdout, /(http:\/\/\S+)/, 10000);
  const tab5 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab5);
  await open(url5, "q-501", tab5);
  await shows("Files one", tab5);
  await waitFor(`document.getElementById('files').classList.contains('on') &&
                 document.querySelector('#file-list button.sel') && document.querySelector('#file-view #L3')`,
                "the drawer is open at the first available file", 8000, tab5);
  const d5 = await evaluate(`({ sel: document.querySelector('#file-list button.sel').getAttribute('data-src'),
    gone: document.querySelector('#file-list button[data-src="files/f-00-gone"]').disabled,
    pressed: document.getElementById('files-toggle').getAttribute('aria-pressed'),
    l1: document.querySelector('#L1 .tx').textContent, l2: document.querySelector('#L2 .tx').textContent,
    hl: Array.from(document.querySelectorAll('#file-view .ln.hl')).map(r => r.id),
    meta: document.getElementById('file-meta').textContent,
    metaBase: document.querySelector('#file-meta b .base').textContent,
    drawer: Math.round(document.getElementById('files').getBoundingClientRect().width) })`, tab5);
  assert.equal(d5.sel, "files/f-01-long");
  assert.equal(d5.gone, true);
  assert.equal(d5.pressed, "true");
  assert.equal(d5.l1, "short line");
  assert.equal(d5.l2, longLine);
  assert.deepEqual(d5.hl, ["L2"]);
  assert.ok(d5.meta.startsWith(longLabel), d5.meta);
  assert.equal(d5.metaBase, "my-important-target-file.nim");
  assert.ok(d5.drawer < 520, "the drawer is narrow: " + d5.drawer);
  ok("a question with files opens with the drawer on at its first available file, without a click");

  const wrapView = () => evaluate(`(() => { const v = document.getElementById('file-view');
    const r1 = document.getElementById('L1').getBoundingClientRect(), r2 = document.getElementById('L2').getBoundingClientRect();
    const no = document.querySelector('#L2 .no').getBoundingClientRect();
    const rg = document.createRange(); rg.selectNodeContents(document.querySelector('#L2 .tx').firstChild);
    const rects = Array.from(rg.getClientRects());
    return { one: r1.height, two: r2.height, sw: v.scrollWidth, cw: v.clientWidth,
             minLeft: Math.min(...rects.map(r => r.left)), gutter: no.right, rows: rects.length,
             noH: no.height, hlBg: getComputedStyle(document.getElementById('L2')).backgroundColor,
             pressed: document.getElementById('file-wrap').getAttribute('aria-pressed') }; })()`, tab5);
  let w = await wrapView();
  assert.ok(w.two > w.one * 1.5, "the long line wraps: " + JSON.stringify(w));
  assert.ok(w.sw <= w.cw + 1, "no horizontal overflow: " + JSON.stringify(w));
  assert.ok(w.minLeft >= w.gutter, "continuation rows stay right of the gutter: " + JSON.stringify(w));
  assert.ok(w.noH >= w.two - 1, "the gutter spans the wrapped row");
  assert.notEqual(w.hlBg, "rgba(0, 0, 0, 0)");                // the range highlight on the wrapped row
  assert.equal(w.pressed, "true");
  await evaluate(`document.getElementById('file-wrap').click(), true`, tab5);
  w = await wrapView();
  assert.ok(w.sw > w.cw, "unwrapped: horizontal overflow " + JSON.stringify(w));
  assert.ok(w.two < w.one * 1.5, "unwrapped: one row");
  assert.equal(w.pressed, "false");
  await evaluate(`document.getElementById('file-wrap').click(), true`, tab5);
  w = await wrapView();
  assert.ok(w.two > w.one * 1.5 && w.sw <= w.cw + 1, "wrapped again: " + JSON.stringify(w));
  assert.equal(w.pressed, "true");
  ok("a 300-character line wraps right of the gutter with no horizontal scroll; the Wrap chip turns it off and on");

  const names = await evaluate(`(() => { const b = document.querySelector('#file-list button[data-src="files/f-01-long"]');
    const base = b.querySelector('.base'), dir = b.querySelector('.dir'), kind = b.querySelector('.kind');
    const br = b.getBoundingClientRect(), rr = base.getBoundingClientRect(), kr = kind.getBoundingClientRect();
    return { base: base.textContent, dir: dir.textContent, title: b.title,
             baseLeft: rr.left, baseRight: rr.right, btnLeft: br.left, btnRight: br.right, kindRight: kr.right,
             baseSW: base.scrollWidth, baseCW: base.clientWidth,
             dirSW: dir.scrollWidth, dirCW: dir.clientWidth, dirEllipsis: getComputedStyle(dir).textOverflow }; })()`, tab5);
  assert.equal(names.base, "my-important-target-file.nim");
  assert.equal(names.dir + names.base, longLabel);
  assert.equal(names.title, longLabel);
  assert.ok(names.dirSW > names.dirCW, "the directory is cut: " + JSON.stringify(names));       // vacuity guard
  assert.equal(names.dirEllipsis, "ellipsis");
  assert.ok(names.baseSW <= names.baseCW, "the file name is not clipped: " + JSON.stringify(names));
  assert.ok(names.baseLeft >= names.btnLeft && names.baseRight <= names.btnRight + 1, "the file name is inside the entry");
  assert.ok(names.kindRight <= names.btnRight + 1, "the kind is inside the entry");
  ok("the file name stays whole in a narrow list; the long directory before it is cut with an ellipsis");

  // × closes it; pushed states for the same question (a new arrival, an
  // asker's reply that refetches the question) do not open it again.
  await evaluate(`document.getElementById('files-close').click(), true`, tab5);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`, tab5), false);
  q5("q-509", "Late", "2026-12-16T15:09:00Z");
  await waitFor(`document.getElementById('pending').textContent === '4 pending'`, "the arrival pushed", 8000, tab5);
  writeFileSync(join(state5, "queue", "q-501", "comments.jsonl"),
    JSON.stringify({ id: "c-agent-5", ts: "2026-12-16T15:10:00.000Z", author: "agent", text: "See the long file." }) + "\n");
  await waitFor(`document.querySelector('#thread .msg.agent .text') && document.querySelector('#thread .msg.agent .text').textContent === 'See the long file.'`,
                "the reply pushed and the question refetched", 8000, tab5);
  await sleep(700);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`, tab5), false);
  assert.equal(await evaluate(`document.getElementById('files-toggle').getAttribute('aria-pressed')`, tab5), "false");
  await evaluate(`document.getElementById('files-toggle').click(), true`, tab5);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`, tab5), true);
  await evaluate(`document.getElementById('files-close').click(), true`, tab5);
  ok("× keeps the drawer closed across pushed states for that question; the Files chip opens it again");

  await evaluate(`document.getElementById('next').click(), true`, tab5);
  await shows("Files two", tab5);
  await waitFor(`document.getElementById('files').classList.contains('on') &&
                 document.querySelector('#file-list button.sel[data-src="files/f-11-other"]') &&
                 document.querySelector('#file-view #L1 .tx') && document.querySelector('#file-view #L1 .tx').textContent === 'other file line 1'`,
                "the next question's first file, open", 8000, tab5);
  await evaluate(`document.getElementById('next').click(), true`, tab5);
  await shows("No files", tab5);
  assert.equal(await evaluate(`document.getElementById('files-toggle').hidden`, tab5), true);
  assert.equal(await evaluate(`document.getElementById('files').classList.contains('on')`, tab5), false);
  ok("Next opens the drawer at the next question's first file; a question without files shows none");
  await stopApp(a5);

  // --- FHA-M10 / FHA-M11: an empty choice is refused in the shell ---------
  // §4.4: the shell checks the server's rule before it posts and shows the
  // reason in its notice. The notice tells the two apart: the shell's own
  // refusal is the bare reason, while a post the server refuses reads
  // "Send failed: <reason>".
  const EMPTY = "nothing chosen: pick an option, write another answer or add a comment";
  const state6 = join(root, "state6");
  const q6 = (id, title, at, extra, html) => {
    const dir = join(state6, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, created_at: at, asker: "host-g:w1",
      ah_session_id: "s-6", ...(html ? { html_entry: "index.html" } : {}), ...extra }));
    if (html) writeFileSync(join(dir, "index.html"), html);
  };
  q6("q-601", "Pick one", "2026-12-17T10:01:00Z", { type: "options", options: ["Merge", "Hold"] });
  q6("q-602", "Marked", "2026-12-17T10:02:00Z", { type: "custom_form" }, kitHead +
    "<h1>Marked</h1><form class=ah-stack><div class=ah-stack data-ah-choice>" +
    "<label><input type=radio name=answer value=Merge> Merge</label>" +
    "<label><input type=radio name=answer value=Hold> Hold</label>" +
    "<label for=other>Other</label><input id=other type=text name=answer_other value=''></div>" +
    "<label for=note>Note</label><input id=note type=text name=note value=''>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  q6("q-603", "Unmarked", "2026-12-17T10:03:00Z", { type: "custom_form" }, kitHead +
    "<h1>Unmarked</h1><form class=ah-stack>" +
    "<label><input type=radio name=answer value=Merge> Merge</label>" +
    "<label for=other3>Other</label><input id=other3 type=text name=answer_other value=''>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  const a6 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state6,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a6);
  const url6 = await firstLine(a6.stdout, /(http:\/\/\S+)/, 10000);
  const tab6 = await newTab();
  const notice6 = () => evaluate(`document.getElementById('notice').textContent`, tab6);
  const sending6 = () => evaluate(`/sending/.test(document.getElementById('pending').textContent)`, tab6);
  const submit6 = (comment) => evaluate(`(() => { document.getElementById('comment').value = ${JSON.stringify(comment)};
    ${FD}.querySelector('[data-ah-submit]').click(); return true; })()`, tab6);

  await open(url6, "q-601", tab6);
  await shows("Pick one", tab6);
  assert.deepEqual(await evaluate(`(() => { const r = ${FD}.querySelectorAll('input[type=radio], input[type=checkbox]');
    return { controls: r.length, picked: Array.from(r).some(x => x.checked) }; })()`, tab6).then((x) => x.controls > 0 && !x.picked), true);
  await submit6("");
  await waitFor(`document.getElementById('notice').textContent === ${JSON.stringify(EMPTY)}`, "the shell's own refusal", 8000, tab6);
  assert.equal(await evaluate(`document.getElementById('notice').className`, tab6), "error");
  await sleep(300);
  assert.equal(await sending6(), false);
  assert.equal(await evaluate(`document.getElementById('title').textContent`, tab6), "Pick one");
  ok("FHA-M10: Send with nothing chosen and no comment shows the reason in the notice and posts nothing");
  await submit6("ask the owner");
  await waitFor(`/sending/.test(document.getElementById('pending').textContent)`, "held with a comment", 8000, tab6);
  assert.notEqual(await notice6(), EMPTY);
  ok("FHA-M10: the same empty choice with a comment is held");

  await open(url6, "q-602", tab6);
  await shows("Marked", tab6);
  assert.equal(await evaluate(`${FD}.querySelector('[data-ah-choice]') !== null`, tab6), true);
  // The unmarked note is filled: it is not part of the choice.
  await evaluate(`(() => { ${FD}.getElementById('note').value = 'remember'; return true; })()`, tab6);
  await submit6("");
  await waitFor(`document.getElementById('notice').textContent === ${JSON.stringify(EMPTY)}`, "refused on a marked page", 8000, tab6);
  await sleep(300);
  assert.equal(await evaluate(`/2 sending/.test(document.getElementById('pending').textContent)`, tab6), false);
  ok("FHA-M11: a marked custom_form page with nothing chosen is refused in the shell, an unmarked field not counting");
  await evaluate(`(() => { ${FD}.querySelector('input[value=Hold]').checked = true; return true; })()`, tab6);
  await submit6("");
  await waitFor(`/2 sending/.test(document.getElementById('pending').textContent)`, "a pick is held", 8000, tab6);
  ok("FHA-M11: the same page with a pick is held");

  await open(url6, "q-603", tab6);
  await shows("Unmarked", tab6);
  await submit6("");
  await waitFor(`/3 sending/.test(document.getElementById('pending').textContent)`, "an unmarked page is held", 8000, tab6);
  assert.notEqual(await notice6(), EMPTY);
  ok("an unmarked custom_form page with every field empty is held, as before (negative control)");
  await stopApp(a6);

  // --- FHA-M15: go to a question by id; a question that is not pending --
  const state7 = join(root, "state7");
  const q7 = (sub, id, title, at, extra = {}) => {
    const dir = join(state7, sub, id);
    mkdirSync(join(dir, "files"), { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      asker: "host-g:" + id, ah_session_id: "s-" + id, html_entry: "index.html",
      referenced_files: [{ id: "f-plan", label: "docs/plan.md", src: "files/plan.md", lines: [2, 2] }], ...extra }));
    writeFileSync(join(dir, "files", "plan.md"), "# Plan\nthe plan of " + id + "\n");
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1>" +
      "<form class=ah-stack><fieldset data-ah-choice>" +
      "<label><input type=radio name=answer value=rolling> Rolling</label>" +
      "<label><input type=radio name=answer value=blue-green> Blue-green</label>" +
      "<label for=other>Other</label><input id=other type=text name=answer_other></fieldset>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  };
  const G1 = "q-20261218T050000-aaaaaa", G2 = "q-20261218T050100-bbbbbb";
  const GA = "q-20261218T040000-cccccc", GW = "q-20261218T030000-dddddd", GX = "q-20991231T000000-ffffff";
  q7("queue", G1, "Golf one", "2026-12-18T05:00:00Z");
  q7("queue", G2, "Golf two", "2026-12-18T05:01:00Z");
  q7("queue", GA, "Golf answered", "2026-12-18T04:00:00Z");
  mkdirSync(join(state7, "answers"), { recursive: true });
  writeFileSync(join(state7, "answers", GA + ".json"), JSON.stringify({ id: GA,
    answered_at: "2026-12-18T03:26:00.000Z", surface: "tui",
    response: { answer: "blue-green", answer_other: "after the freeze" },
    values: { answer: "blue-green", answer_other: "after the freeze" }, comment: "ship it friday", revision: 1 }));
  q7("withdrawn", GW, "Golf withdrawn", "2026-12-18T03:00:00Z");
  writeFileSync(join(state7, "events.jsonl"), JSON.stringify({ ts: "2026-12-18T03:30:00Z", event: "question.withdrawn",
    id: GW, detail: { note: "asked the wrong team" } }) + "\n");
  const a7 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state7,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a7);
  const url7 = await firstLine(a7.stdout, /(http:\/\/\S+)/, 10000);
  const tab7 = await newTab();
  const goto7 = (text) => evaluate(`(() => { const b = document.getElementById('goto-id'); b.value = ${JSON.stringify(text)};
    document.getElementById('goto-go').click(); return true; })()`, tab7);
  const state7Of = () => fetch(url7 + "api/state").then((r) => r.json());
  await open(url7, G1, tab7);
  await shows("Golf one", tab7);
  const current7 = (await state7Of()).current.id;
  assert.equal(await evaluate(`document.getElementById('goto-id').placeholder`, tab7), "Find: id, #tag, session…");
  // A pending id, with the whitespace and backticks of a paste: interactive.
  await goto7("  `" + G2 + "`  ");
  await shows("Golf two", tab7);
  assert.equal(await evaluate(`location.search`, tab7), "?q=" + G2);
  assert.equal(await evaluate(`document.getElementById('record-banner').classList.contains('on')`, tab7), false);
  assert.equal(await evaluate(`${FD}.querySelector('[data-ah-submit]').disabled`, tab7), false);
  assert.equal((await state7Of()).current.id, current7);
  ok("FHA-M15: the top-bar box goes to a pending question (a pasted id in backticks), interactive; nothing else moves");

  // A whole URL naming an answered question, in quotes.
  await goto7('"' + url7 + "?q=" + GA + '"');
  await waitFor(`document.getElementById('record-banner').classList.contains('answered')`, "the answered banner", 8000, tab7);
  const rec = await evaluate(`({ banner: document.getElementById('record-banner').textContent,
    card: document.getElementById('answer-card').textContent, search: location.search,
    missing: document.getElementById('missing-text').textContent,
    foot: getComputedStyle(document.getElementById('foot')).display })`, tab7);
  assert.match(rec.banner, /^✓ ALREADY ANSWERED · .+ \(tui\)$/);
  assert.match(rec.card, /Recorded Answer/);
  assert.match(rec.card, /blue-green/);
  assert.match(rec.card, /after the freeze/);
  assert.match(rec.card, /ship it friday/);
  assert.equal(rec.search, "?q=" + GA);
  assert.match(rec.missing, /^This question was answered at .+\.$/);
  assert.equal(rec.foot, "none");
  // Its page, read-only, with the recorded pick; its files.
  await waitFor(`${FD} && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === 'Golf answered' &&
    ${FD}.querySelector('input[value="blue-green"]').checked`, "the page with the recorded pick", 8000, tab7);
  assert.equal(await evaluate(`${FD}.querySelector('[data-ah-submit]').disabled && ${FD}.querySelector('input[value=rolling]').disabled`, tab7), true);
  assert.equal(await evaluate(`${FD}.getElementById('other').value`, tab7), "after the freeze");
  await waitFor(`document.getElementById('files').classList.contains('on') &&
    /the plan of ${GA}/.test(document.getElementById('file-view').textContent)`, "its referenced file", 8000, tab7);
  assert.equal((await state7Of()).current.id, current7);
  ok("FHA-M15: a pasted URL of an answered question: ALREADY ANSWERED, the recorded answer, its page read-only with the pick, its files");

  await goto7(GW);
  await waitFor(`document.getElementById('record-banner').classList.contains('withdrawn')`, "the withdrawn banner", 8000, tab7);
  assert.match(await evaluate(`document.getElementById('record-banner').textContent`, tab7), /^⊘ WITHDRAWN/);
  assert.match(await evaluate(`document.getElementById('answer-card').textContent`, tab7), /asked the wrong team/);
  await goto7(url7.replace(/\/$/, "") + "/question/" + GX);
  await waitFor(`document.getElementById('record-banner').classList.contains('not_found')`, "the not-found banner", 8000, tab7);
  assert.equal(await evaluate(`document.getElementById('record-banner').textContent`, tab7), "✗ QUESTION NOT FOUND: " + GX);
  assert.equal(await evaluate(`getComputedStyle(document.getElementById('frame')).display`, tab7), "none");
  // Not an id at all: an inline error, the tab stays where it is.
  await goto7("hello world!");
  assert.equal(await evaluate(`document.getElementById('notice').className`, tab7), "error");
  assert.match(await evaluate(`document.getElementById('notice').textContent`, tab7), /^No question matches: hello world!/);
  assert.equal(await evaluate(`document.getElementById('goto-id').classList.contains('bad')`, tab7), true);
  assert.equal(await evaluate(`location.search`, tab7), "?q=" + GX);
  assert.equal((await state7Of()).current.id, current7);
  ok("FHA-M15: withdrawn and unknown ids show their banner; text that names no id is an inline error");

  // --- one event stream for every tab of a browser (2026-12-18) ----------
  // Chromium opens at most 6 HTTP/1.1 connections per origin; a stream per
  // tab left a 7th tab hanging. Eight tabs at once, then a live change.
  const manyTabs = async (base, n, ids) => {
    const tabs = [];
    for (let i = 0; i < n; i++) {
      const t = await newTab();
      await open(base, ids[i % ids.length], t);
      tabs.push(t);
    }
    return tabs;
  };
  const leaders = async (tabs) => {
    let n = 0;
    for (const t of tabs) if (await evaluate(`!!(window.__ahSse && window.__ahSse.leader)`, t)) n++;
    return n;
  };
  const t8 = await manyTabs(url7, 8, [G1, G2]);
  for (let i = 0; i < t8.length; i++) {
    await waitFor(`document.getElementById('title').textContent === ${JSON.stringify(i % 2 ? "Golf two" : "Golf one")} &&
      document.getElementById('conn').className === 'ok'`, "tab #" + (i + 1) + " loaded and connected", 6000, t8[i]);
  }
  // tab7 (the go-to case's) is on the same server: nine tabs, one stream.
  const all9 = [tab7, ...t8];
  assert.equal(await leaders(all9), 1, "exactly one tab holds the stream");
  assert.equal(await evaluate(`typeof navigator.locks`, t8[7]), "object");
  // A new question arrives: every tab, the 8th included, counts it live.
  q7("queue", "q-20261218T060000-eeeeee", "Golf new", "2026-12-18T06:00:00Z");
  for (const t of all9) await waitFor(`document.getElementById('pending').textContent === '3 pending'`, "live in every tab", 8000, t);
  ok("FHA-M15: eight tabs at once all load and update live over one shared event stream (Web Locks leader)");
  // The leader closes: another tab takes the stream over, updates still arrive.
  let lead = null;
  for (const t of all9) if (await evaluate(`!!window.__ahSse.leader`, t)) lead = t;
  const { targetInfo: leadInfo } = await send("Target.getTargetInfo", {}, lead);
  await send("Target.closeTarget", { targetId: leadInfo.targetId });
  const rest8 = all9.filter((t) => t !== lead);
  await sleep(300);
  q7("queue", "q-20261218T060100-ffffff", "Golf newer", "2026-12-18T06:01:00Z");
  for (const t of rest8) await waitFor(`document.getElementById('pending').textContent === '4 pending'`, "live after the leader left", 10000, t);
  assert.equal(await leaders(rest8), 1, "one tab took the stream over");
  ok("FHA-M15: when the leading tab closes another takes the stream over; updates keep arriving");
  await stopApp(a7);

  // Without Web Locks (plain http to another host is not a secure context):
  // the heartbeat election, the same eight tabs.
  const state8 = join(root, "state8");
  for (let i = 0; i < 3; i++) {
    const id = "q-80" + i, dir = join(state8, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title: "Hotel " + i, type: "custom_form",
      created_at: "2026-12-18T05:0" + i + ":00Z", asker: "h:" + id, html_entry: "index.html" }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>Hotel " + i + "</h1><button data-ah-submit>Send</button></body></html>");
  }
  const a8 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state8,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a8);
  const url8 = await firstLine(a8.stdout, /(http:\/\/\S+)/, 10000);
  const noLocks = [];
  for (let i = 0; i < 8; i++) {
    const t = await newTab();
    await send("Page.addScriptToEvaluateOnNewDocument", { source:
      "Object.defineProperty(Navigator.prototype, 'locks', { get() { return undefined; }, configurable: true });" }, t);
    await open(url8, "q-80" + (i % 3), t);
    noLocks.push(t);
  }
  for (let i = 0; i < noLocks.length; i++) {
    await waitFor(`document.getElementById('title').textContent === 'Hotel ${i % 3}' &&
      document.getElementById('conn').className === 'ok'`, "heartbeat tab #" + (i + 1) + " loaded and connected", 8000, noLocks[i]);
  }
  assert.equal(await evaluate(`typeof navigator.locks`, noLocks[7]), "undefined");
  await sleep(1000);
  assert.equal(await leaders(noLocks), 1, "exactly one tab holds the stream (heartbeat election)");
  const dir8 = join(state8, "queue", "q-803");
  mkdirSync(dir8, { recursive: true });
  writeFileSync(join(dir8, "request.json"), JSON.stringify({ id: "q-803", title: "Hotel 3", type: "custom_form",
    created_at: "2026-12-18T05:09:00Z", asker: "h:q-803", html_entry: "index.html" }));
  writeFileSync(join(dir8, "index.html"), kitHead + "<h1>Hotel 3</h1><button data-ah-submit>Send</button></body></html>");
  for (const t of noLocks) await waitFor(`document.getElementById('pending').textContent === '4 pending'`, "live in every heartbeat tab", 8000, t);
  ok("FHA-M15: without Web Locks the tabs elect one leader by heartbeat; all eight load and update live");
  await stopApp(a8);

  // --- FHA-M17: a phone (FHA-AREQ21, §5.6) -------------------------------
  // A 390x844 phone (mobile emulation, touch, the viewport meta honoured),
  // then a 375x812 one; real taps (Input.dispatchTouchEvent) at the centre of
  // what is drawn, so a control covered by another is not hit.
  const state9 = join(root, "state9");
  const q9 = (id, title, at, extra, html, files = []) => {
    const dir = join(state9, "queue", id);
    mkdirSync(join(dir, "files"), { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, created_at: at, asker: "host-p:w1",
      ah_session_id: "s-9", ...(html ? { html_entry: "index.html" } : {}), ...extra,
      referenced_files: files.map((f) => ({ id: f.name, label: f.label, kind: "file", src: "files/" + f.name })) }));
    if (html) writeFileSync(join(dir, "index.html"), html);
    for (const f of files) writeFileSync(join(dir, "files", f.name), f.text);
  };
  const longLine9 = Array.from({ length: 40 }, (_, i) => "token" + i).join(" ").padEnd(320, "y");
  q9("q-901", "Phone pick", "2026-12-18T09:01:00Z", { type: "options", options: ["Merge", "Hold"],
    prompt: "Merge the retry branch now, or hold it until the soak test ends?" }, null, [
    { name: "f-91-plan", label: "docs/very/long/directory/name/for/a/phone/screen/plan.md",
      text: "plan line 1\n" + longLine9 + "\nplan line 3\n" },
    { name: "f-92-notes", label: "notes.txt", text: "notes line 1\n" }]);
  const wideCells = Array.from({ length: 10 }, (_, i) => "<td>column-" + i + "-with-a-long-unbroken-value</td>").join("");
  q9("q-902", "Phone wide", "2026-12-18T09:02:00Z", { type: "custom_form" }, kitHead +
    "<h1>Phone wide</h1><table><tr>" + wideCells + "</tr><tr>" + wideCells + "</tr></table>" +
    "<pre id=wide>" + "x".repeat(400) + "</pre>" +
    "<form class=ah-stack><label for=n9>Name</label><input id=n9 type=text name=name value=''>" +
    "<label for=t9>Why</label><textarea id=t9 name=why></textarea>" +
    "<label for=s9>Size</label><select id=s9 name=size><option>small</option><option>large</option></select>" +
    "<label><input type=checkbox name=ok> OK</label><label><input type=radio name=r value=a> A</label>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  // A generated question page with long option text and code spans.
  const longOpt9 = "Rebuild the application from the latest commit, then restart it so that every open page reloads with the new stylesheet and layout";
  const code9 = "<code>/var/tmp/example/queue/q-0001/long-directory-name/index.html</code>";
  q9("q-904", "Phone options", "2026-12-18T09:04:00Z", { type: "custom_form" }, kitHead.replace("<meta charset=utf-8>",
    "<meta charset=utf-8><meta name=viewport content=\"width=device-width, initial-scale=1\">") +
    "<section class=ah-stack><h1>Phone options</h1><form><fieldset class=ah-card><legend>Pick</legend>" +
    "<div class=ah-stack data-ah-choice>" +
    "<label><input type=radio name=a value=one> <strong>One</strong> - " + longOpt9 + " " + code9 + "</label>" +
    "<label><input type=radio name=a value=two> <strong>Two</strong> - " + longOpt9 + "</label></div></fieldset>" +
    "<fieldset class=ah-card><legend>Many</legend><div class=ah-stack data-ah-choice>" +
    "<label><input type=checkbox name=b value=x> <strong>The app</strong> - rebuild " + code9 + " and " + code9 + "</label>" +
    "<label><input type=checkbox name=b value=y> <strong>Short</strong></label></div></fieldset>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></section></body></html>");
  // The bars: a long title and session, six messages, a wide fieldset.
  const title905 = "Phone bars: a question title far too long for one row of a phone screen";
  const label905 = "host-p:a-long-window-name@lead-manager";
  q9("q-905", title905, "2026-12-18T09:05:00Z", { type: "custom_form", asker: label905 }, kitHead.replace("<meta charset=utf-8>",
    "<meta charset=utf-8><meta name=viewport content=\"width=device-width, initial-scale=1\">") +
    "<h1>Phone bars</h1><form class=ah-stack><fieldset class=ah-card><legend>Wide</legend>" +
    "<pre id=fspre>" + "z".repeat(300) + "</pre><table><tr>" + wideCells + "</tr></table>" +
    "<label><input type=radio name=c value=a> A</label></fieldset>" +
    "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  writeFileSync(join(state9, "queue", "q-905", "comments.jsonl"), Array.from({ length: 6 }, (_, i) =>
    JSON.stringify({ id: "c-905-" + i, ts: "2026-12-18T09:06:0" + i + "Z", author: "agent",
      text: "message " + i + " about this question" })).join("\n") + "\n");
  q9("q-903", "Phone three", "2026-12-18T09:03:00Z", { type: "options", options: ["Yes", "No"] }, null, [
    { name: "f-93-other", label: "src/other.nim", text: "other line 1\n" }]);
  const a9 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state9,
    "--undo-window-secs", "15"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a9);
  const url9 = await firstLine(a9.stdout, /(http:\/\/\S+)/, 10000);
  const tab9 = await newTab();
  const phone = async (width, height) => {
    await send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 3, mobile: true }, tab9);
    await send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 }, tab9);
  };
  await phone(390, 844);
  // A tap at the centre of the element `expr` names (in the frame when
  // `inFrame`), scrolled into view first; in the shell the element drawn
  // there must be it (or inside it).
  const tap = async (expr, inFrame = false) => {
    const c = await evaluate(`(() => { const el = (${expr}); if (!el) return null;
      el.scrollIntoView({ block: 'center' });
      const r = el.getBoundingClientRect(), fr = document.getElementById('frame').getBoundingClientRect();
      const x = r.left + r.width / 2 + (${inFrame} ? fr.left : 0), y = r.top + r.height / 2 + (${inFrame} ? fr.top : 0);
      const hit = document.elementFromPoint(x, y);
      return { x, y, hit: ${inFrame} ? hit === document.getElementById('frame') : (hit === el || el.contains(hit)) }; })()`, tab9);
    assert.ok(c, "nothing to tap: " + expr);
    assert.ok(c.hit, "something else is drawn over " + expr);
    await send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: c.x, y: c.y }] }, tab9);
    await send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] }, tab9);
  };
  const shows9 = (title) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1') &&
    ${FD}.querySelector('h1').textContent === ${JSON.stringify(title)}`, "phone shows " + title, 8000, tab9);
  const layout9 = () => evaluate(`(() => { const fr = document.getElementById('frame').getBoundingClientRect();
    const t = document.getElementById('files-toggle'), tr = t.getBoundingClientRect();
    const fd = document.getElementById('frame').contentDocument;
    return { mobile: window.matchMedia('(max-width: 768px)').matches, vw: window.innerWidth, frameW: Math.round(fr.width),
      filesOn: document.getElementById('files').classList.contains('on'),
      chip: t.hidden ? null : { text: t.textContent, h: tr.height, visible: tr.width > 0 && tr.right <= window.innerWidth &&
        tr.bottom <= window.innerHeight, pressed: t.getAttribute('aria-pressed') },
      shellSW: document.documentElement.scrollWidth, frameSW: fd.documentElement.scrollWidth,
      frameCW: fd.documentElement.clientWidth }; })()`, tab9);

  await open(url9, "q-901", tab9);
  await shows9("Phone pick");
  await sleep(700);                                     // any auto-open would have happened
  let L = await layout9();
  assert.equal(L.vw, 390);
  assert.equal(L.mobile, true);                         // vacuity guard: the phone query matches
  assert.equal(L.filesOn, false, "the drawer stays shut on a phone: " + JSON.stringify(L));
  assert.ok(L.frameW >= 360, "the question has the full width: " + JSON.stringify(L));
  assert.ok(L.chip && L.chip.text === "Files (2)" && L.chip.visible && L.chip.h >= 36 && L.chip.pressed === "false",
    "the Files (2) chip, on screen in the bar: " + JSON.stringify(L));
  ok("FHA-M17: on a 390x844 phone a question with files fills the width; the drawer waits behind a Files (2) chip");

  await tap(`document.getElementById('files-toggle')`);
  await waitFor(`document.getElementById('files').classList.contains('on') && document.querySelector('#file-view #L2')`,
    "the files overlay at the first file", 8000, tab9);
  const ov = await evaluate(`(() => { const f = document.getElementById('files').getBoundingClientRect();
    const c = document.getElementById('files-close'), cr = c.getBoundingClientRect();
    const v = document.getElementById('file-view');
    const l1 = document.getElementById('L1').getBoundingClientRect(), l2 = document.getElementById('L2').getBoundingClientRect();
    const mid = document.elementFromPoint(window.innerWidth / 2, window.innerHeight / 2);
    return { w: f.width, h: f.height, left: f.left, top: f.top, vw: window.innerWidth, vh: window.innerHeight,
      covers: document.getElementById('files').contains(mid), close: c.textContent, closeH: cr.height,
      closeIn: cr.left >= 0 && cr.right <= window.innerWidth && cr.top >= 0,
      one: l1.height, two: l2.height, sw: v.scrollWidth, cw: v.clientWidth,
      sel: document.querySelector('#file-list button.sel').getAttribute('data-src') }; })()`, tab9);
  assert.ok(ov.w >= 370 && ov.w >= ov.vw - 1 && ov.left === 0 && ov.top === 0 && ov.h >= ov.vh - 1,
    "the drawer covers the screen: " + JSON.stringify(ov));
  assert.ok(ov.covers, "the drawer is drawn on top: " + JSON.stringify(ov));
  assert.equal(ov.sel, "files/f-91-plan");
  assert.ok(ov.two > ov.one * 1.5 && ov.sw <= ov.cw + 1, "the long line wraps, no sideways scroll: " + JSON.stringify(ov));
  assert.ok(/×\s*Close/.test(ov.close) && ov.closeH >= 44 && ov.closeIn, "a 44px × Close button: " + JSON.stringify(ov));
  await tap(`document.getElementById('files-close')`);
  await waitFor(`!document.getElementById('files').classList.contains('on')`, "the overlay closed", 4000, tab9);
  L = await layout9();
  assert.ok(L.frameW >= 360 && L.chip.pressed === "false", "back to the full-width question: " + JSON.stringify(L));
  await tap(`document.getElementById('frame')`);       // the question is what is drawn again (tap() checks the hit)
  ok("FHA-M17: tapping Files (2) opens the drawer over the whole screen, lines wrapped; × Close gives the question back");

  // Another question, reached while the overlay is open, shows at once.
  await tap(`document.getElementById('files-toggle')`);
  await waitFor(`document.getElementById('files').classList.contains('on')`, "the overlay open again", 4000, tab9);
  await evaluate(`(document.getElementById('goto-id').value = 'q-903', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone three");
  await sleep(500);
  L = await layout9();
  assert.equal(L.filesOn, false, "moving on closes the overlay: " + JSON.stringify(L));
  assert.ok(L.chip && L.chip.text === "Files (1)", JSON.stringify(L));
  ok("FHA-M17: going to another question closes the overlay; that question's drawer stays shut too");

  // Nothing wider than the screen: the shell, the generated page, and a page
  // with a ten-column table and a 400-character code line.
  const noOverflow = (L, what) => {
    assert.ok(L.shellSW <= L.vw, what + ": the shell scrolls sideways " + JSON.stringify(L));
    assert.ok(L.frameSW <= L.frameCW, what + ": the question scrolls sideways " + JSON.stringify(L));
  };
  noOverflow(await layout9(), "Phone three");
  await evaluate(`(document.getElementById('goto-id').value = 'q-902', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone wide");
  const wide = await evaluate(`(() => { const d = ${FD}; const t = d.querySelector('table'), p = d.getElementById('wide');
    return { tSW: t.scrollWidth, tCW: t.clientWidth, pSW: p.scrollWidth, pCW: p.clientWidth,
      tRight: t.getBoundingClientRect().right, pRight: p.getBoundingClientRect().right, vw: d.documentElement.clientWidth }; })()`, tab9);
  assert.ok(wide.tSW > wide.vw && wide.pSW > wide.vw, "vacuity guard: the table and the code are wider than the phone " + JSON.stringify(wide));
  assert.ok(wide.tRight <= wide.vw && wide.pRight <= wide.vw, "they scroll inside their own box " + JSON.stringify(wide));
  noOverflow(await layout9(), "Phone wide");
  ok("FHA-M17: no sideways scrolling in the shell or the question, a wide table and a 400-character code line included");

  await evaluate(`(document.getElementById('goto-id').value = 'q-904', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone options");
  const optLabels = (d) => `Array.from(${d}.querySelectorAll('label')).filter((l) => l.querySelector(':scope > input'))`;
  const opts9 = () => evaluate(`(() => { const d = ${FD}, w = d.defaultView;
    const p = d.createElement('span'); p.style.cssText = 'position:absolute;visibility:hidden;white-space:nowrap';
    p.textContent = ${optLabels("d")}[0].textContent; d.body.appendChild(p); const one = p.getBoundingClientRect().width; p.remove();
    return { one, vw: d.documentElement.clientWidth, labels: ${optLabels("d")}.map((l) => {
      const r = l.getBoundingClientRect(), b = l.querySelector('input').getBoundingClientRect(), cs = w.getComputedStyle(l);
      return { h: r.height, right: r.right, display: cs.display, pl: cs.paddingLeft,
        boxIn: b.left >= r.left && b.right <= r.right && b.top >= r.top && b.bottom <= r.bottom }; }) }; })()`, tab9);
  const o9 = await opts9();
  assert.ok(o9.one > o9.vw && o9.labels.length === 4, "vacuity guard: an option one line wide is wider than the phone " + JSON.stringify(o9));
  noOverflow(await layout9(), "generated option labels wrap");
  for (const l of o9.labels) {
    assert.ok(l.right <= o9.vw && l.h >= 44 && l.boxIn, "generated option labels wrap, 44px, box inside: " + JSON.stringify(o9));
  }
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab9);
  await send("Emulation.setTouchEmulationEnabled", { enabled: false }, tab9);
  await sleep(300);
  const d9 = await opts9();
  assert.ok(d9.labels.every((l) => l.display === "block" && l.pl === "0px"), "the desktop label rule is unchanged: " + JSON.stringify(d9));
  await phone(390, 844);
  await evaluate(`(document.getElementById('goto-id').value = 'q-902', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone wide");
  await sleep(300);
  ok("FHA-M17: generated option labels (radios, checkboxes, code spans) wrap inside a 390px phone at 44px; the desktop keeps its labels");

  // The bars: one row at the top, a slim comment strip, a few lines of
  // messages; the question gets the rest. Go to and the whole session label
  // open as strips under the bar.
  await evaluate(`(document.getElementById('goto-id').value = 'q-905', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title905)} && ${FD} &&
    ${FD}.getElementById('fspre') && ${F}.AhFeedback && document.querySelectorAll('#thread .msg').length === 6`,
    "phone shows the bars question", 8000, tab9);
  await sleep(300);
  const bars9 = () => evaluate(`(() => { const $ = (id) => document.getElementById(id), fd = ${FD};
    const shown = (id) => { const e = $(id), r = e && e.getBoundingClientRect(); return !!r && r.width > 0 && r.height > 0; };
    const box = (id) => { const r = $(id).getBoundingClientRect();
      return { l: Math.round(r.left), r: Math.round(r.right), t: Math.round(r.top), b: Math.round(r.bottom), h: Math.round(r.height) }; };
    const t = $('title'), p = document.createElement('span');
    p.style.cssText = 'position:absolute;visibility:hidden;white-space:nowrap'; p.textContent = t.textContent;
    document.body.appendChild(p); const titleOne = p.getBoundingClientRect().width; p.remove();
    const o = $('origin');
    return { vw: innerWidth, vh: innerHeight, bar: box('bar'), foot: box('foot'), thread: box('thread'),
      threadSH: $('thread').scrollHeight, frame: box('frame'), prev: box('prev'), pos: box('pos'), next: box('next'),
      title: box('title'), titleOne, toggle: shown('goto-toggle') ? box('goto-toggle') : null,
      expanded: $('goto-toggle') && $('goto-toggle').getAttribute('aria-expanded'), gotoShown: shown('goto-id'),
      gotoId: shown('goto-id') ? box('goto-id') : null, gotoGo: shown('goto-go') ? box('goto-go') : null,
      focus: document.activeElement && document.activeElement.id, origin: box('origin'), originText: o.innerText,
      originCut: o.scrollWidth > o.clientWidth,
      notice: shown('notice') ? box('notice') : null, comment: box('comment'), send: box('send-message'),
      shellSW: document.documentElement.scrollWidth, frameSW: fd.documentElement.scrollWidth,
      frameCW: fd.documentElement.clientWidth, preSW: fd.getElementById('fspre').scrollWidth,
      preRight: fd.getElementById('fspre').getBoundingClientRect().right }; })()`, tab9);
  let B = await bars9();
  const Bs = () => JSON.stringify(B);
  assert.ok(B.threadSH > 120 && B.titleOne > B.vw && B.preSW > B.vw,
    "vacuity guard: the messages, the title and the code line are longer than the phone gives them " + Bs());
  assert.ok(B.bar.h <= 48 && B.foot.h <= 52 && B.bar.h + B.foot.h <= 100, "the bars are compact: " + Bs());
  assert.ok([B.prev, B.next].every((b) => b.h >= 36 && b.h <= 40), "the bar's buttons are 36px: " + Bs());
  for (const k of ["prev", "pos", "next", "title", "origin"]) {
    assert.ok(B[k].t >= B.bar.t && B[k].b <= B.bar.b && B[k].l >= 0 && B[k].r <= B.vw, k + " on the bar's one row, on screen: " + Bs());
  }
  assert.ok(B.title.h < 30 && B.title.r - B.title.l >= 60 && B.originCut, "the title on one line, the pill cut: " + Bs());
  assert.ok(B.thread.h <= B.vh * 0.2 && B.thread.h <= 112, "the messages take a few lines: " + Bs());
  assert.ok(B.frame.h >= B.vh * 0.6, "the question has most of the screen: " + Bs());
  assert.ok(B.comment.h >= 40 && B.comment.h <= 42 && B.send.h >= 40 && B.comment.b <= B.vh && B.send.r <= B.vw,
    "the comment strip: one 40px line and its button: " + Bs());
  assert.ok(B.shellSW <= B.vw && B.frameSW <= B.frameCW && B.preRight <= B.vw, "nothing sideways: " + Bs());
  ok(`FHA-M17: on the phone the top bar is one ${B.bar.h}px row and the comment strip ${B.foot.h}px; ` +
     `the messages ${B.thread.h}px, the question ${B.frame.h}px of ${B.vh}; a wide fieldset scrolls inside the page`);

  assert.ok(!B.gotoShown && B.toggle && B.toggle.h >= 36 && B.expanded === "false", "Go to waits behind its toggle: " + Bs());
  await tap(`document.getElementById('goto-toggle')`);
  await waitFor(`document.getElementById('goto-id').getBoundingClientRect().height > 0`, "Go to opened", 4000, tab9);
  B = await bars9();
  assert.ok(B.expanded === "true" && B.focus === "goto-id", "Go to opened, focused: " + Bs());
  assert.ok(B.gotoId.t >= B.bar.b - 1 && B.gotoId.l >= 0 && B.gotoGo.r <= B.vw && B.gotoId.h >= 44 && B.gotoGo.h >= 44,
    "the Go to strip under the bar, on screen, 44px: " + Bs());
  assert.ok(B.shellSW <= B.vw, "nothing sideways with Go to open: " + Bs());
  await evaluate(`(document.getElementById('goto-id').value = '../secret', true)`, tab9);
  await tap(`document.getElementById('goto-go')`);
  await waitFor(`/No question matches/.test(document.getElementById('notice').textContent)`, "the notice", 4000, tab9);
  B = await bars9();
  assert.ok(B.notice && B.gotoShown && B.notice.t >= B.gotoId.b && B.notice.l >= 0 && B.notice.r <= B.vw,
    "the notice under the open strip: " + Bs());
  await tap(`document.getElementById('goto-toggle')`);
  await waitFor(`document.getElementById('goto-id').getBoundingClientRect().height === 0 &&
    document.getElementById('goto-toggle').getAttribute('aria-expanded') === 'false'`, "Go to closed by its toggle", 4000, tab9);
  await tap(`document.getElementById('goto-toggle')`);
  await evaluate(`(document.getElementById('goto-id').value = 'q-903', true)`, tab9);
  await tap(`document.getElementById('goto-go')`);
  await shows9("Phone three");
  assert.equal(await evaluate(`document.getElementById('goto-id').getBoundingClientRect().height === 0 &&
    document.getElementById('goto-toggle').getAttribute('aria-expanded')`, tab9), "false");
  ok("FHA-M17: Go to waits behind its toggle; a tap opens it under the bar (focused, 44px), a notice under it; Go closes it");

  await evaluate(`(document.getElementById('goto-id').value = 'q-905', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title905)} && document.getElementById('notice').textContent === ''`,
    "back to the bars question", 8000, tab9);
  // A tap on the session pill filters to its session (FHA-REQ27, which
  // replaced FHA-M17's tap showing the whole label); another clears it. The
  // pill stays in the bar's row, its whole label in its tooltip.
  await tap(`document.getElementById('origin')`);
  await waitFor(`document.getElementById('origin').getAttribute('aria-pressed') === 'true'`, "the session filter", 4000, tab9);
  B = await bars9();
  assert.ok(B.origin.t >= B.bar.t && B.origin.b <= B.bar.b && B.shellSW <= B.vw, "the pill stays in the row: " + Bs());
  assert.ok((await evaluate(`document.getElementById('search-input').value`, tab9)).startsWith("session:"));
  assert.ok((await evaluate(`document.getElementById('origin').title`, tab9)).includes(label905));
  await tap(`document.getElementById('origin')`);
  await waitFor(`document.getElementById('origin').getAttribute('aria-pressed') === 'false' &&
    document.getElementById('search-input').value === ''`, "the filter cleared", 4000, tab9);
  ok("FHA-M17: a tap on the session pill filters to its session (the pill stays in the row); another clears it");

  await send("Emulation.setDeviceMetricsOverride", { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false }, tab9);
  await send("Emulation.setTouchEmulationEnabled", { enabled: false }, tab9);
  await sleep(300);
  const desk905 = await evaluate(`(() => { const $ = (id) => document.getElementById(id), cs = (id) => getComputedStyle($(id));
    return { bar: [cs('bar').flexWrap, cs('bar').overflowX, cs('bar').paddingTop, cs('bar').paddingLeft],
      goto: [cs('goto').display, cs('goto').position, $('goto-id').getBoundingClientRect().width > 0], toggle: cs('goto-toggle').display,
      prev: $('prev').innerText, next: $('next').innerText, btn: [cs('prev').minHeight, cs('send-message').minHeight],
      origin: [cs('origin').position, $('origin').innerText],
      notice: [cs('notice').flexBasis, cs('notice').position, cs('notice').display],
      foot: [cs('foot').paddingTop, cs('foot').paddingLeft], comment: cs('comment').height,
      thread: [cs('thread').maxHeight, cs('thread').paddingTop] }; })()`, tab9);
  assert.deepEqual(desk905, { bar: ["wrap", "visible", "8px", "16px"], goto: ["flex", "relative", true], toggle: "none",
    prev: "◀ Prev", next: "Next ▶", btn: ["auto", "auto"], origin: ["static", "From " + label905],
    notice: ["100%", "static", "block"], foot: ["8px", "16px"], comment: "36px", thread: ["135px", "6px"] },
    "the desktop keeps its bars");
  await phone(390, 844);
  await evaluate(`(document.getElementById('goto-id').value = 'q-902', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone wide");
  await sleep(300);
  ok("FHA-M17: negative control: on a 1280x800 desktop the bars, Go to and the pill keep their desktop styles");

  // Touch targets and iOS zoom: 44px controls, 16px fields, shell and page.
  const sizes = await evaluate(`(() => { const d = ${FD}, h = (el) => el.getBoundingClientRect().height;
    const fs = (el) => parseFloat(getComputedStyle(el).fontSize);
    const shell = [['prev', 36], ['next', 36], ['priority', 36], ['goto-toggle', 36],
      ['send-message', 40], ['comment', 40]].map(([id, min]) => [id, h(document.getElementById(id)), min]);
    const page = Array.from(d.querySelectorAll('button, select, input[type=text], label'))
      .filter((el) => el.tagName !== 'LABEL' || el.querySelector('input[type=radio], input[type=checkbox]'))
      .map((el) => [el.outerHTML.slice(0, 40), h(el), 44]);
    const fonts = [['comment', fs(document.getElementById('comment'))], ['goto-id', fs(document.getElementById('goto-id'))],
      ['priority', fs(document.getElementById('priority'))]]
      .concat(Array.from(d.querySelectorAll('input[type=text], textarea, select')).map((el) => [el.name, fs(el)]));
    return { shell, page, fonts }; })()`, tab9);
  assert.ok(sizes.page.length >= 5 && sizes.fonts.length >= 6, "vacuity guard: " + JSON.stringify(sizes));
  for (const [what, hh, min] of sizes.shell.concat(sizes.page)) assert.ok(hh >= min, `${what} is ${hh}px tall, under ${min}px`);
  for (const [what, f] of sizes.fonts) assert.ok(f >= 16, `${what} has a ${f}px font: iOS Safari zooms on focus`);
  ok("FHA-M17: the bar's controls are 36px, the comment strip's 40px, the page's 44px; every field at least 16px");

  // The whole flow by taps: pick, Send (held 15 s), Prev back to it, Cancel
  // send, a message, Send again, written; then the Go to box.
  await evaluate(`(document.getElementById('goto-id').value = 'q-901', document.getElementById('goto').requestSubmit(), true)`, tab9);
  await shows9("Phone pick");
  const picks = await evaluate(`Array.from(${FD}.querySelectorAll('label')).filter((l) => l.querySelector('input[type=radio]'))
    .map((l) => l.getBoundingClientRect().height)`, tab9);
  assert.ok(picks.length === 2 && picks.every((x) => x >= 44), "the generated page's options are 44px: " + JSON.stringify(picks));
  await tap(`Array.from(${FD}.querySelectorAll('label')).find((l) => l.textContent.trim() === 'Hold')`, true);
  await waitFor(`${FD}.querySelector('input[value=Hold]').checked`, "the tap picked Hold", 4000, tab9);
  await tap(`${FD}.querySelector('[data-ah-submit]')`, true);
  await waitFor(`/· 1 sending$/.test(document.getElementById('pending').textContent) &&
    document.getElementById('title').textContent !== 'Phone pick'`, "held, the tab moved on", 8000, tab9);
  await tap(`document.getElementById('prev')`);
  await waitFor(`document.getElementById('title').textContent === 'Phone pick' && document.getElementById('held').classList.contains('on')`,
    "Prev back to the held question", 8000, tab9);
  const held = await evaluate(`(() => { const s = document.getElementById('held'), r = s.getBoundingClientRect();
    const b = document.getElementById('cancel-send').getBoundingClientRect();
    return { text: document.getElementById('held-text').textContent, left: r.left, right: r.right, sw: s.scrollWidth,
      cw: s.clientWidth, bh: b.height, bIn: b.left >= 0 && b.right <= window.innerWidth && b.bottom <= window.innerHeight,
      vw: window.innerWidth, shellSW: document.documentElement.scrollWidth }; })()`, tab9);
  assert.match(held.text, /being sent in 1[0-5] s/);
  assert.ok(held.left >= 0 && held.right <= held.vw && held.sw <= held.cw && held.shellSW <= held.vw,
    "the Undo Send strip fits the screen: " + JSON.stringify(held));
  assert.ok(held.bh >= 44 && held.bIn, "Cancel send is 44px and on screen: " + JSON.stringify(held));
  await tap(`document.getElementById('cancel-send')`);
  await waitFor(`!document.getElementById('held').classList.contains('on') && !/sending/.test(document.getElementById('pending').textContent)`,
    "cancelled", 8000, tab9);
  await waitFor(`${FD}.querySelector('input[value=Hold]') && ${FD}.querySelector('input[value=Hold]').checked`, "the pick restored", 8000, tab9);
  assert.equal(existsSync(join(state9, "answers", "q-901.json")), false);
  await evaluate(`(document.getElementById('comment').value = 'from the phone', true)`, tab9);
  await tap(`document.getElementById('send-message')`);
  await waitFor(`Array.from(document.querySelectorAll('#thread .msg.operator .text')).some((t) => t.textContent === 'from the phone')`,
    "the message in the thread", 8000, tab9);
  assert.match(readFileSync(join(state9, "queue", "q-901", "comments.jsonl"), "utf8"), /from the phone/);
  await evaluate(`(document.getElementById('comment').value = 'sent with the answer', true)`, tab9);
  await tap(`${FD}.querySelector('[data-ah-submit]')`, true);
  await waitFor(`/· 1 sending$/.test(document.getElementById('pending').textContent)`, "held again", 8000, tab9);
  const stop9 = Date.now() + 25000;
  while (!existsSync(join(state9, "answers", "q-901.json")) && Date.now() < stop9) await sleep(200);
  const ans9 = JSON.parse(readFileSync(join(state9, "answers", "q-901.json"), "utf8"));
  assert.equal(ans9.surface, "web");
  assert.deepEqual(ans9.response.selectedOptions, ["Hold"], JSON.stringify(ans9));
  assert.equal(ans9.comment, "sent with the answer");
  await tap(`document.getElementById('goto-toggle')`);
  await tap(`document.getElementById('goto-id')`);
  await evaluate(`(document.getElementById('goto-id').value = '\`q-903\`', true)`, tab9);
  await tap(`document.getElementById('goto-go')`);
  await shows9("Phone three");
  assert.equal(await evaluate(`location.search`, tab9), "?q=q-903");
  ok("FHA-M17: by taps on a phone: pick, Send, Prev to the 15 s Undo Send strip, Cancel send, a message, Send again (written), Go to");

  // A 375x812 phone: the same, opened afresh.
  await phone(375, 812);
  await open(url9, "q-903", tab9);
  await shows9("Phone three");
  await sleep(700);
  L = await layout9();
  assert.equal(L.vw, 375);
  assert.equal(L.filesOn, false, JSON.stringify(L));
  assert.ok(L.frameW >= 345 && L.chip && L.chip.h >= 36 && L.chip.visible, JSON.stringify(L));
  noOverflow(L, "375 wide");
  ok("FHA-M17: on a 375x812 phone too: the drawer shut, the question full width, nothing sideways");

  // Negative control: the same question on a 1000x760 desktop opens the
  // drawer by itself, beside the question (FHA-AREQ16 unchanged).
  await send("Emulation.setTouchEmulationEnabled", { enabled: false }, tab9);
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab9);
  await open(url9, "q-903", tab9);
  await shows9("Phone three");
  await waitFor(`document.getElementById('files').classList.contains('on') && document.querySelector('#file-view #L1')`,
    "the desktop drawer open by itself", 8000, tab9);
  const desk = await evaluate(`(() => { const f = document.getElementById('files').getBoundingClientRect(),
    fr = document.getElementById('frame').getBoundingClientRect();
    return { mobile: window.matchMedia('(max-width: 768px)').matches, pos: getComputedStyle(document.getElementById('files')).position,
      fw: f.width, frameW: fr.width, side: fr.right <= f.left + 1,
      close: getComputedStyle(document.querySelector('#files-close .m-only')).display }; })()`, tab9);
  assert.equal(desk.mobile, false);
  assert.equal(desk.pos, "static");
  assert.ok(desk.side && desk.fw < 520 && desk.frameW > 450, "side by side: " + JSON.stringify(desk));
  assert.equal(desk.close, "none");
  ok("FHA-M17: negative control: on a 1000x760 desktop the drawer still opens by itself beside the question");
  await stopApp(a9);

  // --- FHA-M19: a blocking native question; Other as a radio; a Send moves on at once
  const state10 = join(root, "state10");
  const otherPage10 = (title) => kitHead + "<h1>" + title + "</h1><form class=ah-stack><fieldset data-ah-choice>" +
    "<label><input type=radio name=answer value=Flat> Flat</label>" +
    "<label><input type=radio name=answer value=Nested> Nested</label>" +
    "<label><input type=radio name=answer value=__other__> Other</label>" +
    "<input type=text name=answer_other data-ah-other-for=answer placeholder='Another answer'>" +
    "</fieldset><div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>";
  const q10 = (id, title, at, extra) => {
    const dir = join(state10, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "options", created_at: at,
      asker: "host-n:w1", html_entry: "index.html", ...extra }));
    writeFileSync(join(dir, "index.html"), otherPage10(title));
    writeFileSync(join(dir, "comments.jsonl"), JSON.stringify({ id: "c-agent-" + id, ts: "2026-12-18T08:00:00Z",
      author: "agent", text: "agent note on " + id }) + "\n");
  };
  q10("q-a01", "Native ask", "2026-12-18T08:05:00Z", { ah_session_id: "s-n", session_priority: "blocking",
    native_question: { source: "ah+tmux", tool_name: "AskUserQuestion", ah_inbox_item_id: "s-n@1" } });
  q10("q-a02", "Urgent ask", "2026-12-18T08:00:00Z", { ah_session_id: "s-u", session_priority: "urgent" });
  q10("q-a03", "Normal ask", "2026-12-18T07:00:00Z", { ah_session_id: "s-o" });
  const a10 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state10,
    "--undo-window-secs", "2"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a10);
  const url10 = await firstLine(a10.stdout, /(http:\/\/\S+)/, 10000);
  const tab10 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab10);
  const shows10 = (title) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    ${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback && ${FD}.querySelector('h1') &&
    ${FD}.querySelector('h1').textContent === ${JSON.stringify(title)}`, "shows " + title, 8000, tab10);
  // A real mouse click at the centre of what `expr` names (in the frame when
  // `inFrame`), checked to be what is drawn there.
  const click10 = async (expr, inFrame = false) => {
    const c = await evaluate(`(() => { const el = (${expr}); if (!el) return null;
      el.scrollIntoView({ block: 'center' });
      const r = el.getBoundingClientRect(), fr = document.getElementById('frame').getBoundingClientRect();
      const x = r.left + r.width / 2, y = r.top + r.height / 2;
      const hit = (${inFrame} ? document.getElementById('frame').contentDocument : document).elementFromPoint(x, y);
      return { x: x + (${inFrame} ? fr.left : 0), y: y + (${inFrame} ? fr.top : 0), hit: hit === el || el.contains(hit) ||
        (hit && hit.control === el) }; })()`, tab10);
    assert.ok(c, "nothing to click: " + expr);
    assert.ok(c.hit, "something else is drawn over " + expr);
    for (const type of ["mousePressed", "mouseReleased"])
      await send("Input.dispatchMouseEvent", { type, x: c.x, y: c.y, button: "left", clickCount: 1 }, tab10);
  };
  const view10 = () => evaluate(`(() => { const vis = (id) => { const e = document.getElementById(id);
      return !!e && e.offsetParent !== null && e.getClientRects().length > 0; };
    const sel = document.getElementById('priority');
    return { blockingEl: !!document.getElementById('blocking'), banner: /answering unblocks notifications/i.test(document.body.innerText),
      foot: vis('foot'), comment: vis('comment'), sendMsg: vis('send-message'), thread: vis('thread'),
      threadText: document.getElementById('thread').textContent, selDisabled: sel.disabled, selValue: sel.value,
      selText: sel.options[sel.selectedIndex] ? sel.options[sel.selectedIndex].textContent : "" }; })()`, tab10);
  const lines10 = (id) => readFileSync(join(state10, "queue", id, "comments.jsonl"), "utf8").trim().split("\n").length;

  await send("Page.navigate", { url: url10 }, tab10);
  await shows10("Native ask");
  const st10 = await (await fetch(url10 + "api/state")).json();
  assert.deepEqual(st10.questions.map((q) => [q.id, q.effective_priority]), [["q-a01", "blocking"], ["q-a02", "urgent"], ["q-a03", "normal"]]);
  assert.equal(st10.questions[0].blocking, true);                 // vacuity guard
  await sleep(500);
  let V = await view10();
  assert.deepEqual(V, { blockingEl: false, banner: false, foot: false, comment: false, sendMsg: false, thread: false,
    threadText: "", selDisabled: true, selValue: "blocking", selText: "Blocking" }, JSON.stringify(V));
  ok("FHA-M19: a blocking question first (above urgent): no banner, no Comment, no Send message, no thread; the selector locked on Blocking");

  // Ctrl+Enter (the Send message key) and the priority keys do nothing.
  await evaluate(`(() => { const c = document.getElementById('comment'); c.value = 'sneaky';
    c.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', ctrlKey: true, bubbles: true })); return true; })()`, tab10);
  await evaluate(`document.activeElement && document.activeElement.blur(), true`, tab10);
  await send("Input.dispatchKeyEvent", { type: "keyDown", key: "4", code: "Digit4", text: "4", windowsVirtualKeyCode: 52 }, tab10);
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "4", code: "Digit4", windowsVirtualKeyCode: 52 }, tab10);
  await sleep(700);
  assert.equal(lines10("q-a01"), 1);
  assert.equal(existsSync(join(state10, "session-priorities.json")), false);
  const direct = await evaluate(`fetch('api/comment', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: 'q-a01', text: 'direct' }) }).then(r => r.status)`, tab10);
  assert.equal(direct, 409);
  assert.equal(lines10("q-a01"), 1);
  ok("FHA-M19: on a blocking question Ctrl+Enter sends no message, the keys set no priority, POST api/comment is 409");

  // Other: Flat, then a click into Other's text and typing: Other picked,
  // Flat unselected; Flat again: Other unselected, its text kept but unsent.
  const picks10 = () => evaluate(`(() => { const d = ${FD}; const on = (v) => d.querySelector('input[value=' + v + ']').checked;
    return { flat: on('Flat'), nested: on('Nested'), other: on('__other__'), text: d.querySelector('[name=answer_other]').value,
      focus: d.activeElement && d.activeElement.name || '', values: ${F}.AhFeedback.collect(null) }; })()`, tab10);
  await click10(`${FD}.querySelector('input[value=Flat]')`, true);
  let P = await picks10();
  assert.ok(P.flat && !P.other, JSON.stringify(P));
  await click10(`${FD}.querySelector('[name=answer_other]')`, true);
  await send("Input.insertText", { text: "my own words" }, tab10);
  P = await picks10();
  assert.deepEqual([P.flat, P.nested, P.other, P.text], [false, false, true, "my own words"], JSON.stringify(P));
  assert.deepEqual(P.values, { answer: "__other__", answer_other: "my own words" });
  await click10(`${FD}.querySelector('input[value=Flat]')`, true);
  P = await picks10();
  assert.deepEqual([P.flat, P.other, P.text], [true, false, "my own words"], JSON.stringify(P));
  assert.deepEqual(P.values, { answer: "Flat", answer_other: "" });
  // A click on the Other radio picks it and puts the caret in its text.
  await click10(`${FD}.querySelector('input[value=__other__]')`, true);
  P = await picks10();
  assert.deepEqual([P.flat, P.other, P.focus], [false, true, "answer_other"], JSON.stringify(P));
  ok("FHA-M19: Option 1, then typing in Other picks Other and unselects it; Option 1 again unselects Other (text kept, unsent); the Other radio focuses its text");

  // A blank Other is an empty choice: refused in the shell, nothing posted.
  await evaluate(`(${FD}.querySelector('[name=answer_other]').value = '', true)`, tab10);
  await click10(`${FD}.querySelector('[data-ah-submit]')`, true);
  await waitFor(`/nothing chosen/.test(document.getElementById('notice').textContent)`, "blank Other refused", 8000, tab10);
  assert.equal((await (await fetch(url10 + "api/state")).json()).held.length, 0);
  // With text: held; the tab moves to the next question from the 202 alone.
  await click10(`${FD}.querySelector('[name=answer_other]')`, true);
  await send("Input.insertText", { text: "in my words" }, tab10);
  // The terminal shows another question (as when the operator answers in the
  // browser while the terminal sits elsewhere), so the state's `current` is
  // not the tab's next question and only `next_detail` spares the fetch.
  assert.equal(await evaluate(`fetch('api/select', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id: 'q-a03' }) }).then(r => r.status)`, tab10), 200);
  await evaluate(`(() => { window.__gets = []; const f = window.fetch;
    window.fetch = function (u, o) { if (!o || !o.method || o.method === 'GET') window.__gets.push(String(u)); return f.apply(this, arguments); };
    return true; })()`, tab10);
  await click10(`${FD}.querySelector('[data-ah-submit]')`, true);
  await shows10("Urgent ask");
  const gets10 = await evaluate(`window.__gets`, tab10);
  // The next question (q-a02) is never fetched: it came with the 202. (The
  // sent question itself may be refetched when the push marks it held.)
  assert.deepEqual(gets10.filter((u) => /api\/questions\/q-a02$/.test(u)), [], JSON.stringify(gets10));
  const stop10 = Date.now() + 10000;
  while (!existsSync(join(state10, "answers", "q-a01.json")) && Date.now() < stop10) await sleep(200);
  const ans10 = JSON.parse(readFileSync(join(state10, "answers", "q-a01.json"), "utf8"));
  assert.deepEqual(ans10.response, { answer: "__other__", answer_other: "in my words" }, JSON.stringify(ans10));
  assert.equal(ans10.comment, "");
  ok("FHA-M19: a blank Other is refused; with text the answer is written, and the tab shows the next question with no GET api/questions/<next id>");

  // Negative control: the urgent, non-blocking question keeps them all.
  await sleep(300);
  V = await view10();
  assert.deepEqual([V.blockingEl, V.banner, V.foot, V.comment, V.sendMsg, V.thread, V.selDisabled, V.selValue],
    [false, false, true, true, true, true, false, "urgent"], JSON.stringify(V));
  assert.match(V.threadText, /agent note on q-a02/);
  await click10(`document.getElementById('comment')`);
  await send("Input.insertText", { text: "a note for the asker" }, tab10);
  await send("Input.dispatchKeyEvent", { type: "keyDown", key: "Enter", code: "Enter", modifiers: 2, windowsVirtualKeyCode: 13 }, tab10);
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Enter", code: "Enter", modifiers: 2, windowsVirtualKeyCode: 13 }, tab10);
  await waitFor(`Array.from(document.querySelectorAll('#thread .msg.operator .text')).some((t) => t.textContent === 'a note for the asker')`,
    "the message in the thread", 8000, tab10);
  assert.equal(lines10("q-a02"), 2);
  await click10(`document.getElementById('comment')`);
  await send("Input.insertText", { text: "by the button" }, tab10);
  await click10(`document.getElementById('send-message')`);
  await waitFor(`Array.from(document.querySelectorAll('#thread .msg.operator .text')).some((t) => t.textContent === 'by the button')`,
    "the button's message in the thread", 8000, tab10);
  assert.equal(lines10("q-a02"), 3);
  ok("FHA-M19: negative control: a non-blocking question shows Comment, Send message and its thread; Ctrl+Enter and the button send");

  // A blocking question arriving while the tab shows another: a chip, never
  // a jump; a click on it goes there, and on a blocking question it is gone.
  const chip10 = () => evaluate(`(() => { const c = document.getElementById('blocking-chip');
    return { shown: !c.hidden && c.offsetParent !== null, text: c.textContent,
      title: document.getElementById('title').textContent }; })()`, tab10);
  assert.equal((await chip10()).shown, false);
  q10("q-a04", "Native two", "2026-12-18T08:10:00Z", { ah_session_id: "s-n2", session_priority: "blocking",
    native_question: { source: "ah+tmux", tool_name: "AskUserQuestion", ah_inbox_item_id: "s-n2@1" } });
  await waitFor(`!document.getElementById('blocking-chip').hidden`, "the blocking chip", 10000, tab10);
  let C = await chip10();
  assert.deepEqual(C, { shown: true, text: "1 blocking ▶", title: "Urgent ask" });
  await sleep(1000);
  assert.equal((await chip10()).title, "Urgent ask");          // never moved by itself
  await click10(`document.getElementById('blocking-chip')`);
  await shows10("Native two");
  C = await chip10();
  assert.equal(C.shown, false);
  ok("FHA-M19: a blocking question arriving while another is shown: a \"1 blocking ▶\" chip, no jump; a click goes to it, and there the chip is gone");
  await stopApp(a10);

  // --- the CDP client: a killed renderer fails its tab's calls at once ----
  // A renderer that dies never answers; the client must fail the calls
  // waiting on that tab (Inspector.targetCrashed / Target.detachedFromTarget)
  // well before their deadline, and leave every other session's calls alone.
  const doomed = await newTab();
  const t0 = Date.now();
  const hung = evaluate(`new Promise(() => {})`, doomed).then(() => "answered", (e) => e.message);
  const other = evaluate(`new Promise((r) => setTimeout(() => r('still here'), 1500))`);
  await sleep(200);
  // chrome://kill kills the tab's renderer outright, as a renderer that dies
  // does. (Page.crash is not used: it crashes the renderer deliberately and
  // writes a minidump first, and on bare-002 Chromium reported that crash
  // only 18.6 s later.)
  send("Page.navigate", { url: "chrome://kill" }, doomed, 5000).catch(() => {});
  const crashed = await hung;
  assert.match(crashed, /crash|detach/i, crashed);
  assert.ok(Date.now() - t0 < 10000, `the crashed tab's call took ${Date.now() - t0} ms`);
  assert.equal(await other, "still here");
  ok("a tab whose renderer dies fails its pending calls at once; another tab's call in flight is answered");

  // --- FHA-M18 (FHA-AREQ24): audio, video, inline SVG and a page's own script
  // An eleventh app on a page with a real PCM WAV, an MP4 (box headers only), an
  // inline SVG chart and an <img> of an .svg file; and a page whose own
  // inline script runs.
  const state11 = join(root, "state11");
  const wav = (() => {
    const rate = 8000, n = 4000, data = Buffer.alloc(n * 2);
    for (let i = 0; i < n; i++) data.writeInt16LE(Math.round(Math.sin(2 * Math.PI * 440 * i / rate) * 12000), i * 2);
    const h = Buffer.alloc(44);
    h.write("RIFF", 0); h.writeUInt32LE(36 + data.length, 4); h.write("WAVE", 8); h.write("fmt ", 12);
    h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(1, 22); h.writeUInt32LE(rate, 24);
    h.writeUInt32LE(rate * 2, 28); h.writeUInt16LE(2, 32); h.writeUInt16LE(16, 34); h.write("data", 36);
    h.writeUInt32LE(data.length, 40);
    return Buffer.concat([h, data]);
  })();
  const chartSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="120" viewBox="0 0 240 120">' +
    '<title>Error budget</title><rect width="240" height="120" fill="#fff"/><rect x="20" y="40" width="40" height="70" fill="#f00"/>' +
    '<path d="M 80 110 L 120 30 L 160 110 Z" fill="#0f0"/><circle cx="200" cy="70" r="28" fill="#00f"/>' +
    '<text x="10" y="22" font-size="16">budget</text></svg>';
  const q11 = (id, title, html, files = {}) => {
    const dir = join(state11, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form",
      created_at: "2026-12-18T09:00:00Z", asker: "h:" + id, html_entry: "index.html" }));
    writeFileSync(join(dir, "index.html"), html);
    for (const [name, body] of Object.entries(files)) writeFileSync(join(dir, name), body);
  };
  q11("q-901", "Media", kitHead + "<h1>Media</h1>" +
    '<audio id="a" controls preload="auto" title="Greeting"><source src="greeting.wav" type="audio/wav"></audio>' +
    '<video id="v" controls preload="metadata" width="320" height="180" poster="chart.svg"><source src="demo.mp4" type="video/mp4"></video>' +
    chartSvg + '<p><img id="i" src="chart.svg" alt="file"></p><button data-ah-submit>Send</button></body></html>',
    { "greeting.wav": wav, "chart.svg": chartSvg,
      "demo.mp4": Buffer.concat([Buffer.from([0, 0, 0, 20]), Buffer.from("ftypisom\0\0\x02\0isom"), Buffer.alloc(64)]) });
  q11("q-902", "Scripted", kitHead + "<h1>Scripted</h1><p id=out>waiting</p>" +
    "<script>document.getElementById('out').textContent = 'ran ' + (1 + 1);</script>" +
    "<button data-ah-submit>Send</button></body></html>");
  const a11 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state11,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a11);
  const url11 = await firstLine(a11.stdout, /(http:\/\/\S+)/, 10000);
  const tab11 = await newTab();
  await send("Page.navigate", { url: url11 + "q/q-901/" }, tab11);
  await waitFor(`document.getElementById('a') && document.querySelector('svg')`, "the media page", 8000, tab11);
  const http11 = await evaluate(`(async () => {
    const head = async (u, h = {}) => { const r = await fetch(u, { headers: h });
      const b = await r.arrayBuffer();
      return { status: r.status, type: r.headers.get('content-type'), ranges: r.headers.get('accept-ranges'),
               range: r.headers.get('content-range'), len: b.byteLength,
               magic: String.fromCharCode(...new Uint8Array(b).slice(0, 4)) }; };
    return { wav: await head('greeting.wav'), part: await head('greeting.wav', { Range: 'bytes=0-15' }),
             mp4: await head('demo.mp4'), svg: await head('chart.svg') };
  })()`, tab11);
  assert.equal(http11.wav.status, 200); assert.equal(http11.wav.type, "audio/wav"); assert.equal(http11.wav.ranges, "bytes");
  assert.equal(http11.part.status, 206); assert.equal(http11.part.len, 16); assert.equal(http11.part.magic, "RIFF");
  assert.equal(http11.part.range, "bytes 0-15/" + wav.length);
  assert.equal(http11.mp4.status, 200); assert.equal(http11.mp4.type, "video/mp4");
  assert.equal(http11.svg.status, 200); assert.equal(http11.svg.type, "image/svg+xml");
  ok("FHA-M18: media and SVG served with their types, Accept-Ranges, and 206 Partial Content on Range: bytes=0-15");
  const box = await evaluate(`(() => { const r = document.querySelector('svg').getBoundingClientRect();
    return { w: r.width, h: r.height, img: document.getElementById('i').naturalWidth }; })()`, tab11);
  assert.ok(box.w > 0 && box.h > 0, "inline SVG box " + JSON.stringify(box));
  await waitFor(`document.getElementById('i').complete && document.getElementById('i').naturalWidth === 240`, "the .svg image decoded", 8000, tab11);
  ok("FHA-M18: the inline SVG lays out (" + box.w + "×" + box.h + ") and the .svg image decodes at 240 px");
  await waitFor(`document.getElementById('a').readyState >= 1 && Math.abs(document.getElementById('a').duration - 0.5) < 0.01`,
    "the audio element has its metadata (0.5 s)", 10000, tab11);
  const seek = await evaluate(`(async () => { const a = document.getElementById('a'); a.currentTime = 0.25;
    await new Promise((r) => { a.onseeked = r; setTimeout(r, 3000); }); return { t: a.currentTime, seekable: a.seekable.length }; })()`, tab11);
  assert.ok(seek.seekable >= 1 && Math.abs(seek.t - 0.25) < 0.02, "seek " + JSON.stringify(seek));
  ok("FHA-M18: the <audio> element is ready (duration 0.5 s) and seeks to 0.25 s over byte ranges");
  await send("Page.navigate", { url: url11 + "q/q-902/" }, tab11);
  await waitFor(`document.getElementById('out') && document.getElementById('out').textContent === 'ran 2'`,
    "the page's own inline script ran", 8000, tab11);
  await send("Page.navigate", { url: url11 + "?q=q-902" }, tab11);
  await waitFor(`document.getElementById('title').textContent === 'Scripted'`, "the shell on the scripted page", 8000, tab11);
  assert.equal(await evaluate(`document.getElementById('frame').getAttribute('sandbox')`, tab11), "allow-scripts");
  await send("Page.navigate", { url: url11 + "?q=q-901" }, tab11);
  await waitFor(`document.getElementById('title').textContent === 'Media'`, "the shell on the media page", 8000, tab11);
  assert.equal(await evaluate(`document.getElementById('frame').getAttribute('sandbox')`, tab11), "allow-scripts allow-same-origin");
  ok("FHA-M18: a page's own inline script runs; the shell frames a scripted page without allow-same-origin");
  await stopApp(a11);

  // --- FHA-M20 (FHA-AREQ25): where a question comes from -------------------
  const state12 = join(root, "state12");
  const q12 = (id, title, at, extra, sub = "queue") => {
    const dir = join(state12, sub, id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      html_entry: "index.html", ...extra }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title.slice(0, 40) + "</h1><form class=ah-stack>" +
      "<label for=n>Note</label><input id=n type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  };
  const sid12 = "5f3e9a2c-1111-2222-3333-444455556666";
  const longTitle12 = "A very long question title that keeps going " + "and going ".repeat(14).trim();
  assert.equal(longTitle12.length >= 180, true);
  const longAsker12 = "host-with-a-rather-long-name:" + "w".repeat(110) + "@lead-mgr";
  q12("q-c01", "Origin one", "2026-12-18T09:00:00Z", { asker: "host-a:window-1", manager: "manager-x",
    ah_session_id: sid12, submitted_from: "host-a",
    native_question: { host: "host-a", window: "window-1", pane_id: "%7", source: "tmux" } });
  q12("q-c02", longTitle12, "2026-12-18T09:01:00Z", { asker: "host-b:fix-cache@lead-mgr", manager: "lead-mgr",
    ah_session_id: "a1b2c3d4e5f60718" });
  q12("q-c03", "No origin", "2026-12-18T09:02:00Z", {});
  q12("q-c05", "Long origin", "2026-12-18T09:05:00Z", { asker: longAsker12, manager: "lead-mgr" });
  q12("q-c04", "Answered one", "2026-12-18T08:00:00Z", {
    native_question: { host: "host-c", window: "review-2", pane_id: "%31" } });
  mkdirSync(join(state12, "answers"), { recursive: true });
  writeFileSync(join(state12, "answers", "q-c04.json"), JSON.stringify({ id: "q-c04",
    answered_at: "2026-12-18T08:05:00.000Z", surface: "web", response: { note: "done" }, values: { note: "done" },
    comment: "", revision: 1 }));
  // Vacuity guard: the fixtures name their sessions on disk (and q-c03 nothing).
  const disk12 = (id) => JSON.parse(readFileSync(join(state12, "queue", id, "request.json"), "utf8"));
  assert.ok(disk12("q-c01").asker && disk12("q-c01").manager && disk12("q-c01").ah_session_id &&
    disk12("q-c01").native_question.pane_id);
  assert.ok(!disk12("q-c03").asker && !disk12("q-c03").manager && !disk12("q-c03").ah_session_id);
  const a12 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state12,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a12);
  const url12 = await firstLine(a12.stdout, /(http:\/\/\S+)/, 10000);
  const tab12 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab12);
  const origin12 = () => evaluate(`(() => { const o = document.getElementById('origin'), t = document.getElementById('title');
    const r = o.getBoundingClientRect(), tr = t.getBoundingClientRect(), b = document.getElementById('bar').getBoundingClientRect();
    const cs = getComputedStyle(o), ts = getComputedStyle(t);
    return { hidden: o.hidden, text: o.textContent, tip: o.title, aria: o.getAttribute('aria-label'),
      w: r.width, h: r.height, left: r.left, right: r.right, top: r.top, bottom: r.bottom,
      inView: r.width > 0 && r.height > 0 && r.left >= 0 && r.right <= window.innerWidth && r.top >= 0 && r.bottom <= window.innerHeight,
      shown: o.offsetParent !== null, next: o.nextElementSibling === t, inBar: document.getElementById('bar').contains(o),
      select: cs.userSelect || cs.webkitUserSelect, color: cs.color, border: cs.borderTopColor, bg: cs.backgroundColor,
      titleColor: ts.color, titleText: t.textContent, titleTop: tr.top, titleLeft: tr.left, titleW: tr.width,
      barTop: b.top, barBottom: b.bottom, barLeft: b.left, barW: b.width, clipped: o.scrollWidth > o.clientWidth,
      pressed: o.getAttribute('aria-pressed'), filter: document.getElementById('search-input').value,
      vw: window.innerWidth, sw: document.documentElement.scrollWidth }; })()`, tab12);
  const showsOrigin12 = (title, label) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    document.getElementById('origin').textContent === ${JSON.stringify(label === null ? "" : "From " + label)} &&
    document.getElementById('origin').hidden === ${label === null}`, "#origin for " + title + ": " + label, 8000, tab12);
  const label1 = "host-a:window-1 (%7) · via manager-x";
  await send("Page.navigate", { url: url12 + "?q=q-c01" }, tab12);
  await showsOrigin12("Origin one", label1);
  let O = await origin12();
  assert.ok(O.inView && O.shown && O.inBar && O.next, "visible beside the title: " + JSON.stringify(O));
  assert.equal(O.text, "From " + label1);
  assert.equal(O.aria, "Originating session: " + label1);
  for (const part of [sid12, "manager-x", "%7", "host-a:window-1"]) assert.ok(O.tip.includes(part), "tooltip " + O.tip);
  assert.equal(O.select, "text");
  // Its own colours: a teal border, unlike the title's text and the priority colours.
  assert.match(O.border, /^rgb\((34, 184, 207|16, 152, 173)\)$/, O.border);
  assert.notEqual(O.color, O.titleColor);
  // The data the pill shows is the state's own origin object.
  const st12 = await (await fetch(url12 + "api/questions/q-c01")).json();
  assert.equal(st12.origin.label, label1);
  ok("FHA-M20: #origin reads From <label> beside the title, with the session id, pane and manager in its tooltip, selectable, in teal");

  await evaluate(`(document.getElementById('next').click(), true)`, tab12);
  await showsOrigin12(longTitle12, "host-b:fix-cache@lead-mgr");
  O = await origin12();
  assert.ok(O.inView && O.w > 0, "still visible beside a 180-character title: " + JSON.stringify(O));
  assert.ok(O.right <= O.titleLeft + 1 || O.bottom <= O.titleTop + 1, "not under the title: " + JSON.stringify(O));
  assert.equal(O.clipped, false);
  assert.ok(O.sw <= O.vw, "no sideways scroll: " + JSON.stringify(O));
  ok("FHA-M20: Next updates the pill, still whole (" + Math.round(O.w) + " px) beside a " + longTitle12.length + "-character title");

  await evaluate(`(document.getElementById('next').click(), true)`, tab12);
  await showsOrigin12("No origin", null);
  O = await origin12();
  assert.equal(O.hidden, true);
  assert.equal(O.shown, false);
  assert.equal(O.w, 0);
  ok("FHA-M20: negative control: a question with no origin metadata has no pill (hidden)");

  await evaluate(`(document.getElementById('prev').click(), true)`, tab12);
  await showsOrigin12(longTitle12, "host-b:fix-cache@lead-mgr");
  await evaluate(`(document.getElementById('goto-id').value = 'q-c01', document.getElementById('goto').requestSubmit(), true)`, tab12);
  await showsOrigin12("Origin one", label1);
  ok("FHA-M20: Prev and Go to update the pill");

  await evaluate(`(document.getElementById('goto-id').value = 'q-c04', document.getElementById('goto').requestSubmit(), true)`, tab12);
  await waitFor(`/ALREADY ANSWERED/.test(document.getElementById('record-banner').textContent) &&
    document.getElementById('origin').textContent === 'From host-c:review-2 (%31)'`,
    "#origin on an answered question opened by Go to", 8000, tab12);
  O = await origin12();
  assert.ok(O.inView && !O.hidden, JSON.stringify(O));
  assert.equal(O.titleText, "Answered one");
  ok("FHA-M20: #origin on an answered question opened by Go to (From host-c:review-2 (%31))");

  await evaluate(`(document.getElementById('goto-id').value = 'q-c05', document.getElementById('goto').requestSubmit(), true)`, tab12);
  await showsOrigin12("Long origin", longAsker12);
  O = await origin12();
  assert.ok(O.inView && O.clipped && O.right <= O.vw, "a long label ends in … inside the bar: " + JSON.stringify(O));
  assert.equal(O.tip.includes(longAsker12), true);
  assert.ok(O.sw <= O.vw, "no sideways scroll: " + JSON.stringify(O));
  ok("FHA-M20: a very long label is cut with … inside the bar, whole in its tooltip");

  // The phone: in the bar's one row (FHA-M17), and a tap shows it whole under
  // the bar, the whole width, wrapped; no sideways scroll.
  await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 3, mobile: true }, tab12);
  for (const [id, title, label] of [["q-c01", "Origin one", label1], ["q-c02", longTitle12, "host-b:fix-cache@lead-mgr"],
                                    ["q-c05", "Long origin", longAsker12]]) {
    await send("Page.navigate", { url: url12 + "?q=" + id }, tab12);
    await showsOrigin12(title, label);
    await sleep(200);
    O = await origin12();
    assert.equal(O.vw, 390);
    assert.ok(O.inView && O.shown && O.top >= O.barTop && O.bottom <= O.barBottom, "in the bar's row on the phone: " + JSON.stringify(O));
    assert.ok(O.sw <= O.vw, "no sideways scroll on the phone: " + JSON.stringify(O));
    assert.ok(O.aria === "Originating session: " + label && O.tip.length > 0, "the whole label in its aria-label, a tooltip: " + JSON.stringify(O));
    await evaluate(`document.getElementById('origin').click()`, tab12);
    O = await origin12();
    assert.ok(O.pressed === "true" && O.filter.startsWith("session:") && O.inView && O.top >= O.barTop &&
      O.bottom <= O.barBottom && O.sw <= O.vw, "a tap filters to the session, the pill in the row: " + JSON.stringify(O));
    await evaluate(`document.getElementById('origin').click()`, tab12);
    O = await origin12();
    assert.ok(O.pressed === "false" && O.filter === "", "another tap clears it: " + JSON.stringify(O));
  }
  ok("FHA-M20: on a 390x844 phone the pill is in the bar's row, its whole label in its aria-label; a tap filters to its session, another clears it");
  await stopApp(a12);

  // --- FHA-M21 (FHA-AREQ26): any part of an id in the Go to box ------------
  const state13 = join(root, "state13");
  const q13 = (id, title, at, sub = "queue", extra = {}) => {
    const dir = join(state13, sub, id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      html_entry: "index.html", asker: "host-j:window-" + id.slice(-3), ...extra }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1><form class=ah-stack>" +
      "<label for=n>Note</label><input id=n type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  };
  const J1 = "q-20261218T115459-2230a1", JA = "q-20261217T090000-5e1f2a", JW = "q-20261216T080000-9c0d3b";
  const S1 = "q-20261218T120000-abc111", S2 = "q-20261218T120100-abc222", S3 = "q-20261215T070000-abc333";
  q13(J1, "Jump pending", "2026-12-18T11:54:59Z");
  q13(S1, "Shared one", "2026-12-18T12:00:00Z");
  q13(S2, "Shared two", "2026-12-18T12:01:00Z");
  q13(JA, "Jump answered", "2026-12-17T09:00:00Z");
  q13(S3, "Shared three", "2026-12-15T07:00:00Z");
  mkdirSync(join(state13, "answers"), { recursive: true });
  for (const id of [JA, S3])
    writeFileSync(join(state13, "answers", id + ".json"), JSON.stringify({ id, answered_at: "2026-12-18T08:05:00.000Z",
      surface: "tui", response: { note: "done" }, values: { note: "done" }, comment: "", revision: 1 }));
  q13(JW, "Jump withdrawn", "2026-12-16T08:00:00Z", "withdrawn");
  // Vacuity guard: five questions across queue/, answers/ and withdrawn/; 2230a1 in one id, abc in three.
  const ids13 = [...readdirSync(join(state13, "queue")), ...readdirSync(join(state13, "withdrawn"))];
  assert.equal(ids13.length, 6);
  assert.equal(readdirSync(join(state13, "answers")).length, 2);
  assert.equal(ids13.filter((i) => i.includes("2230a1")).length, 1);
  assert.equal(ids13.filter((i) => i.includes("abc")).length, 3);
  const a13 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state13,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a13);
  const url13 = await firstLine(a13.stdout, /(http:\/\/\S+)/, 10000);
  const tab13 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab13);
  const shows13 = (title) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    ${FD} && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === ${JSON.stringify(title)}`,
    "the tab shows " + title, 8000, tab13);
  const key13 = async (key, code, vk) => {
    await send("Input.dispatchKeyEvent", { type: "rawKeyDown", key, code, windowsVirtualKeyCode: vk }, tab13);
    if (key === "Enter") await send("Input.dispatchKeyEvent", { type: "char", key, code, text: "\r", windowsVirtualKeyCode: vk }, tab13);
    await send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: vk }, tab13);
  };
  const typeGoto13 = async (text) => {
    await evaluate(`(() => { const b = document.getElementById('goto-id'); b.focus(); b.value = ''; return true; })()`, tab13);
    await send("Input.insertText", { text }, tab13);
  };
  const view13 = () => evaluate(`(() => { const l = document.getElementById('goto-list'), b = document.getElementById('goto-id');
    const rows = Array.from(l.querySelectorAll('.gm')).map((r) => { const c = r.getBoundingClientRect();
      return { id: r.getAttribute('data-id'), text: r.textContent, sel: r.classList.contains('sel'), h: c.height,
        left: c.left, right: c.right, top: c.top, bottom: c.bottom,
        st: r.querySelector('.gm-st') && r.querySelector('.gm-st').textContent,
        origin: r.querySelector('.gm-o') && r.querySelector('.gm-o').textContent,
        title: r.querySelector('.gm-t') && r.querySelector('.gm-t').textContent }; });
    const lr = l.getBoundingClientRect(), br = b.getBoundingClientRect();
    return { open: !l.hidden && lr.height > 0, rows, listLeft: lr.left, listRight: lr.right, listTop: lr.top,
      boxBottom: br.bottom, expanded: b.getAttribute('aria-expanded'),
      title: document.getElementById('title').textContent, search: location.search,
      notice: document.getElementById('notice').textContent, noticeClass: document.getElementById('notice').className,
      bad: b.classList.contains('bad'), banner: document.getElementById('record-banner').className,
      vw: window.innerWidth, sw: document.documentElement.scrollWidth }; })()`, tab13);
  const listShows13 = (n) => waitFor(`!document.getElementById('goto-list').hidden &&
    document.getElementById('goto-list').querySelectorAll('.gm').length === ${n}`, "the picker lists the " + n, 8000, tab13);
  const current13 = async () => (await (await fetch(url13 + "api/state")).json()).current.id;

  await send("Page.navigate", { url: url13 + "?q=" + S1 }, tab13);
  await shows13("Shared one");
  const terminal13 = await current13();
  assert.equal(await evaluate(`document.getElementById('goto-id').placeholder`, tab13), "Find: id, #tag, session…");
  // A unique suffix of a pending question, Enter: straight there, interactive.
  await typeGoto13("2230a1");
  await key13("Enter", "Enter", 13);
  await shows13("Jump pending");
  let V13 = await view13();
  assert.equal(V13.search, "?q=" + J1);
  assert.equal(V13.banner.includes("on"), false);
  assert.equal(V13.open, false);
  assert.equal(await evaluate(`${FD}.querySelector('[data-ah-submit]').disabled`, tab13), false);
  assert.equal(await current13(), terminal13);
  // The question it replaced went onto the tab's history: Prev goes back to it.
  await evaluate(`(document.getElementById('prev').click(), true)`, tab13);
  await shows13("Shared one");
  ok("FHA-M21: 2230a1 + Enter goes to q-…-2230a1 (pending, interactive, ?q= the whole id); Prev back; nothing else moves");

  // Unique parts of an answered and a withdrawn id: their read-only views.
  await typeGoto13("5E1F2A");
  await key13("Enter", "Enter", 13);
  await waitFor(`document.getElementById('record-banner').classList.contains('answered') &&
    document.getElementById('title').textContent === 'Jump answered'`, "the answered question by part of its id", 8000, tab13);
  assert.equal((await view13()).search, "?q=" + JA);
  await typeGoto13("9c0d3b");
  await evaluate(`(document.getElementById('goto-go').click(), true)`, tab13);
  await waitFor(`document.getElementById('record-banner').classList.contains('withdrawn') &&
    document.getElementById('title').textContent === 'Jump withdrawn'`, "the withdrawn question by part of its id", 8000, tab13);
  assert.equal((await view13()).search, "?q=" + JW);
  ok("FHA-M21: a unique part of an answered id and of a withdrawn id opens its read-only view (5E1F2A, 9c0d3b)");

  // A part three share: listed live, ↓ ↓ Enter goes to the second.
  await typeGoto13("abc");
  await listShows13(3);
  V13 = await view13();
  assert.deepEqual(V13.rows.map((r) => r.id), [S2, S1, S3]);       // pending newest first, then the answered one
  assert.deepEqual(V13.rows.map((r) => r.st), ["pending", "pending", "answered"]);
  assert.deepEqual(V13.rows.map((r) => r.title), ["Shared two", "Shared one", "Shared three"]);
  assert.equal(V13.rows[0].origin, "From host-j:window-222");
  assert.ok(V13.rows.every((r) => !r.sel) && V13.expanded === "true", JSON.stringify(V13));
  assert.ok(V13.listTop >= V13.boxBottom - 1 && V13.listLeft >= 0 && V13.listRight <= V13.vw, "below the box: " + JSON.stringify(V13));
  assert.equal(V13.title, "Jump withdrawn");                         // listing moves nothing
  await key13("ArrowDown", "ArrowDown", 40);
  await key13("ArrowDown", "ArrowDown", 40);
  V13 = await view13();
  assert.deepEqual(V13.rows.map((r) => r.sel), [false, true, false]);
  await key13("Enter", "Enter", 13);
  await shows13("Shared one");
  V13 = await view13();
  assert.equal(V13.search, "?q=" + S1);
  assert.equal(V13.open, false);
  ok("FHA-M21: a part three questions share lists them live below the box (id, status, origin, title); ↓ ↓ Enter goes to the second");

  // Enter before the list is there: the picker opens, the first picked; a click goes.
  await typeGoto13("abc");
  await key13("Enter", "Enter", 13);
  await listShows13(3);
  V13 = await view13();
  assert.equal(V13.rows[0].sel, true);
  assert.equal(V13.title, "Shared one");
  assert.match(V13.notice, /^3 questions match abc/);
  const c13 = await evaluate(`(() => { const r = document.querySelector('#goto-list .gm[data-id="${S3}"]').getBoundingClientRect();
    const x = r.left + r.width / 2, y = r.top + r.height / 2, hit = document.elementFromPoint(x, y);
    return { x, y, hit: !!hit && !!hit.closest('.gm') && hit.closest('.gm').getAttribute('data-id') }; })()`, tab13);
  assert.equal(c13.hit, S3, "the row is what is drawn there");
  for (const type of ["mousePressed", "mouseReleased"])
    await send("Input.dispatchMouseEvent", { type, x: c13.x, y: c13.y, button: "left", clickCount: 1 }, tab13);
  await waitFor(`document.getElementById('record-banner').classList.contains('answered') &&
    document.getElementById('title').textContent === 'Shared three'`, "a click on the answered row", 8000, tab13);
  assert.equal((await view13()).search, "?q=" + S3);
  // Esc closes it, nothing moves.
  await typeGoto13("abc");
  await listShows13(3);
  await key13("Escape", "Escape", 27);
  V13 = await view13();
  assert.equal(V13.open, false);
  assert.equal(V13.title, "Shared three");
  ok("FHA-M21: Enter on a shared part opens the picker with the first picked; a click on a row goes there; Esc closes it");

  // Negative control: nothing matches; not an id.
  const before13 = await view13();
  await typeGoto13("zzzzzz");
  await key13("Enter", "Enter", 13);
  await waitFor(`document.getElementById('notice').textContent === 'No question matches: zzzzzz'`, "No question matches", 8000, tab13);
  V13 = await view13();
  assert.equal(V13.noticeClass, "error");
  assert.equal(V13.bad, true);
  assert.equal(V13.search, before13.search);
  assert.equal(V13.title, before13.title);
  await typeGoto13("../secret");
  await key13("Enter", "Enter", 13);
  V13 = await view13();
  assert.match(V13.notice, /^No question matches: \.\.\/secret/);
  assert.equal(V13.search, before13.search);
  assert.equal((await fetch(url13 + "api/questions/resolve?q=2230a1")).status, 200);
  assert.equal((await fetch(url13 + "api/questions/resolve?q=..%2Fsecret")).status, 400);
  assert.equal(await current13(), terminal13);
  ok("FHA-M21: zzzzzz says No question matches (box outlined), ../secret is not an id; the tab and the terminal stay");

  // The phone: by taps.
  await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 3, mobile: true }, tab13);
  await send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 }, tab13);
  const tap13 = async (expr) => {
    const c = await evaluate(`(() => { const el = (${expr}); if (!el) return null;
      el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
      const hit = document.elementFromPoint(x, y);
      return { x, y, hit: hit === el || el.contains(hit) }; })()`, tab13);
    assert.ok(c, "nothing to tap: " + expr);
    assert.ok(c.hit, "something else is drawn over " + expr);
    await send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: c.x, y: c.y }] }, tab13);
    await send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] }, tab13);
  };
  // Go to waits behind its toggle on the phone (FHA-M17): opened first.
  const tapType13 = async (text) => {
    if (await evaluate(`document.getElementById('goto-id').getBoundingClientRect().height === 0`, tab13)) {
      await tap13(`document.getElementById('goto-toggle')`);
      await waitFor(`document.getElementById('goto-id').getBoundingClientRect().height > 0`, "Go to opened", 4000, tab13);
    }
    await tap13(`document.getElementById('goto-id')`);
    await evaluate(`(document.getElementById('goto-id').value = '', true)`, tab13);
    await send("Input.insertText", { text }, tab13);
  };
  await send("Page.navigate", { url: url13 + "?q=" + S1 }, tab13);
  await shows13("Shared one");
  await tapType13("2230a1");
  await tap13(`document.getElementById('goto-go')`);
  await shows13("Jump pending");
  assert.equal((await view13()).search, "?q=" + J1);
  await tapType13("5e1f2a");
  await tap13(`document.getElementById('goto-go')`);
  await waitFor(`document.getElementById('record-banner').classList.contains('answered') &&
    document.getElementById('title').textContent === 'Jump answered'`, "the answered one on the phone", 8000, tab13);
  ok("FHA-M21: on a 390x844 phone, 2230a1 then 5e1f2a and Go (taps) go to the pending and the answered question");
  await tapType13("abc");
  await tap13(`document.getElementById('goto-go')`);
  await listShows13(3);
  await sleep(200);
  V13 = await view13();
  assert.equal(V13.vw, 390);
  for (const r of V13.rows) {
    assert.ok(r.h >= 44, "a 44 px row: " + JSON.stringify(r));
    assert.ok(r.left >= 0 && r.right <= V13.vw, "inside the screen: " + JSON.stringify(r));
  }
  assert.ok(V13.listLeft >= 0 && V13.listRight <= V13.vw, "the picker inside the screen: " + JSON.stringify(V13));
  assert.ok(V13.sw <= V13.vw, "no sideways scroll with the picker open: " + JSON.stringify(V13));
  await tap13(`document.querySelector('#goto-list .gm[data-id="${S2}"]')`);
  await shows13("Shared two");
  V13 = await view13();
  assert.equal(V13.search, "?q=" + S2);
  assert.equal(V13.open, false);
  assert.ok(V13.sw <= V13.vw, JSON.stringify(V13));
  await tapType13("zzzzzz");
  await tap13(`document.getElementById('goto-go')`);
  await waitFor(`document.getElementById('notice').textContent === 'No question matches: zzzzzz'`, "No question matches on the phone", 8000, tab13);
  assert.equal((await view13()).title, "Shared two");
  ok("FHA-M21: on the phone the picker's rows are 44 px inside the screen, no sideways scroll; a tapped row goes there; zzzzzz stays");
  await stopApp(a13);

  // --- FHA-M22 (FHA-REQ27): question tags and the tag / session filter ----
  const state14 = join(root, "state14");
  const q14 = (id, title, at, extra) => {
    const dir = join(state14, "queue", id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id, title, type: "custom_form", created_at: at,
      html_entry: "index.html", manager: "", ...extra }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>" + title + "</h1><form class=ah-stack>" +
      "<label for=n>Note</label><input id=n type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  };
  const DESK = "sitting-at:desk-pc";
  q14("tq-01", "Desk one", "2026-12-23T09:00:00Z", { asker: "host-a:w1", tags: [DESK, "release"] });
  q14("tq-02", "Laptop one", "2026-12-23T09:01:00Z", { asker: "host-b:w2", tags: ["sitting-at:laptop"] });
  q14("tq-03", "Desk two", "2026-12-23T09:02:00Z", { asker: "host-c:w3", tags: ["Sitting-At:Desk-PC"] });
  q14("tq-04", "Untagged", "2026-12-23T09:03:00Z", { asker: "host-a:w1" });
  q14("tq-05", "Desk three", "2026-12-23T09:04:00Z", { asker: "host-d:w4", tags: [DESK] });
  q14("tq-06", "Spaced tag", "2026-12-23T09:05:00Z", { asker: "host-b:w2", tags: ["release 1.4"] });
  // Vacuity guard: the tags are on disk, three questions carry the desk tag
  // (two spellings), three do not; tq-04 has none.
  const disk14 = (id) => JSON.parse(readFileSync(join(state14, "queue", id, "request.json"), "utf8"));
  const desk14 = readdirSync(join(state14, "queue")).filter((id) =>
    (disk14(id).tags || []).some((t) => t.toLowerCase() === DESK));
  assert.deepEqual(desk14.sort(), ["tq-01", "tq-03", "tq-05"]);
  assert.equal(disk14("tq-04").tags, undefined);
  const a14 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state14,
    "--undo-window-secs", "30"], { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a14);
  const url14 = await firstLine(a14.stdout, /(http:\/\/\S+)/, 10000);
  const tab14 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab14);
  const shows14 = (title) => waitFor(`document.getElementById('title').textContent === ${JSON.stringify(title)} &&
    ${FD} && ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === ${JSON.stringify(title)}`,
    "the tab shows " + title, 8000, tab14);
  const view14 = () => evaluate(`(() => { const $ = (id) => document.getElementById(id);
    const box = (e) => { const r = e.getBoundingClientRect();
      return { l: r.left, r: r.right, t: r.top, b: r.bottom, w: r.width, h: r.height }; };
    const tags = Array.from($('tags').querySelectorAll('button.tag')).map((b) => ({ text: b.textContent,
      tag: b.getAttribute('data-tag'), filter: b.getAttribute('data-filter'), pressed: b.getAttribute('aria-pressed'),
      type: b.type, ...box(b) }));
    return { title: $('title').textContent, pos: $('pos').textContent, search: location.search,
      filter: $('search-input').value, count: $('search-count').textContent, countZero: $('search-count').className === 'zero',
      clearShown: !$('search-clear').hidden, zero: !$('search-zero').hidden, zeroText: $('search-zero-text').textContent,
      tagsHidden: $('tags').hidden, tags, origin: $('origin').textContent, originType: $('origin').type,
      originTag: $('origin').tagName, originPressed: $('origin').getAttribute('aria-pressed'),
      originFilter: $('origin').getAttribute('data-filter'), originBox: box($('origin')), tagbar: box($('tagbar')),
      bar: box($('bar')), input: box($('search-input')), placeholder: $('search-input').placeholder,
      notice: $('notice').textContent, vw: innerWidth, sw: document.documentElement.scrollWidth }; })()`, tab14);
  const key14 = async (key, code, vk) => {
    await send("Input.dispatchKeyEvent", { type: "rawKeyDown", key, code, windowsVirtualKeyCode: vk }, tab14);
    if (key === "Enter") await send("Input.dispatchKeyEvent", { type: "char", key, code, text: "\r", windowsVirtualKeyCode: vk }, tab14);
    await send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: vk }, tab14);
  };
  const typeSearch14 = async (text) => {
    await evaluate(`(() => { const b = document.getElementById('search-input'); b.focus(); b.select(); return true; })()`, tab14);
    await send("Input.insertText", { text }, tab14);
  };
  const filterIs14 = (q) => waitFor(`document.getElementById('search-input').value === ${JSON.stringify(q)} &&
    new URLSearchParams(location.search).get('filter') === ${JSON.stringify(q === "" ? null : q)}`,
    "the filter is " + JSON.stringify(q), 4000, tab14);
  const next14 = () => evaluate(`(document.getElementById('next').click(), true)`, tab14);
  const prev14 = () => evaluate(`(document.getElementById('prev').click(), true)`, tab14);
  const cycle14 = async (n, step = next14) => {
    const seen = [];
    for (let i = 0; i < n; i++) {
      const before = await evaluate(`document.getElementById('title').textContent`, tab14);
      await step();
      await waitFor(`document.getElementById('title').textContent !== ${JSON.stringify(before)} && ${FD} &&
        ${FD}.querySelector('h1') && ${FD}.querySelector('h1').textContent === document.getElementById('title').textContent`,
        "moved from " + before, 8000, tab14);
      seen.push(await evaluate(`document.getElementById('title').textContent`, tab14));
    }
    return seen;
  };

  await send("Page.navigate", { url: url14 + "?q=tq-01" }, tab14);
  await shows14("Desk one");
  await waitFor(`document.querySelectorAll('#tags button.tag').length === 2`, "the tags of tq-01", 4000, tab14);
  let V14 = await view14();
  assert.deepEqual(V14.tags.map((t) => t.text), ["#" + DESK, "#release"]);
  assert.ok(V14.tags.every((t) => t.type === "button" && t.pressed === "false" && t.w > 0), JSON.stringify(V14.tags));
  assert.equal(V14.originTag, "BUTTON");
  assert.equal(V14.originType, "button");
  assert.equal(V14.origin, "From host-a:w1");
  assert.equal(V14.originPressed, "false");
  assert.equal(V14.placeholder, "Filter by tag or session…");
  assert.ok(V14.tagbar.t >= V14.bar.b - 1 && V14.sw <= V14.vw, "the tagbar under the bar: " + JSON.stringify(V14));
  assert.equal(V14.pos, "1/6");
  // The state carries the same tags.
  const st14 = await (await fetch(url14 + "api/questions/tq-01")).json();
  assert.deepEqual(st14.tags, [DESK, "release"]);
  ok("FHA-M22: the tab shows its question's tags as #pills (buttons) beside From <session> (a button too), under the bar");

  await evaluate(`(document.getElementById('next').click(), true)`, tab14);
  await shows14("Laptop one");
  await evaluate(`(document.getElementById('goto-id').value = 'tq-04', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Untagged");
  V14 = await view14();
  assert.ok(V14.tagsHidden && V14.tags.length === 0, "negative control: no tags, no pills: " + JSON.stringify(V14));
  assert.equal(V14.origin, "From host-a:w1");
  ok("FHA-M22: negative control: a question without tags shows no pills; Next and Go to redraw them");

  // A tag pill: the filter, ?filter=, the position within the matches.
  await evaluate(`(document.getElementById('goto-id').value = 'tq-01', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Desk one");
  await evaluate(`(document.querySelector('#tags button.tag[data-tag="${DESK}"]').click(), true)`, tab14);
  await filterIs14("tag:" + DESK);
  V14 = await view14();
  assert.equal(V14.pos, "1/3 matching (6 pending)");
  assert.equal(V14.count, "3 matches");
  assert.ok(V14.clearShown && !V14.zero, JSON.stringify(V14));
  assert.equal(V14.tags.find((t) => t.tag === DESK).pressed, "true");
  assert.equal(V14.title, "Desk one");                          // it matches: it stays
  assert.deepEqual(await evaluate(`window.__ahMatchingIds()`, tab14), ["tq-01", "tq-03", "tq-05"]);
  assert.deepEqual(await cycle14(5), ["Desk two", "Desk three", "Desk one", "Desk two", "Desk three"]);
  assert.deepEqual(await cycle14(2, prev14), ["Desk two", "Desk one"]);
  ok("FHA-M22: a tag pill filters to tag:<t> (?filter=, 1/3 matching (6 pending)); Next and Prev cycle only its three questions");

  // The active pill again: cleared.
  await evaluate(`(document.querySelector('#tags button.tag[data-tag="${DESK}"]').click(), true)`, tab14);
  await filterIs14("");
  V14 = await view14();
  assert.equal(V14.pos, "1/6");
  assert.ok(!V14.clearShown && V14.count === "" && V14.tags.every((t) => t.pressed === "false"), JSON.stringify(V14));
  assert.deepEqual(await cycle14(1), ["Laptop one"]);          // outside the tag: the whole queue again
  ok("FHA-M22: a click on the active pill clears the filter; Next walks the whole queue again");

  // #origin: the session filter.
  await evaluate(`(document.getElementById('goto-id').value = 'tq-02', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Laptop one");
  await evaluate(`(document.getElementById('origin').click(), true)`, tab14);
  await filterIs14("session:host-b:w2");
  V14 = await view14();
  assert.equal(V14.originPressed, "true");
  assert.equal(V14.pos, "1/2 matching (6 pending)");
  assert.deepEqual(await cycle14(3), ["Spaced tag", "Laptop one", "Spaced tag"]);
  V14 = await view14();
  assert.equal(V14.originPressed, "true");                      // the same session
  // The pill of a tag with a space quotes it.
  await evaluate(`(document.querySelector('#tags button.tag').click(), true)`, tab14);
  await filterIs14('tag:"release 1.4"');
  assert.equal((await view14()).pos, "1/1 matching (6 pending)");
  ok("FHA-M22: a click on From <session> filters to session:<key>; Next cycles that session's two; a tag with a space is quoted");

  // Typed: a tag name, a session name; Enter moves a tab outside the matches.
  await evaluate(`(document.getElementById('goto-id').value = 'tq-02', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Laptop one");
  await typeSearch14("desk-pc");
  await waitFor(`document.getElementById('search-count').textContent === '3 matches'`, "desk-pc: 3 matches (live)", 4000, tab14);
  assert.equal((await view14()).title, "Laptop one");          // typing alone does not move the tab
  await key14("Enter", "Enter", 13);
  await shows14("Desk one");                                    // Enter: the first match
  await filterIs14("desk-pc");
  assert.deepEqual(await cycle14(3), ["Desk two", "Desk three", "Desk one"]);
  await typeSearch14("host-a:w1");
  await waitFor(`document.getElementById('search-count').textContent === '2 matches'`, "a session name: 2 matches", 4000, tab14);
  await key14("Enter", "Enter", 13);
  await filterIs14("host-a:w1");
  assert.deepEqual(await cycle14(2), ["Untagged", "Desk one"]);
  await typeSearch14("from:host-c:w3 #sitting-at:desk-pc");
  await key14("Enter", "Enter", 13);
  await shows14("Desk two");
  assert.equal((await view14()).pos, "1/1 matching (6 pending)");
  ok("FHA-M22: typing a tag name or a session name filters live (the badge); Enter goes to the first match; terms AND");

  // Esc clears.
  await evaluate(`document.getElementById('search-input').focus()`, tab14);
  await key14("Escape", "Escape", 27);
  await filterIs14("");
  assert.equal((await view14()).title, "Desk two");
  ok("FHA-M22: Esc in the box clears the filter; the tab stays where it is");

  // The Find box (FHA-REQ28) takes a tag too: it goes to a question the tag
  // finds and keeps the text as the tab's filter; words of a title work.
  // falsifying_mutation: in goTo, answer `!p` with gotoBad — this case fails.
  const find14 = (text) => evaluate(`(document.getElementById('goto-id').value = ${JSON.stringify(text)},
    document.getElementById('goto').requestSubmit(), true)`, tab14);
  await find14("#sitting-at:desk-pc");
  await filterIs14("#sitting-at:desk-pc");
  await shows14("Desk one");
  await find14("desk two");
  await shows14("Desk two");
  await find14("no such words");
  await waitFor(`document.getElementById('notice').textContent === 'No question matches: no such words'`, "no match", 4000, tab14);
  assert.equal((await view14()).title, "Desk two");
  await evaluate(`document.getElementById('search-input').focus()`, tab14);
  await key14("Escape", "Escape", 27);
  await filterIs14("");
  ok("FHA-REQ28: the Find box takes a tag (kept as the filter) and words of a title; no match moves nothing");

  // A tags-only rewrite: the pills change, the page and its draft stay.
  await evaluate(`(document.getElementById('goto-id').value = 'tq-04', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Untagged");
  await waitFor(`${F}.AhFeedback`, "the page's kit", 4000, tab14);
  await evaluate(`(() => { const w = ${F}; w.__notReloaded = true; const i = ${FD}.getElementById('n'); i.focus(); return true; })()`, tab14);
  await send("Input.insertText", { text: "my draft words" }, tab14);
  assert.equal(await evaluate(`${FD}.getElementById('n').value`, tab14), "my draft words");
  const r04 = disk14("tq-04");
  writeFileSync(join(state14, "queue", "tq-04", "request.json"),
    JSON.stringify({ ...r04, tags: ["fresh-tag", DESK], updated_at: "2026-12-23T10:00:00Z" }));
  await waitFor(`document.querySelectorAll('#tags button.tag').length === 2`, "the new tags shown", 8000, tab14);
  V14 = await view14();
  assert.deepEqual(V14.tags.map((t) => t.text), ["#fresh-tag", "#" + DESK]);
  assert.equal(await evaluate(`${F}.__notReloaded === true && ${FD}.getElementById('n').value`, tab14), "my draft words");
  assert.ok(!/Updated/.test(V14.notice), "no reload notice: " + V14.notice);
  const st04 = await (await fetch(url14 + "api/questions/tq-04")).json();
  assert.deepEqual(st04.tags, ["fresh-tag", DESK]);
  // It is now one of the desk tag's matches.
  await evaluate(`(document.querySelector('#tags button.tag[data-tag="${DESK}"]').click(), true)`, tab14);
  await filterIs14("tag:" + DESK);
  assert.equal((await view14()).pos, "3/4 matching (6 pending)");
  assert.equal(await evaluate(`${F}.__notReloaded === true && ${FD}.getElementById('n').value`, tab14), "my draft words");
  ok("FHA-M22: tags rewritten in request.json show live; the page is not reloaded and the typed draft stays; it joins the filter");

  // The zero-match state: the typed text kept, the tab where it was.
  await typeSearch14("tag:none-such");
  await key14("Enter", "Enter", 13);
  await waitFor(`!document.getElementById('search-zero').hidden`, "the zero-match notice", 4000, tab14);
  V14 = await view14();
  assert.equal(V14.zeroText, "0 matches for “tag:none-such”");
  assert.equal(V14.filter, "tag:none-such");
  assert.ok(V14.countZero && V14.count === "0 matches", JSON.stringify(V14));
  assert.equal(V14.title, "Untagged");
  await next14();
  await sleep(400);
  assert.equal((await view14()).title, "Untagged");             // Next moves nothing
  assert.equal(await evaluate(`${FD}.getElementById('n').value`, tab14), "my draft words");
  await evaluate(`(document.getElementById('search-zero-clear').click(), true)`, tab14);
  await filterIs14("");
  V14 = await view14();
  assert.ok(!V14.zero && V14.pos === "4/6", JSON.stringify(V14));
  ok("FHA-M22: negative control: tag:none-such says 0 matches for “tag:none-such” (text kept); Next moves nothing; Clear filter clears");

  // ?filter= in a new tab's URL: activated once (a question outside it gives way).
  await send("Page.navigate", { url: url14 + "?q=tq-02&filter=" + encodeURIComponent("tag:" + DESK) }, tab14);
  await shows14("Desk one");
  V14 = await view14();
  assert.equal(V14.filter, "tag:" + DESK);
  assert.equal(new URLSearchParams(V14.search).get("q"), "tq-01");
  ok("FHA-M22: ?q=<id>&filter=<query> opens with the filter on, on its first match");

  // Send within the filter: the next unheld match.
  await evaluate(`(document.getElementById('goto-id').value = 'tq-03', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Desk two");
  await waitFor(`${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "the kit", 4000, tab14);
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`, tab14);
  await shows14("Desk one");
  assert.equal((await view14()).filter, "tag:" + DESK);
  // Prev still reaches the held one.
  await cycle14(1, prev14);
  await waitFor(`document.getElementById('title').textContent === 'Desk two' && /Undo|Cancel/i.test(document.body.innerText)`,
    "Prev reaches the held send", 8000, tab14);
  ok("FHA-M22: Send within the filter goes to the next unheld match; Prev still reaches the held send");

  // The phone: the tagbar its own row, 44 px controls, nothing sideways.
  await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 3, mobile: true }, tab14);
  await send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 }, tab14);
  const tap14 = async (expr) => {
    const c = await evaluate(`(() => { const el = (${expr}); if (!el) return null;
      el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
      const hit = document.elementFromPoint(x, y);
      return { x, y, hit: hit === el || el.contains(hit) }; })()`, tab14);
    assert.ok(c, "nothing to tap: " + expr);
    assert.ok(c.hit, "something else is drawn over " + expr);
    await send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: c.x, y: c.y }] }, tab14);
    await send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] }, tab14);
  };
  await send("Page.navigate", { url: url14 + "?q=tq-01" }, tab14);
  await shows14("Desk one");
  await waitFor(`document.querySelectorAll('#tags button.tag').length === 2`, "the tags on the phone", 4000, tab14);
  await sleep(200);
  V14 = await view14();
  assert.equal(V14.vw, 390);
  assert.ok(V14.sw <= V14.vw, "nothing sideways: " + JSON.stringify(V14));
  assert.ok(V14.tagbar.t >= V14.bar.b - 1 && V14.input.h >= 44 && V14.input.r <= V14.vw,
    "the tagbar its own row, the box 44 px: " + JSON.stringify(V14));
  assert.ok(V14.tags.every((t) => t.h >= 36 && t.l >= 0 && t.r <= V14.vw), "the pills on screen: " + JSON.stringify(V14.tags));
  await tap14(`document.querySelector('#tags button.tag[data-tag="${DESK}"]')`);
  await filterIs14("tag:" + DESK);
  // tq-04 carries the desk tag since the rewrite above; tq-03 was sent.
  const phoneM = await evaluate(`window.__ahMatchingIds()`, tab14);
  assert.ok(phoneM.includes("tq-04") && phoneM.length >= 3, JSON.stringify(phoneM));
  const deskTitles = new Set(["Desk one", "Desk two", "Desk three", "Untagged"]);
  for (const t of await cycle14(4)) assert.ok(deskTitles.has(t), "Next stays in the tag on the phone: " + t);
  V14 = await view14();
  assert.ok(V14.sw <= V14.vw, JSON.stringify(V14));
  await evaluate(`(document.getElementById('goto-id').value = 'tq-04', document.getElementById('goto').requestSubmit(), true)`, tab14);
  await shows14("Untagged");
  await tap14(`document.getElementById('origin')`);
  await filterIs14("session:host-a:w1");
  assert.match((await view14()).pos, /^2\/2 matching \([56] pending\)$/);   // tq-03's send may be written by now
  await typeSearch14("tag:none-such");
  await key14("Enter", "Enter", 13);
  await waitFor(`!document.getElementById('search-zero').hidden`, "the zero-match notice on the phone", 4000, tab14);
  V14 = await view14();
  assert.ok(V14.sw <= V14.vw && V14.title === "Untagged", JSON.stringify(V14));
  await tap14(`document.getElementById('search-zero-clear')`);
  await filterIs14("");
  ok("FHA-M22: on a 390x844 phone the tags and the box are a row of their own (44 px), nothing sideways; taps filter by tag and session; 0 matches clears");
  await stopApp(a14);

  // --- FHA-M22 (FHA-REQ27): HTML metacharacters in tags, session and filter (XSS)
  const state15 = join(root, "state15");
  const XSS_TAG = '<img src=x onerror="window.__xssTag=1">', AMP_TAG = "&<b>tag</b>";
  const XSS_ASKER = '<svg onload="window.__xssSession=1">', XSS_FILTER = "<script>window.__xssFilter=1</script>";
  {
    const dir = join(state15, "queue", "tq-x1");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "request.json"), JSON.stringify({ id: "tq-x1", title: "Metacharacters", type: "custom_form",
      created_at: "2026-12-23T11:00:00Z", html_entry: "index.html", asker: XSS_ASKER, manager: "", tags: [XSS_TAG, AMP_TAG] }));
    writeFileSync(join(dir, "index.html"), kitHead + "<h1>Metacharacters</h1><form class=ah-stack>" +
      "<label for=n>Note</label><input id=n type=text name=note value=''>" +
      "<div class=ah-actions><button data-ah-submit>Send</button></div></form></body></html>");
  }
  // Vacuity guard: the payloads are on disk as written.
  assert.deepEqual(JSON.parse(readFileSync(join(state15, "queue", "tq-x1", "request.json"), "utf8")).tags, [XSS_TAG, AMP_TAG]);
  const a15 = spawn(bin, ["--no-tui", "--host", "127.0.0.1", "--port", "0", "--dir", state15],
    { stdio: ["ignore", "pipe", "inherit"] });
  children.push(a15);
  const url15 = await firstLine(a15.stdout, /(http:\/\/\S+)/, 10000);
  const tab15 = await newTab();
  await send("Emulation.setDeviceMetricsOverride", { width: 1000, height: 760, deviceScaleFactor: 1, mobile: false }, tab15);
  await send("Page.navigate", { url: url15 + "?q=tq-x1" }, tab15);
  await waitFor(`document.getElementById('title').textContent === 'Metacharacters' &&
    document.querySelectorAll('#tags button.tag').length === 2`, "the metacharacter question", 8000, tab15);
  await sleep(300);                                            // an onerror / onload would have run by now
  const xss15 = () => evaluate(`(() => { const $ = (id) => document.getElementById(id);
    const tags = Array.from(document.querySelectorAll('#tags button.tag'));
    const label = document.querySelector('#origin .label');
    const inside = (els) => els.reduce((n, e) => n + (e ? e.querySelectorAll('img, svg, b, script').length : 0), 0);
    return { xssTag: typeof window.__xssTag, xssSession: typeof window.__xssSession, xssFilter: typeof window.__xssFilter,
      tagText: tags.map((b) => b.textContent), tagHtml: tags.map((b) => b.innerHTML),
      labelText: label && label.textContent, labelHtml: label && label.innerHTML,
      zeroShown: !$('search-zero').hidden, zeroText: $('search-zero-text').textContent, zeroHtml: $('search-zero-text').innerHTML,
      injected: inside([...tags, label, $('search-zero-text')]),
      anywhere: document.querySelectorAll('body img[src="x"], body svg[onload], #tagbar script, #bar script').length }; })()`, tab15);
  let X = await xss15();
  assert.equal(X.xssTag, "undefined", "a tag ran script: " + JSON.stringify(X));
  assert.equal(X.xssSession, "undefined", "the session ran script: " + JSON.stringify(X));
  assert.deepEqual(X.tagText, ["#" + XSS_TAG, "#" + AMP_TAG]);
  assert.deepEqual(X.tagHtml, ['#&lt;img src=x onerror="window.__xssTag=1"&gt;', "#&amp;&lt;b&gt;tag&lt;/b&gt;"]);
  assert.equal(X.labelText, XSS_ASKER);
  assert.equal(X.labelHtml, '&lt;svg onload="window.__xssSession=1"&gt;');
  assert.equal(X.injected, 0, JSON.stringify(X));
  assert.equal(X.anywhere, 0, JSON.stringify(X));
  ok("FHA-M22 XSS: tags <img onerror> and &<b>tag</b> and session <svg onload> render as text (escaped innerHTML, no elements, no script ran)");

  // The pills still filter to those exact values.
  await evaluate(`(document.querySelectorAll('#tags button.tag')[0].click(), true)`, tab15);
  await waitFor(`document.getElementById('search-count').textContent === '1 match'`, "the metacharacter tag filters", 4000, tab15);
  assert.equal(await evaluate(`document.getElementById('search-input').value`, tab15),
    'tag:"<img src=x onerror=\\"window.__xssTag=1\\">"');
  await evaluate(`(document.getElementById('origin').click(), true)`, tab15);
  await waitFor(`document.getElementById('search-count').textContent === '1 match'`, "the metacharacter session filters", 4000, tab15);
  // The filter box: a script typed in, the zero-match banner echoing it as text.
  await evaluate(`(() => { const b = document.getElementById('search-input'); b.focus(); b.select(); return true; })()`, tab15);
  await send("Input.insertText", { text: XSS_FILTER }, tab15);
  await send("Input.dispatchKeyEvent", { type: "rawKeyDown", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 }, tab15);
  await send("Input.dispatchKeyEvent", { type: "char", key: "Enter", code: "Enter", text: "\r", windowsVirtualKeyCode: 13 }, tab15);
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 }, tab15);
  await waitFor(`!document.getElementById('search-zero').hidden`, "the zero-match banner for the script", 4000, tab15);
  await sleep(200);
  X = await xss15();
  assert.equal(X.xssFilter, "undefined", "the filter ran script: " + JSON.stringify(X));
  assert.equal(X.zeroText, "0 matches for “" + XSS_FILTER + "”");
  assert.equal(X.zeroHtml, "0 matches for “&lt;script&gt;window.__xssFilter=1&lt;/script&gt;”");
  assert.equal(X.injected, 0, JSON.stringify(X));
  assert.equal(new URLSearchParams(await evaluate(`location.search`, tab15)).get("filter"), XSS_FILTER);
  // Reloaded from that URL (?filter= carries the script): still text.
  await send("Page.navigate", { url: url15 + "?q=tq-x1&filter=" + encodeURIComponent(XSS_FILTER) }, tab15);
  await waitFor(`document.getElementById('title').textContent === 'Metacharacters' && !document.getElementById('search-zero').hidden`,
    "the reloaded zero-match banner", 8000, tab15);
  await sleep(300);
  X = await xss15();
  assert.ok(X.xssTag === "undefined" && X.xssSession === "undefined" && X.xssFilter === "undefined" && X.injected === 0 &&
    X.zeroHtml === "0 matches for “&lt;script&gt;window.__xssFilter=1&lt;/script&gt;”", JSON.stringify(X));
  ok("FHA-M22 XSS: a <script> typed into the filter (and in ?filter=) shows escaped in the 0-match banner; no script ran; the pills filter to the exact values");

  // An over-long CJK filter: 500 characters are 500 UTF-16 code units but
  // 1500 bytes of UTF-8; the tab keeps the longest prefix of whole
  // characters within the server's 1024 bytes, and Send still goes out.
  const CJK = "日".repeat(500);
  await evaluate(`(() => { const b = document.getElementById('search-input'); b.focus(); b.select(); return true; })()`, tab15);
  await send("Input.insertText", { text: CJK }, tab15);
  await send("Input.dispatchKeyEvent", { type: "rawKeyDown", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 }, tab15);
  await send("Input.dispatchKeyEvent", { type: "char", key: "Enter", code: "Enter", text: "\r", windowsVirtualKeyCode: 13 }, tab15);
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 }, tab15);
  await waitFor(`!document.getElementById('search-zero').hidden`, "the zero-match banner for the long filter", 4000, tab15);
  const LF = await evaluate(`(() => { const v = document.getElementById('search-input').value;
    const f = new URLSearchParams(location.search).get('filter') || '';
    return { len: v.length, bytes: new TextEncoder().encode(v).length, urlBytes: new TextEncoder().encode(f).length,
      same: v === '日'.repeat(341),
      emoji: window.__ahCutFilter('🙂'.repeat(300)), mixed: window.__ahCutFilter('a' + '🙂'.repeat(300)),
      ascii: window.__ahCutFilter('x'.repeat(1024)).length }; })()`, tab15);
  assert.ok(LF.same && LF.len === 341 && LF.bytes === 1023 && LF.urlBytes === 1023, JSON.stringify({ ...LF, emoji: LF.emoji.length, mixed: LF.mixed.length }));
  assert.equal(LF.emoji, "🙂".repeat(256));                       // 1024 bytes, no half surrogate pair
  assert.equal(LF.mixed, "a" + "🙂".repeat(255));                 // 1021 bytes: the next one would not fit
  assert.equal(LF.ascii, 1024);                                    // negative control: 1 KiB of ASCII kept whole
  // Send with that filter on: taken (held, Undo offered), not refused.
  await waitFor(`${FD} && ${FD}.querySelector('[data-ah-submit]') && ${F}.AhFeedback`, "the kit", 4000, tab15);
  await evaluate(`${FD}.querySelector('[data-ah-submit]').click(), true`, tab15);
  await waitFor(`/Undo|Cancel/i.test(document.body.innerText)`, "Send with a long CJK filter is taken", 8000, tab15);
  ok("FHA-M22: an over-long CJK filter is cut to 1024 UTF-8 bytes on a character boundary; Send with it is taken");
  await stopApp(a15);

  console.log(`${passed} passed`);
} catch (e) {
  console.error("  [FAILED] " + (e && e.stack || e));
  process.exitCode = 1;
} finally {
  try { ws.close(); } catch {}
  cleanup();
  try { rmSync(root, { recursive: true, force: true }); } catch {}
}
