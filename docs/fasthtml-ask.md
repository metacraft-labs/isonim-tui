# fasthtml-ask: answer queued FastHTML questions in a terminal and a browser

`fasthtml-ask` is one process that serves a queue of questions written as
small HTML pages. It renders each page in the terminal with isonim-tui's
widgets and serves the same pages over HTTP, so a person can answer from
either surface. Answers are held for a few seconds before they are written,
so a send can be undone, as in a mail client.

The questions are written by other programs into a state directory, and
those programs read the answers back from it. The pages follow the portable
FastHTML subset described below: plain HTML forms with a small kit of
classes, audio, video and safe SVG, and, when a page needs it, script of its
own (run in the browser; the terminal shows the page without it).

## Running it

```sh
just build-fasthtml-ask            # builds build/fasthtml-ask
just install-fasthtml-ask          # installs it into ~/.local/bin
fasthtml-ask --dir ~/.local/state/questions --on-answer-cmd notify-asker
```

The first terminal row shows the URL to open in a browser, for example
`http://127.0.0.1:41733/t/9f3c…/`, with the Prev / Next controls and the number
of pending questions. The second row is the question's title; the third
names the session it comes from (see
[Where a question comes from](#where-a-question-comes-from)). The question is
rendered below them.

- `--dir DIR`: the state directory (default `$FASTHTML_ASK_DIR`, else
  `$XDG_STATE_HOME/fasthtml-ask`).
- `--host ADDR`: the address to bind (default `127.0.0.1`: this machine only).
  Any other address, such as `0.0.0.0`, is served over plain HTTP, and the start
  warns of it: whoever can read the network traffic sees the questions, the
  answers and the token. To reach the app from another machine, keep the
  default and use an HTTPS tunnel or `ssh -L`.
- `--port N`: the port (default `0`: any free port; the URL shows it).
- `--public-host NAME`: the host name printed in the URL. With the default
  `--host` such a URL works only through a tunnel to the port, and the start
  says so.
- `--no-token`: serve without the URL token; only with a loopback `--host`,
  and only to requests addressed to a loopback host name. A `POST` must then be
  sent as `application/json`.
- `--ephemeral-token`: a fresh URL token for this launch only. By default the
  token is kept in `DIR/.web-token`, so the URL stays the same across
  restarts (see [Restarting](#restarting)).
- `--reconnect-hint TEXT`: what the browser's disconnect banner tells the
  operator to check (default: "If it was restarted on another port, open the
  URL it prints.").
- `--undo-window-secs S`: how long a sent answer can be undone (default 15;
  0 sends at once).
- `--on-answer-cmd CMD`: run `CMD <id>` after an answer is written (see
  below).
- `--on-answer-timeout-secs S`: kill that command after S seconds (default
  60; also used for `--on-comment-cmd`). The app never waits for a killed
  command to exit.
- `--on-comment-cmd CMD`: run `CMD <id> <comment-id>` after a message is sent
  without answering (see [Messages to the asker](#messages-to-the-asker)).
- `--on-priority-cmd CMD`: run `CMD <priority>` after you set a session's
  priority (see [Priority](#priority)); it shares `--on-answer-timeout-secs`.
- `--no-tui`: run the server only and print the URL on stdout.
- `--graphics MODE`: draw the page's content as pictures in the terminal
  (see [Graphics in the terminal](#graphics-in-the-terminal)): `auto` (the
  default, else `$FASTHTML_ASK_GRAPHICS`), `kitty`, `kitty-direct`, `sixel`,
  `iterm2`, `unicode` (octants), `sextant`, `halfblock`, or `off`.

### One question in a pane of its own

```sh
fasthtml-ask client --question q-20261218T050000-aaaaaa [--dir DIR | --url URL] [--graphics MODE]
fasthtml-ask client aaaaaa
```

shows one question in this terminal beside the running app, locked to it. It
finds the app through `DIR/url` (or `--url`, the printed URL with its token,
which it sends in a header)
and never moves anything else: the app's own terminal and every browser tab
keep their question. The question can be named by its id, its URL, or any part
of its id that only it has (`aaaaaa`, case does not matter; see
[Going to a question](#going-to-a-question)). When several questions share
that part, the command lists them on stderr, one id per line with its state
and title, and exits with status 2.

- **Pending**: answered as in the app's terminal — Send (held for the undo
  window, with **Cancel send** on the question: `u`), messages (`Ctrl+O`),
  priority (`1`–`4`, `Alt+1`–`4`), referenced files (`Ctrl+F`). The app holds,
  writes and delivers the answer; the answer file says `"surface": "tui"`.
- **Already answered**: a green row "✓ ALREADY ANSWERED · 2026-12-18 05:26 (tui)",
  a **Recorded Answer** card (the choice, the other answer, the comments, when,
  from where, and whether it was delivered), then the question as it was
  answered, read-only, and its files (`Ctrl+F`). There is no Send button.
- **Withdrawn** or **not found**: a banner saying so.
- It follows the app live: an edit, a message, a priority change or an
  answer given anywhere else shows at once.
- When the app is not running or not reachable, it reads `DIR` itself,
  read-only, says "OFFLINE", and connects as soon as the app is back.
- `q` (outside a text field) or `Ctrl+Q` closes it; the app keeps running.

A list that opens the pane can hand it all its questions, in order:

```sh
fasthtml-ask client --question ID --among ID,ID,…
```

Then the header shows `☰ List q`, `◀ Prev ^P`, `3/17` and `Next ^N ▶` (all
clickable). `Ctrl+N` / `Ctrl+P` (or `Alt+→` / `Alt+←`) go to the next and
previous question still open, and a half-filled form keeps its values. A Send
goes on to the next question without an answer at once; after the last one the
pane closes. `q`, `Ctrl+Q` or `Ctrl+K` go back to the list. While you read, the
next and previous questions are fetched and drawn ahead, so moving to one does
not wait for the app; one that changed since is fetched again.

### Going to a question

Question ids are long (`q-20261218T115459-2230a1`); any part of one that only
that question has is enough to open it — usually the last six characters,
`2230a1`. Case does not matter, and a whole id, a URL naming one or a pasted
id in quotes or backticks works too. Every state is searched: pending and held
questions, answered, withdrawn and triage ones.

- **Terminal**: `Ctrl+K`, or `/` when the focus is not in a text field, opens
  `Find:` on the status row. From three characters the matching
  questions are listed above it (id, state, where it comes from, title),
  pending ones first; `↑` / `↓` pick one, `Enter` goes there, `Esc` cancels.
  A pending question becomes the one on screen (`Ctrl+P` goes back); an
  answered, withdrawn or triage question is shown read-only — its banner, the
  recorded answer and its page — until `Esc`. A part no question has says
  "No question matches: …" and nothing moves. The same box finds pending
  questions by tag (`#release`), session (`session:fm-mgr`) or any words of a
  tag, a session or the title, listed after the ids that match; `Enter` on one
  of several also keeps the text as the [filter](#tags-and-the-filter), so Next
  and Prev walk what it found (`Ctrl+T` then `Esc` clears it).
- **Browser**: the **Go to** box (see [The web surface](#the-web-surface)).
- **`fasthtml-ask client <part>`**: see above.

All three ask the same question of the app: `GET /api/questions/resolve?q=`.

### Where a question comes from

Every surface says which session asked the question on screen, whatever its
state (pending, being sent, answered, withdrawn, in triage):

- **Terminal and client pane**: the row under the title reads
  `From host-a:window-1 (%7) · via manager-x · 5f3e9a2c`, the session in bold
  bright cyan, then the first eight characters of its `ah_session_id`, and the
  question's type and id at the right when there is room. On a narrow pane the
  session id goes first, then the type and id; the session itself is cut only
  when it alone is wider than the pane. An error or the client's
  "ALREADY ANSWERED" / "WITHDRAWN" row comes below it.
- **Browser**: a teal **From …** pill beside the title in the top bar. Its
  tooltip has every field in full (`From`, `Pane`, `Manager`, `Session`,
  `Host`); its text can be selected and copied. It stays whole beside a long
  title (a very long session name ends in `…`). On a phone it shares the
  bar's one row, cut with `…`. The pill is a button: a click or a tap filters
  the tab to that session ([Tags and the filter](#tags-and-the-filter)).

The label is computed once, from `request.json`, the first of these that
applies:

1. `asker`, followed by `(<pane>)` when `native_question.pane_id` is set and
   not already in it, and `· via <manager>` when `manager` is set and is
   neither the asker nor already in it as `@<manager>` or `:<manager>`;
2. `native_question.host:window` (or whichever of the two is set), plus the pane;
3. `submitted_from · <first 8 of ah_session_id>`, or `session <first 8>`;
4. `manager`; 5. `submitted_from`.

A question that names none of these shows no pill and no row.

### Tags and the filter

A question can carry free-form tags (`"tags": ["sitting-at:desk-pc",
"release"]` in `request.json`), set by the asker and changed at any time.
Rewriting only `tags` (and `updated_at`) changes the pills in place: the page
is not reloaded and nothing typed into it is lost.

- **Terminal and client pane**: the tags follow the session on the row under
  the title, `From host-a:w1 · #sitting-at:desk-pc #release`, in bright
  magenta (a `Tags #…` row when there is no session). On a narrow pane the
  short session id goes first, then the type and id, then the tags are cut
  with `…`.
- **Browser**: a violet `#tag` pill per tag in the row under the top bar, next
  to the filter box.

The filter narrows Next and Prev to the pending questions it matches:

- **Browser**: type in the **Filter by tag or session…** box. The number of
  matches shows as you type; Enter moves the tab to the first match when its
  own question does not match. A click on a `#tag` pill filters to that tag,
  a click on the **From …** pill to that session; a click on the pill that is
  already active, `×` or `Esc` clears it. The position reads
  `1/4 matching (612 pending)`. With no match, `0 matches for "<query>"` shows
  with a **Clear filter** button, the text stays, and Next and Prev move
  nothing. The URL carries the filter as `?q=<id>&filter=<query>`, so a
  bookmark or a reload keeps it.
- **Terminal**: `Ctrl+T` opens a `Filter tag/session:` prompt (the number of
  matches shows as you type); Enter applies it, `Esc` or an empty query clears
  it. Row 0 shows `<i>/<N> matching` and `[ ⧩ <query> × ^T ]`; a click on it
  clears the filter. A click on a tag or the session on the row under the
  title filters to it. The prompt drops control and format characters,
  typed or pasted (a pasted session name cannot carry an escape sequence or
  a bidi override to the terminal), and session names are shown without
  them. The client pane shows the tags but has no filter.

The filter is one or more terms, all of which must match (case is ignored):

| Term | Matches a question |
| --- | --- |
| `tag:<t>` or `#<t>` | with a tag equal to `<t>` |
| `session:<s>` or `from:<s>` | whose session (`asker`, `manager`, `ah_session_id`, the origin label, host or window) contains `<s>` as a whole name, not inside a longer run of letters, digits, `-` and `_` |
| `<word>` | with `<word>` in any tag or any of those session fields |

Put a value with spaces in double quotes: `tag:"release 1.4"`.
A filter is at most 1024 bytes of UTF-8: a longer one is cut to its longest
prefix of whole characters within that, so a long filter in any script
never stops Prev, Next or Send.

Tags are tidied when read: spaces at either end are trimmed (ASCII whitespace
and Unicode space separators); a tag is ignored when it is empty, not a
string, not well-formed UTF-8 (an overlong form, a surrogate or a code
point above U+10FFFF counts as malformed), holds a `#` right after a space (`a #b` would read
as two tags), or holds an invisible or control character: a control
character (C0, DEL, C1 including NEL), a format character (bidi marks,
embeddings, overrides and isolates, zero-width characters, U+FEFF, the soft
hyphen and the rest of Unicode category Cf) or a line or paragraph separator
(U+2028, U+2029). A tag is cut to 128 bytes (on a character boundary);
duplicates differing only in case keep the first spelling; at most 32 are
kept.

`fasthtml-ask validate [--json] PATH` checks a page or a directory against the
portable subset. With `--json` it prints
`{"portable": bool, "violations": [{"file", "line", "kind", "name"}]}`.

### Graphics in the terminal

With a graphics mode the question's content — headings, styled text, cards,
callouts, tables, charts, the page's own PNG images, code — is drawn as
pictures by the rich HTML renderer (a CSS layout engine and pure-Nim TrueType
text, from Metacraft Labs' CodeTracer), and the form's controls stay the
terminal's own widgets between the pictures: Tab / Shift+Tab, the arrows,
Enter, typing, the mouse, Ctrl+S, Cancel send and the files viewer work as in
text mode. A file link drawn in a picture opens the file when clicked.

- `kitty`: Kitty graphics with Unicode placeholders (`U+10EEEE` cells, one
  upload per picture). Works in tmux: the upload goes through tmux's
  passthrough, the cells are text.
- `kitty-direct`: Kitty placements, made again when the view scrolls.
- `sixel`: the visible slices as Sixel bands of whole rows (in tmux when tmux
  has Sixel: tmux draws them, for each client that shows Sixel).
- `iterm2`: one iTerm2 inline PNG per visible slice; in tmux sent as iTerm2's
  multipart file (`MultipartFile`, 4 KB `FilePart`s, `FileEnd`).
- `unicode` (octants), `sextant`, `halfblock`: the whole page as 24-bit
  coloured block characters; no escape sequences, so they work anywhere.
- `media`: the text renderer for everything that reads — prose, headings,
  tables, the form — and the page's images and charts as 24-bit half-block
  cells (`▀`). Only colours and text are written, so it works over mosh.
- `off`: the text renderer.

`auto` uses a protocol the terminal is known to speak — Kitty or Ghostty
(placeholders), iTerm2 or WezTerm (iTerm2 images), foot, mlterm or a `*sixel*`
`TERM` (Sixel) — and `media` under mosh, which shows no picture escape, and on
any other terminal with 24-bit colour (`COLORTERM=truecolor`); the text
renderer otherwise.

Under tmux, `TERM_PROGRAM`, `LC_TERMINAL` and `KITTY_WINDOW_ID` describe the
terminal that started the tmux server, not the ones looking at it now, so
`auto` reads the clients attached to its session instead (`list-clients`):

- every client says it shows Sixel (`#{client_termfeatures}`, from its DA1
  answer or `terminal-features`, e.g. `tmux*:sixel` for a nested tmux) and
  this tmux has Sixel: Sixel, drawn by tmux for each client (split panes,
  redraws, a nested tmux and several clients are tmux's job);
- else every client is Kitty / Ghostty: Kitty placeholders; every client
  iTerm2 / WezTerm: iTerm2 images;
- else at least one client that is not mosh shows Sixel: Sixel all the same.
  tmux decodes it and sends it only to the clients that show Sixel, so a
  stale mosh session does not take the pictures away from the others (the
  mosh clients keep the text, the picture areas blank);
- else — only mosh clients, no client, or none that shows pictures — `media`:
  sharp text, images and charts as half-block cells, for everyone.

A client run by `mosh-server` never counts as showing Sixel, even when
`terminal-features` says `*:sixel` for every client. A nested tmux client
counts by its own tmux's clients (found as the tmux server among the client's
parent processes), at least one of which must show Sixel; a tmux client
running in a pane of the app's own tmux server (a session viewing another
session's windows) counts by whoever views that pane. While running, `auto`
looks at the clients again every two seconds and after a resize, on a thread
of its own (every `tmux` and `ps` it runs is killed after three seconds), so
a slow or stuck tmux server never holds up the web server or the terminal;
it redraws with the new mode when a client attached or left. It turns on
`allow-passthrough` for its own pane when it sends Kitty or iTerm2 escapes.

tmux drops an escape sequence that has not ended five seconds after it began
and prints the rest as text, and drops one longer than its
`input-buffer-size`, so no picture escape the app writes is over 32 KB: a
long picture is many short escapes (a Sixel row too long on its own is cut
into pieces side by side).

The page's prose is drawn with Unicode blocks only when asked for (`unicode`,
`sextant`, `halfblock`): pictures of text at two by four dots per cell are
shapes rather than reading matter, and the sextant and octant characters need
a font that has them. `media` uses half blocks, which every font has, for
images and charts only.

Pictures are drawn at the terminal's cell size in pixels (from the tty, else
`$FASTHTML_ASK_CELL_PX` as `WxH`, else 10x20) and kept per question, content,
width and mode, so typing and scrolling reuse them; a resize draws them again
at the new width.

Fonts are looked up in `$FASTHTML_FONT_DIR`, the user's and the system's font
directories (DejaVu, Liberation, Noto or FreeFont on Linux; Arial, Courier New
and Menlo on macOS), then with fontconfig's `fc-match`. Without a TrueType
font, or when the renderer fails on a page, that page is shown by the text
renderer.

### Keys in the terminal

The focused control is marked with a cyan `▶` in the left margin and a cyan
frame; the text caret is drawn in reverse video, and a focused button, file
link or `[Files (N)]` is drawn in reverse colours. A placeholder is drawn
dimmed and goes at the first key. The last row always lists the keys that act
on the focused control; messages (a refusal in red, a notice in yellow) show
on the row above it.

Cards are drawn as whole boxes, their legend in the top border, the controls
inside them inside the borders. A file link reads as the file's name,
`[ReproOS-Add-On-Mode.md]`; a click on it, or `Tab` to it and `Enter`, opens
the file in the viewer at its lines.

When a page has its own comment field (a control named `comment`, as every
`fleet-ask quick` page has), that is the only comment field: `Ctrl+S` sends
it with the answer, `Ctrl+O` or **Send Message** (right under the page's Send
button) sends it alone as a message.

| Key | Action |
| --- | --- |
| `Ctrl+P` / `Alt+←` | Previous question |
| `Ctrl+N` / `Alt+→` | Next question |
| `Ctrl+S` | Send the answer, from any field (it is held for the undo window) |
| `Ctrl+Z` | Undo the most recent send (no button shows it) |
| `Ctrl+E` | Dismiss the error shown under the title |
| `Ctrl+O` | Send the comment field as a message, without answering |
| `Ctrl+F` | Open or close the referenced-files viewer |
| `Ctrl+K`, or `/` outside a text field | Find a question by any part of its id, a tag, a session or words of its title ([Going to a question](#going-to-a-question)) |
| `Ctrl+T` | Filter Next / Prev by tag or session; `Esc` in the prompt clears the filter ([Tags and the filter](#tags-and-the-filter)) |
| `u` | On a question whose answer is being sent: cancel that send |
| `Tab` / `Shift+Tab` | Next / previous field (a radio group or a multi-select is one stop), the page's file links, then `[Files (N)]` |
| `↑` / `↓` | Previous / next field; inside a radio group, a multi-select or an open select, the previous / next option |
| `1` … `9` | On a radio group, a multi-select or an open select: select (toggle) that option |
| `Space` | Toggle a checkbox or a multi-select option, select a radio option, press a button, open a select or a file link |
| `Enter` | Next field from a text field or a checkbox; select a radio option; open a select or pick its option; press a button; open a file link or the files viewer |
| `←` / `→` | On a closed select: the previous / next option |
| `Esc` | Leave a text field for the choice before it (the radio group an "Other" field belongs to); close an open select |
| `PgUp` / `PgDn` | Scroll the question (the focus moves to a field still on screen) |
| `Alt+1` … `Alt+4` | Set the priority of this question's session: urgent, high, normal, low |
| `1` … `4` | The same, when the focused control is not a text field or a choice |
| `Ctrl+Q` | Quit (answers still held are sent first) |

The buttons show their keys: `[ Send Answer (^S) ]` and
`[ Send Message (^O) ]`.

The mouse works on everything drawn: `◀ Prev`, `Next ▶`, `[Files (N)]`,
`[ Dismiss ^E ]`, `[ Cancel send: u ]`, each radio and multi-select option, the
checkbox, a select (a click opens it, a click on an option picks it), the
text fields (a click puts the caret where it lands), the buttons (on their
face; beside it a click only focuses), file links, and the
`↑ more above` / `↓ more below` rows (a page up or down). A click on a card's
border selects nothing. The wheel scrolls
the question without moving the focus; the next key brings the focused field
back into view.

While the referenced-files viewer is open it replaces the question's body (the
form keeps everything typed into it):

| Key | Action |
| --- | --- |
| `]` / `↓` / `Tab`, `[` / `↑` / `Shift+Tab` | Next / previous file |
| `PgDn` / `Space`, `PgUp`, `j` / `k`, `Home` / `g`, `End` / `G` | Scroll |
| `←` / `→` | Pan sideways |
| `Esc` / `Ctrl+F` | Close, back to the form |

Its first row's `◀` and `▶` switch files and `[ Close Esc ]` closes it; a
click on an entry of the file list (shown from 100 columns) shows that file;
the wheel scrolls.

Clicking a file link (`[name]`) in the page opens that file at its lines.

### Undo Send

Sending an answer writes nothing at first. The answer is held for the undo
window and the next question is shown; the top row counts it (`3 pending ·
1 sending`). There is no Undo button: go back to the question with Prev and
it shows "This answer is being sent in N s — [ Cancel send: u ]", counting
down every second. Cancel send (`u`, `Esc`, a click, or **Cancel send** in the
browser) drops the answer, nothing is written or announced, and the form shows
what you had entered. `Ctrl+Z` cancels the most recent held send from
anywhere. When the window ends the answer is written, logged and announced.
Quitting sends the held answers at once.

### Errors

Any error — an answer or `events.jsonl` that cannot be written, a notify,
message or priority hook that fails, a queue entry or `session-priorities.json`
that cannot be read, an edit that cannot be loaded — is shown on whatever you
are looking at, whichever question it is about: the terminal's row under the
title (under the origin row, when shown) turns red with
"⚠ <message>  [ Dismiss ^E ]", and every open browser tab shows a red
strip with the message, its time and **Dismiss**. It stays until dismissed
(each tab and the terminal for itself); a newer error shows again. `/api/state`
carries it as `error: {"id", "message", "at"}`.

### Priority

Every question belongs to a session with one of four priorities: **urgent**,
**high**, **normal** (the default) or **low**. The queue is ordered by
priority, highest first, then by age. The asker may *boost* one question: it
counts one level above its session (low becomes normal, normal becomes high),
but a boost never makes a question urgent — only you can. A boosted question
is listed before the others of its level.

The question on screen is never replaced because another one outranks it.
Priority decides where **Next** goes and where you land after a Send:

- **Next** shows the highest-priority question that is not being sent and
  that you have not seen since you last went round the queue; once you have
  seen them all it starts again from the top. So when an urgent question
  arrives while you read another one, Next takes you straight to it.
- After a **Send**, the highest-priority question still waiting is shown.
- **Prev** goes back through the questions you visited, in order, so Prev
  right after a Send shows the question being sent, where you can cancel it.

The terminal shows the priority before the title on the second row —
`[URGENT]`, `[HIGH]`, `[HIGH+]` (boosted), `[NORM+]`, `[LOW]`, nothing for
normal — followed by the asker's reason for a boost (`↑ …`). The browser shows
a priority selector beside Next, a **+boost** pill whose tooltip gives the
reason, and a one-line explanation such as "High priority · boosted from
normal: deploy waits on this".

To change a session's priority, pick it in the browser's selector, press `1`
to `4` in the browser (outside text fields), or `Alt+1` to `Alt+4` in the
terminal (`1` to `4` there too when the focus is not in a text field). Every
waiting question of that session takes the new priority at once, and the
question on screen stays.

**Blocking questions.** Above all four levels sits one more: a session that
is waiting in its own native question dialog right now (Claude Code's
AskUserQuestion, Codex's request_user_input, an ask_question), which the
asking side found and queued for you. Such a session receives nothing else
until the dialog is answered, so these come first: before every urgent
question in the list, on Next and after a Send. Its `request.json` has
`session_priority: "blocking"` and a `native_question` object; without that
object "blocking" is ignored (and named on the status line), and no setting,
boost or `session-priorities.json` entry makes a question blocking or demotes
one. The terminal tags it `[BLOCKING · native]` in red on row 1; the browser's
priority selector reads **Blocking**, in red, and is locked (keys `1`–`4` set
nothing there). There is no banner. Such a session reads nothing until its
dialog is answered, so a blocking question takes no messages: no comment box,
no **Send message** and no thread, in the browser, the terminal and a client
pane, and `Ctrl+Enter` / `Ctrl+O` send nothing (`POST api/comment` answers
409). While you look at another question and blocking ones are waiting, the
browser's top bar shows a `N blocking ▶` chip and the terminal's status row
`[ N blocking ▶ ^G ]`; a click (or `Ctrl+G`) goes to the first of them.
Nothing moves by itself. Its answer is delivered by
the same `--on-answer-cmd`; the asking side types it into the dialog. The
state's question entries carry `blocking`, and for a blocking one `badge`,
`native_source` and `native_tool`, with `effective_priority: "blocking"`.

## The state directory

```text
queue/<id>/request.json   the question (written by the asker)
queue/<id>/index.html     its page, with optional assets/ and data/
queue/<id>/files/         the files it mentions (see referenced_files)
queue/<id>/comments.jsonl messages about it, from the operator and the asker
withdrawn/<id>/           a question the asker withdrew
answers/<id>.json         the answer, written by fasthtml-ask
events.jsonl              one JSON object per line, append-only
.web-token                the URL token (0600), kept across restarts
url                       the URL being served (0600), while fasthtml-ask runs
session-priorities.json   session priorities set by you or the asking side
```

`request.json` holds `id` (the directory name, `[A-Za-z0-9._-]`), `title`,
`type`, `created_at` (RFC 3339) and `html_entry` (default `index.html`; a
relative `.html` or `.htm` path inside the question's directory), and
optionally `prompt`, `options`, `multi_select`, `asker`, `manager`, `revision`
(an integer, default 1), `updated_at`, `referenced_files`, `ah_session_id`,
`tags` (a list of strings; see [Tags and the filter](#tags-and-the-filter)),
`submitted_from` (the host it was submitted from), `native_question` (with
`host`, `window` and `pane_id`: where a native question dialog was found),
`session_priority` (`urgent`, `high`, `normal` or `low`; default `normal`),
`priority_boost` (`true` or `1` to boost this question) and `boost_reason`
(shown with the boost; at most 160 characters). An invalid priority field is
ignored with a notice; it never stops the question from loading. Other
fields are kept and passed through to the events. The queue is scanned twice a
second, so new questions appear without a restart.

`type` is one of:

- `custom_form`: the page is the whole question; the answer is its form's values.
- `question`: a text box is added; the answer is `{"text": "…"}`.
- `options`: radio buttons (checkboxes with `multi_select`) from `options`; the
  answer is `{"selectedOptions": ["…"]}`. An `options` answer must say
  something: one with nothing chosen, no other answer and no comment is
  refused ("nothing chosen: pick an option, write another answer or add a
  comment"; `400` with `"reason": "empty_choice"` on the web). An empty choice
  with a comment is a valid answer.
- `confirmation`: Approve / Reject; the answer is `{"confirmed": true|false}`.
- `information`: Acknowledge; the answer is `{"acknowledged": true}`.

For the last four the page, when there is one, is shown above the controls.

`answers/<id>.json` is written atomically (a temporary file, `fsync`, then a
hard link to the final name, which never replaces an existing answer):

```json
{"id": "q-1", "answered_at": "2026-12-16T10:25:54.457Z", "surface": "tui",
 "response": {"retries": 6, "alert": true},
 "values": {"retries": 6, "alert": true}, "comment": ""}
```

`values` are the form's values exactly as they were sent, kept beside the
`response` built from them, so nothing the operator entered is lost even when
a question's type maps its values to a different shape.

`events.jsonl` gets one line per event, each with `ts`, `event`, `id`,
`asker`, `manager`, `answer_path` and `detail`:

- `question.answered`: right after the answer file is written (`detail`:
  `tui` or `web`).
- `notify.delivered`: the `--on-answer-cmd` command exited 0 (`detail`: the
  first line of its output).
- `notify.failed`: it exited non-zero, could not start or timed out
  (`detail`: the exit code and its stderr).
- `answer.conflict`: an answer already existed; the new one was not written.

- `question.commented`: the operator sent a message (`detail`: its id;
  `answer_path`: the question's `comments.jsonl`).
- `comment.notify.delivered` / `comment.notify.failed`: the outcome of
  `--on-comment-cmd` (`detail`: the comment id, a colon, and what
  `notify.*` would hold).

- `priority.changed`: you set a session's priority (`detail`:
  `<from> -> <to>`; `answer_path`: `session-priorities.json`).
- `priority.sync.delivered` / `priority.sync.failed`: the outcome of
  `--on-priority-cmd` (`detail`: the priority, a colon, and what `notify.*`
  would hold).

`session-priorities.json` holds the priorities set after the questions were
written, by you or by the asking side:

```json
{"by_session": {"<ah_session_id>": "high"},
 "by_asker": {"<asker>": "urgent"}}
```

A question's session priority is, first match wins: `by_session` of its
`ah_session_id`, `by_asker` of its `asker`, its own `session_priority`, then
`normal`. The file is read again whenever it changes; a missing file is
empty, and a file that is not valid JSON is ignored (with a notice) and the
previous priorities kept. When you set a priority, both entries of the
question (its session and its asker, when present) are written; the file is
replaced atomically (a temporary file, `fsync`, `rename`) with mode 0600.

Nothing is written while an answer is held. An answer also records the
`revision` of the question it answered.

### Referenced files

A question can carry the files it talks about, so the operator reads them
next to the form. The asker copies each one into `queue/<id>/files/` and lists
it in `request.json`:

```json
"referenced_files": [
  {"id": "f-01-retry-md", "label": "docs/retry.md",
   "origin": "build-host:~/src/app/docs/retry.md", "rev": "1a2b3c4d5e",
   "lines": [230, 260], "kind": "file", "src": "files/f-01-retry-md",
   "size": 4821, "truncated": false}
]
```

- `id` (`[A-Za-z0-9._-]`, unique in the question) and `src` are required.
  `src` is `files/<name>`, one file directly in `files/`: no `..`, no further
  `/`, no leading `.` or `/`.
- `kind` is `file` (default) or `diff`; a diff is coloured by line (`+`, `-`,
  `@@`, headers).
- The file holds its content from line 1. `lines` (`[start, end]`, 1-based)
  is the range to show highlighted and scrolled to, in that numbering.
- `label` (what is listed; default the file name), `origin`, `rev`, `size` and
  `truncated` are shown as they are.

An entry that breaks these rules is left out and named in the drawer; the
question itself still works. A file that is missing, or that resolves (through
a symlink) outside `files/` or outside the question's directory, is listed as
unavailable and never served. `files/` is not checked by the portable-subset
validator, and `html_entry` may not point into it.

The page links a file with an ordinary portable link:

```html
<a class="ah-file-ref" href="files/f-01-retry-md#L230-L260">retry.md</a>
```

In the browser, a question that lists files opens with a drawer to the right of
it, showing the first file that could be loaded, with line numbers, the origin
and revision, and the range highlighted. Long lines wrap beside the line
numbers; the drawer's **Wrap** button turns wrapping off and on. A long path in
the file list keeps its file name and shortens its directory with `…`. The
page's links open a file in the drawer too, and the **Files (N)** button in the
top bar (or **×**) hides and shows it; once hidden, it stays hidden until you
move to another question. The page is not reloaded, so what was typed into the
form stays. On a phone the drawer does not open by itself: **Files (N)** opens
it over the whole screen and **× Close** gives the question back (see
[On a phone](#on-a-phone)). In the terminal, `[Files (N)]` on the first
row and `Ctrl+F` open the viewer.

### Messages to the asker

The comment strip under a question sends a message on its own: **Send message**
(or `Ctrl+Enter`) in the browser, `Ctrl+O` or the **Send message** button in
the terminal. The question stays pending, no undo window starts, and the form
keeps its values. A blocking question (see [Priority](#priority)) has no
comment strip and takes no messages. The message is appended to `queue/<id>/comments.jsonl`:

```json
{"id": "c-20261216T143200123Z-9f3a01bc", "ts": "2026-12-16T14:32:00.123Z",
 "author": "operator", "surface": "web", "revision": 2,
 "text": "Which cache do you mean?"}
```

`revision` is the question's revision the message was written against; it is
optional in lines the asker writes.

and `--on-comment-cmd` runs as `/bin/sh -c 'CMD <id> <comment-id>'` with
`FASTHTML_ASK_ID`, `FASTHTML_ASK_COMMENT_ID`, `FASTHTML_ASK_DIR`,
`FASTHTML_ASK_COMMENTS_PATH`, `FASTHTML_ASK_REQUEST_PATH` and
`FASTHTML_ASK_SURFACE` set. The asker replies by appending lines with
`"author": "agent"` to the same file. Both surfaces show the thread above the
comment field and update it as lines arrive. Text left in the comment field
when the answer is sent still goes with the answer, as before.

### Editing a question in place

The asker may rewrite `request.json` (usually bumping `revision`), the
`html_entry` or a referenced file while the question is pending. The queue scan
notices the change (by size and modification time, without reading the files)
and reloads the question on both surfaces: the browser reloads the question's
frame without reloading the page, the terminal rebuilds its view, and both say
**Updated (rev N)**. A value the operator changed is kept when the new page
still has a control of that name; a control the operator never touched takes
the new page's default. A rewrite that cannot be loaded is reported, and the
last good version stays on screen until the files change again.

### Finding an answer without notifications

```sh
grep '"q-1"' ~/.local/state/questions/events.jsonl
tail -n 20 ~/.local/state/questions/events.jsonl
cat ~/.local/state/questions/answers/q-1.json
```

## The notify command

When an answer is written, `fasthtml-ask` runs `/bin/sh -c 'CMD <id>'` in the
background, with these variables set:

| Variable | Value |
| --- | --- |
| `FASTHTML_ASK_ID` | The question id |
| `FASTHTML_ASK_DIR` | The state directory |
| `FASTHTML_ASK_ANSWER_PATH` | `answers/<id>.json` |
| `FASTHTML_ASK_REQUEST_PATH` | `queue/<id>/request.json` |
| `FASTHTML_ASK_SURFACE` | `tui` or `web` |

The command never blocks either surface. At most four run at once. Its
output goes to temporary files and is read when it exits, so it may start
background programs. When `fasthtml-ask` quits, commands still running after
their timeout are killed and reported as `notify.failed`.

When you set a session's priority, `--on-priority-cmd` runs as
`/bin/sh -c 'CMD <priority>'` under the same rules, with `FASTHTML_ASK_ID`
(the question on screen), `FASTHTML_ASK_DIR`, `FASTHTML_ASK_PRIORITY`,
`FASTHTML_ASK_AH_SESSION_ID`, `FASTHTML_ASK_ASKER` and `FASTHTML_ASK_SURFACE`.

## Writing a question page

Link the kit, write plain HTML, and give every control a `name`:

```html
<!doctype html>
<html><head><meta charset="utf-8"><title>Retry budget</title>
<link rel="stylesheet" href="feedback-kit.css">
<script src="feedback-client.js"></script></head>
<body>
<h1>Retry budget</h1>
<div class="ah-compare">
  <div class="ah-card"><h3>3 retries</h3><p>Fails fast; more alerts.</p></div>
  <div class="ah-card"><h3>10 retries</h3><p>Fewer alerts; slower failure.</p></div>
</div>
<form class="ah-stack">
  <label for="n">Retries</label>
  <input id="n" type="number" name="retries" value="3" data-ah-required>
  <label><input type="checkbox" name="alert" checked> Alert after the last retry</label>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
```

Values are typed by their control: numbers for `number` and `range`, `true` or
`false` for a checkbox used once, an array for a multi-select or a name used
more than once, the chosen value of a radio group, strings otherwise. A named
`data-ah-submit` button adds its own value. `data-ah-required` blocks the send
until the field is filled; the server checks it too.

`data-ah-choice` marks the controls that make up the page's answer, on the
controls or on an element containing them (a `fieldset`, a `div`). An answer
whose marked controls are all empty, with no comment (the comment strip, or a
page field named `comment`), says nothing and is refused, for every question
type: "nothing chosen: pick an option, write another answer or add a comment"
(`400` with `"reason": "empty_choice"` on the web). Unmarked fields do not
count. The question's JSON lists the marked names as `choice_fields`. The
browser checks the same rule before it sends, and shows the reason without
posting.

**Other.** Give a choice an "Other" option as one of its radios (a checkbox
in a multi-choice group) with the value `__other__`, and its text a field
marked with the group's name:

```html
<label><input type="radio" name="answer" value="Flat"> Flat</label>
<label><input type="radio" name="answer" value="__other__"> Other</label>
<input type="text" name="answer_other" data-ah-other-for="answer">
```

Clicking or typing into the text picks Other (and unselects the other radio);
picking Other puts the caret in its text; picking another option unselects
Other, and its text, kept in the field, is sent as `""`. The terminal does the
same. Other picked with a blank text is an empty choice. The question's JSON
lists the pairs as `other_fields`.

The portable subset is the elements, attributes and CSS that render without a
browser:

- **Elements:** `div section header footer p h1–h6 span strong em code pre
  blockquote ul ol li dl dt dd hr br details summary figure figcaption table
  thead tbody tr th td img a form label fieldset legend input select option
  textarea button audio video source`, and inline `svg` (below).
- **Input types:** `text number range checkbox radio email url date`.
- **Attributes:** `name value type min max step checked selected multiple
  placeholder required data-ah-required data-ah-choice data-ah-other-for data-ah-submit data-ah-chart id for
  class alt src href colspan rowspan open style`; on `audio`, `video` and
  `source` also `controls poster preload muted loop playsinline autoplay width
  height type title`.
- **CSS:** `display` (`block inline flex grid none`), flex and grid layout,
  `gap`, margins, paddings, borders, sizes, `color`, `background-color`,
  `border-radius`, font size, weight and style, `text-align`, `line-height`,
  and `var(--ah-*)`. Selectors: element, `.class`, `#id`, descendant, child.
- **Layout classes:** `ah-stack`, `ah-row`, `ah-grid`, `ah-card`,
  `ah-compare`, `ah-callout`, `ah-actions`.
- **Charts:** `<figure data-ah-chart='…'>` with a JSON spec
  `{"type", "x", "series": [{"name", "values"}], "xLabel", "yLabel"}`;
  `type` is `bar`, `line` or `scatter`.

Images, audio, video and posters come from the question's directory or a
`data:` URL, never from another site. A page outside the subset still works in
the browser; the terminal then shows its title, the parts that are outside the
subset, and the page's URL.

### Audio, video, SVG and scripts

```html
<audio controls preload="metadata" title="Alert sound"><source src="alert.wav" type="audio/wav"></audio>
<video controls poster="poster.png" width="640" height="360"><source src="demo.mp4" type="video/mp4"></video>
<svg width="240" height="120" viewBox="0 0 240 120"><title>Error budget</title>
  <rect x="20" y="40" width="40" height="70" fill="#e33"/><circle cx="200" cy="70" r="28" fill="#36f"/>
  <text x="10" y="22">budget</text></svg>
<img src="chart.svg" alt="Error budget">
```

- **Audio and video** play in the browser; the server sends the types
  (`.mp3 .wav .ogg .oga .opus .m4a .flac .webm .mp4 .svg`) and answers byte
  ranges (`206 Partial Content`), so seeking works, iOS Safari included.
- **SVG** may be inline or a `.svg` file: `svg g rect line polyline polygon
  circle ellipse path text tspan defs clipPath title desc linearGradient
  radialGradient stop image`, with their presentation attributes. Never:
  `<script>`, `<foreignObject>`, `<animate>` and its kin, `<set>`, `<filter>`,
  `<use>`, `<style>`, `on…` handlers, or a reference out of the drawing (an
  `href` or `url(…)` to anything but `#id`, or a `data:` image). A `.svg` file
  of the question's directory is checked by the same rules, and must stay
  under 1 MiB.
- **Scripts** may be inline or a file of the question's directory; never a
  URL of another site. Such a page is *scripted*: the browser runs it framed
  without access to the app's origin, and what it proposes to send is shown
  in a bar outside the page and held only when you press **Send** there. The
  terminal shows the page without its script.

In the terminal, `fasthtml-ask` draws them with its add-ons (below): an SVG
as a picture (with the graphics of [Graphics in the terminal](#graphics-in-the-terminal));
an audio clip as a line with its format and length and **▶ Play**, **■ Stop**
and **↗ Open** buttons (`←`/`→` choose, `Enter` or a click presses); a video
as its poster, its format, length and size, and **▶ Play**, **■ Stop** and
**↗ WebUI**. Playback runs a player of the host: `$FASTHTML_ASK_AUDIO_PLAYER`
(a command line; the file is added at its end), else `afplay` on macOS, else
the first of `ffplay`, `pw-play`, `paplay`, `aplay`; for video
`$FASTHTML_ASK_VIDEO_PLAYER`, else `mpv`, `ffplay`, `vlc` or the system's
opener. Only one plays at a time. **■ Stop**, moving to another question and
quitting stop it — that process and no other.

#### Add-ons

SVG drawing, audio and video are add-ons of the FastHTML runtime
(`isonim_tui/fasthtml/addons/`): a program that shows FastHTML pages opts in
to each, and one that does not register an add-on does not compile it.
`fasthtml-ask` carries all three unless it is built with
`-d:fasthtmlNoSvg`, `-d:fasthtmlNoAudio` or `-d:fasthtmlNoVideo`. Without an
add-on the element is still validated and shows a card in its place:
`[Audio: <title> — audio add-on not enabled]`, `[Video: <title> — open in
WebUI]` with the page's URL, `[SVG: <title> — svg add-on not enabled]`.

```nim
import isonim_tui/fasthtml/capabilities
import isonim_tui/fasthtml/addons/[svg_resvg, audio]   # no video in this client
var caps: FastHtmlCapabilities
registerSvgResvgAddon(caps)
registerAudioAddon(caps)
# pass `caps` to layoutPage / layoutPageHybrid, or AppOptions.caps / newAskTui
```

The SVG add-on draws with [resvg](https://github.com/linebender/resvg)'s C
library, `libresvg`, loaded the first time an SVG is drawn: from
`$RESVG_LIB_PATH` when it is set (the dev shell sets it), else
`libresvg.so` / `libresvg.dylib` where the system loader finds it. Where it
is missing, each SVG shows `[SVG: <title> — libresvg not found …]`. A
240 × 120 chart takes about 2 ms; the first SVG of a run also loads the
system's fonts (about half a second), once.

In the terminal, text, tables, cards, side-by-side layouts and charts are drawn
with characters; images are shown as a captioned placeholder naming the file;
form controls are isonim-tui widgets, stacked one under the other.

## The web surface

Everything except the static kit needs the token (kept across restarts). The
printed URL, `/t/<token>/`, hands it over: opening it sets a cookie and
redirects to `/`, so the token is not in the address bar nor in any later
request. The cookie is `HttpOnly` and `SameSite=Lax`, is derived from the token
and lasts 30 days from the last time the page was opened. After that, or in
another browser, open the printed URL again. A program sends
`Authorization: Bearer <token>`, as `fasthtml-ask client` does; the routes below
also work under `/t/<token>/`. A request without any of these gets 401 and one
with a wrong token gets 403. A `POST` that relies on the cookie must be sent as
`application/json` (else 415), which a page of another site cannot do.

A question's page and its files are served under `/p/<key>/q/<id>/`, where the
key opens that question's files only (with `--no-token`, under `/q/<id>/`). A page with its own script runs in an
origin of its own, also when it is opened outside the shell: it cannot read the
app's state or answer for you.

The shell shows Prev / Next and the question in an iframe. Held answers are
counted beside the pending count (`· 1 sending`); see [Undo Send](#undo-send).
Every change reaches the page over Server-Sent Events.

### Question URLs and tabs

`<URL>?q=<id>` (the printed URL plus `?q=`) opens the page on that question,
and `<URL>question/<id>` redirects there, for links that cannot carry a query.
Once the browser has the cookie, `http://<host>:<port>/?q=<id>` does too.
Each browser tab keeps its own question: Prev, Next, Send, Cancel send,
messages and the priority act on the question that tab shows, and the address
bar and the tab's title follow it (`<title> — FastHTML Ask`). Nothing done in
another tab or in the terminal replaces it; a tab opened without `?q=` starts
on the terminal's question. A tab whose question was answered or withdrawn
elsewhere, or a URL naming one, says so in a banner across the top ("✓ ALREADY
ANSWERED · <time> (<surface>)", "⊘ WITHDRAWN", "✗ QUESTION NOT FOUND: <id>"),
shows the recorded answer, the question's page read-only with the recorded
values and its referenced files, and offers **Next pending question**; a
question the same tab sent moves it on by itself.

**Go to a question.** The box in the top bar ("Find: id, #tag, session…") takes
any part of an id (`2230a1`), a whole id, or a URL or text naming one
(`?q=<id>`, `/question/<id>`, a `q-…` id anywhere; quotes and backticks around
a paste are dropped). Enter or **Go** takes this tab to the one question it
names, pending or not (`?q=` then holds its whole id, and **Prev** comes back);
nothing else moves. From three typed characters the matching questions are
listed below the box — id, state, where it comes from, title — and when
several match, Enter opens that list with the first picked: `↑` / `↓` and
Enter, or a click or a tap on a row, go to one; `Esc` closes it. A part no
question has reads "No question matches: …" in red, and the tab stays where it
is. The box also takes a `#tag`, a `session:` or words of a tag, a session or
the title: the pending questions it finds are listed after the ids, and going
to one of several also makes the text this tab's filter.

**One connection for all tabs.** A browser opens few connections to one
server (six for HTTP/1.1), so the tabs of one browser share one live event
stream: one tab holds it and passes every update to the others; when that tab
closes another takes over. Open as many tabs as you like.

| Route | Meaning |
| --- | --- |
| `GET /` | The page with the queue; `?q=<id>` names this tab's question |
| `GET /question/<id>` | 302 to `?q=<id>` |
| `GET /api/state` | The shared state as JSON |
| `GET /api/events` | Server-Sent Events: `state` when anything changed, `tick` (the held answers' countdown, under 1 KB) once a second while answers are held, `ping` every 15 s otherwise |
| `GET /api/question/<id>` | The question in any state: `status` `pending`, `answered` (with `answered_at`, `surface`, `answered_by`, `answer` and `delivery`), `withdrawn` (with `withdrawn_at`, `withdrawn_note`), `triage`; 404 with `status` `not_found` |
| `GET /api/question/<id>/files/<name>` | A referenced file of that question, whatever its state |
| `GET /q/<id>/` and `/q/<id>/<file>` | A question's page and its files; with the cookie or the token in the path, `/q/<id>/` redirects to `/p/<key>/q/<id>/` |
| `GET /p/<key>/q/<id>/<file>` | The same files, for the holder of that question's key |
| `GET /q/<id>/files/<name>` | A referenced file, as nosniff plain text |
| `GET /api/questions/<id>` | The question as `current` carries it; 404 with `status` `answered` (and `answered_at`), `withdrawn` or `unknown` when it is not pending |
| `GET /api/questions/filter?filter=<query>` | The pending questions a filter matches, in queue order: `{"filter", "terms": [{"kind", "value"}], "ids", "count", "pending"}`; 400 for a filter over 1 KiB. Moves nothing |
| `GET /api/questions/resolve?q=<text>` | The questions any part of an id names, in every state: `{"query", "exact", "total_matches", "matches": [{"id", "status", "title", "origin_label", "created_at", "updated_at", "effective_priority"}]}` — a whole id (any case) is the one match with `exact: true`; otherwise pending and held first (by priority, then newest), then the rest newest first, at most 20; 400 for an empty query or characters outside `[A-Za-z0-9._-]`. Moves nothing |
| `POST /api/comment` | `{"id", "text"}`: message the asker |
| `POST /api/questions/<id>/answer` | Hold an answer (202), see below |
| `POST /api/questions/<id>/undo` | Cancel that question's held answer (`{"tab": true}`: without moving the terminal) |
| `POST /api/undo` | Cancel the most recent held answer (`tab` as above) |
| `POST /api/select` | `{"id": "…"}`: show that question in the terminal (no browser tab follows) |
| `POST /api/next`, `POST /api/prev` | Next / Prev as described under [Priority](#priority): `{}` moves the terminal; `{"tab": true, "current", "seen", "history", "filter"}` computes a tab's move without moving it and answers `{"id", "question", "seen", "history", "state", "filter_count"}`; with `filter` the move stays within its matches (400 for a filter that is not a string; one over 1 KiB is cut to 1 KiB on a character boundary) |
| `POST /api/priority` | `{"id", "priority"}`: set the priority of that question's session |

An answer's body is `{"response": {…}, "comment": "…"}`; with `"tab": true`
(and the tab's `seen`, `history` and `filter`) the 202 also carries
`next_id`, the question the tab goes to (within the filter's matches), and
`filter_count`. Sending a question other than the terminal's never
moves the terminal; with `"keep_current": true` (what `fasthtml-ask client`
sends) not even when the terminal shows that question. `"surface": "tui"`
records the answer as given in a terminal. A required field
left empty gets 422, an answer already held 409. A message that is empty gets
400, one over 64 KiB 413, one for an unknown question 404. A priority that is
not one of the four levels gets 400, an unknown question 404, and a question
with neither `ah_session_id` nor `asker` 409; on success the state is
returned.

In `/api/state`, `current` carries `revision`, `page_key` (it changes whenever
the question is reloaded in place), `referenced_files` (each entry as in
`request.json`, plus `available`, `problem` and `url`),
`referenced_files_rejected` and `comments`, exactly as `/api/questions/<id>`
returns it; each entry of `questions` also has `page_key`, `reloads`,
`comments_key` and `draft_epoch`, so a tab sees its own question change. Every question (in `questions`,
in `current` and in `/api/questions/<id>`) carries `session_priority`,
`priority_boost`, `boost_reason`, `effective_priority`, `boosted` and
`priority_explanation`, and `asker`, `manager`, `ah_session_id` and `origin`:
`{"label", "detail", "asker", "manager", "ah_session_id", "host", "window",
"pane_id", "submitted_from"}`, where `label` is what the surfaces show and
`detail` the tooltip text (see
[Where a question comes from](#where-a-question-comes-from)), and `tags`.
`/api/question/<id>` carries the same `origin` and `tags` in every state.

The kit is served without a token at `/api/v1/feedback-kit.css`,
`/api/v1/feedback-client.js`, `/api/v1/feedback-kit.md` and
`/api/v1/feedback-portable-subset.json`, and next to each question page.

### On a phone

The page works in a phone's browser (iOS Safari, Android Chrome) at any width
up to 768 px, and the question gets most of the screen. The top bar is one
row: ◀ and ▶ (Prev and Next) around the position, the session the question
comes from and its title (both cut with `…`), the **Files (N)** button and the
counts, then **Go to** and the priority; when they do not all fit, the row
scrolls sideways inside the bar. **Go to** opens the Go to box in a strip
under the bar, and Go or another tap on **Go to** closes it; a notice shows
in a strip under the bar too. At the bottom, the comment box is one 40 px line
beside its button, and the messages above it take at most a fifth of the
screen. Nothing else is wider than the screen, so the page does not scroll
sideways; wide tables, code and fieldsets in a question scroll inside their
own box. An option's text, however long and with code in it, wraps beside
its radio or checkbox. The top bar's buttons are 36 px tall, the comment
strip's 40 px, and every other button, option and field at least 44 px;
fields use a 16 px font, so iOS does not zoom in when you tap one. The
comment box and its button stay above the browser's toolbar and the home
indicator. A question with files shows full width; tapping **Files (N)**
opens the files over the whole screen, with **× Close** to go back, and
moving to another question closes them. The Go to box's list of matches
spans the screen's width with rows a finger can hit. On a desktop (wider
than 768 px) nothing changes. To reach the app from a phone, serve its URL over HTTPS, for example
through a tunnel; the app itself only listens on the address `--host` gives.

### Restarting

The URL token is kept in `DIR/.web-token`, so a restart on the same
directory, host and `--port` serves the same URL, and a browser tab left open
on it carries on: the page reconnects by itself and shows the questions as
they are now. With a fixed `--port` the new process waits up to 3 s for the
port while the old one shuts down; the old one releases the port first, then
sends the answers it still held. `DIR/url` holds the URL being served (for
scripts) and is removed on a clean exit. With `--port 0` every start gets a
new port, so the URL changes anyway.

### Connection and errors in the browser

The top bar shows **● Connected**, **● Connecting…** or **● Disconnected**.
When the connection is lost, a red banner says "Disconnected from Questions
server — reconnecting…" with the `--reconnect-hint` text and the last good
contact; it goes away when the server is back. If the server restarted with a
new token, the banner says the URL is no longer valid. Every action reports a
failure in the top bar's notice in red ("Send failed: could not reach the
server", …); nothing fails silently. **Send** shows "Sending…" at once. With
several answers held, the count reads **· 2 sending**. Errors from the server
show on every tab ([Errors](#errors)). A required field
left empty is named in the page and in the top bar, scrolled into view and
focused.

## Tests

`just test` runs the parser, validator, form-value, layout, send-queue,
terminal, terminal mouse-and-keyboard, HTTP, referenced-files,
messages/edit, restart-handoff, priority, tabs and question URLs, Undo
without a button, errors, author-form, empty-choice, terminal-graphics,
client-pane (`GET /api/question/<id>` and `fasthtml-ask client`),
event-stream tick, originating-session, go-to-by-partial-id, tags and filter, media / SVG
add-on and no-add-on client suites
(`tests/test_fasthtml_*.nim`).
`tests/real_terminal/test_real_fasthtml_ask_client.nim` runs `fasthtml-ask
client` in a real pty beside the running app. `just
test-real-terminal` includes `tests/real_terminal/test_real_fasthtml_ask.nim`,
which drives the built binary in a real pty, also with `--graphics=kitty` and
`--graphics=unicode`. `just test-fasthtml-ask-browser`
drives the web surface in headless Chromium, on a desktop viewport and on
emulated 390x844 and 375x812 phones with touch taps. It runs the app and the browser
in a network namespace of their own with only loopback (`unshare`, then `lo`
up with `ip`), so the host's network cannot disturb the browser; where no such
namespace can be made (macOS, Linux with user namespaces off) it prints a
`SKIP:` line with the reason and exits 77, never 0.
