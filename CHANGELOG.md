# Changelog

A milestone-by-milestone record of the 27-milestone IsoNim-TUI journey.
Entries are sourced from the actual commit history (`git log`); each
section expands the commit summary into 1–3 sentences of context.

## Unreleased

- `isonim_tui/css_capabilities` lists what the terminal renderer shows of CSS,
  per property; an editor reads it to say which values a terminal cannot show.
- `fasthtml-ask`, the questions app, is no longer part of this repository: its
  users keep it with their own tools. Gone are `isonim_tui/fasthtml/ask/`,
  `tools/fasthtml_ask`, its `just` recipes and its suites. The page format, the
  layouts, the pictures and the add-ons stay; `docs/fasthtml.md` describes them.
- The players' settings are `FASTHTML_AUDIO_PLAYER` and `FASTHTML_VIDEO_PLAYER`;
  the names with `FASTHTML_ASK_` in front are still read.
- The PNG decoder judges a picture's size before it takes memory for it: at
  most 128 MiB as pixels or as image data, and the image data has exactly the
  length the size needs. Anything else is a `PngDecodeError`, so the page
  shows the picture's alternative text. `decodePng` takes another `limit`.
- A page whose canvases would take more than 256 MiB together is not drawn as
  pictures; `fasthtml-ask` shows it as text. The pictures a page embeds share a
  limit of 256 MiB, each counted by the size its header names, whether it
  decodes or not; one that does not fit shows its alternative text.
- The pictures `fasthtml-ask` keeps for all questions share a limit of 512 MiB.
  Over it, the pictures of questions that are not on screen are drawn again when
  they are shown; what was typed stays.
- A page has one budget for its pictures, the canvases it is drawn on and the
  work of drawing it, shapes over each other and glyphs drawn for the first time
  included. `fasthtml-ask` shows a page that is over it as text and says so, and
  a picture that does not fit says so in its place. Measuring text draws no
  glyphs, and the drawn glyphs that are kept take at most 64 MiB.
  SVG pictures and video posters are drawn while they can fit in the page, and
  no longer. A page longer than the renderer takes is shown as text, where its
  end was missing before, and text over 128 pixels has its own size.
- A font size in a page is at most 10,000 pixels.
- Ctrl+S in `fasthtml-ask` presses only a submit button that is on the screen.
- A `GraphicRef` covers the rows of its link (`row`, `rows`); there was one for
  each row.
- The declarations of a CSS rule are kept once, however many selectors its list
  has, and count with the strongest selector that matches.
- A `colspan` is at most 1000, and a chart leaves out numbers over 1e300.
- The picture files a page names take at most 64 MiB in it together, counted
  each time they are named, and one that fits is read once. As text, a table has
  the columns that can be seen.
- `fasthtml-ask` listens on `127.0.0.1` by default. `--host` with any other
  address prints a warning that the traffic is plain HTTP, and a
  `--public-host` that the address does not serve prints one too.
- `fasthtml-ask`: opening the printed URL sets a cookie and redirects to `/`, so
  the token is not in the address bar or in later requests; `fasthtml-ask
  client` sends it in a header. A question's page has a key of its own that
  opens that question's files only, a page with its own script runs in an origin
  of its own, and a `POST` that relies on the cookie or on `--no-token` must be
  `application/json`. `/t/<token>/api/…` keeps working; a program that fetches
  the printed URL itself must keep cookies.
- `fasthtml-ask`: a question whose priority rises after it was shown counts as
  not yet seen, in the terminal and in every browser tab, so **Next** goes to
  it before any lower one.
- `fasthtml-ask client --among ID,ID,…` (FHA-REQ29): the pane goes through a
  list of questions. `Ctrl+N` / `Ctrl+P` or the header's buttons move to the
  next and previous open one, Send goes on to the next at once, and the pane
  closes after the last. The neighbours are fetched, parsed and their pictures
  drawn while the operator reads, so a move waits for no request.
- The **Go to** box is now one **Find** box (FHA-REQ28): part of an id, a
  `#tag`, a `session:` or words of a tag, session or title. What it finds is
  listed as you type, and Enter keeps the text as the filter when it found
  several. A bare filter word now also matches the title, in the terminal, the
  browser and `GET /api/questions/filter`.
- `fasthtml-ask` (FHA-M22, FHA-REQ27): free-form question tags and a tag /
  session filter. `request.json` may carry `"tags"` (trimmed, at most 32 of at
  most 128 bytes, duplicates by case dropped; a tag that is not well-formed
  UTF-8, holds a control, format or line/paragraph-separator character, or has
  `#` after a space, is dropped); every JSON a surface reads carries them, and
  rewriting only the tags updates every surface without reloading the page or
  losing a draft. The browser shows `#tag` pills under the bar beside a **Filter
  by tag or session…** box (`tag:`, `session:` / `from:` and bare terms, ANDed;
  a live match count; `?filter=` in the URL); a click on a tag pill or on **From
  …** filters to it, and Next, Prev and the move after Send stay within the
  matches (`1/4 matching (612 pending)`; with none, `0 matches for "…"` and
  nothing moves). The terminal shows the tags on the origin row and filters with
  `Ctrl+T` or a click; no control or format character reaches the terminal from
  the prompt, the filter chip or a session name. `fasthtml-ask client` shows the
  tags. `GET /api/questions/filter` lists the matches, and `POST /api/next|prev`
  and the answer route take `"filter"` (at most 1024 bytes; a longer one is cut
  on a character boundary, never blocking Send). Two behaviour changes, with or
  without a filter: when Next starts a new sweep, the question being left is no
  longer counted as seen in it, so Next returns to it after a whole cycle; and a
  tap on the phone's session pill now filters to that session instead of showing
  its whole label.
- `fasthtml-ask` (FHA-M21, FHA-AREQ26): go to a question by any part of its
  id, such as the last six characters (`2230a1`), in any case and in every
  state (pending, held, answered, withdrawn, triage).
  `GET /api/questions/resolve?q=` finds the matches (a whole id wins; pending
  first by priority then newest, then the rest newest first; at most 20; 400
  for anything that is not an id). The browser's Go to box ("Go to id (e.g.
  2230a1)") goes straight to the one question a part names and lists the
  matches below it when several do (keyboard, click and tap; 44 px rows on a
  phone); the terminal's `Ctrl+K` (or `/` outside a text field) opens a
  `Go to id:` prompt with live matches, showing a question that is not pending
  read-only until `Esc`; `fasthtml-ask client <part>` opens the one question
  it names, or lists the candidates and exits 2.
- `fasthtml-ask` (FHA-M20, FHA-AREQ25): every surface says which session a
  question comes from. The terminal and `fasthtml-ask client` show
  `From <session>` in bold bright cyan on the row under the title (with the
  short session id and `type · id`), the browser a teal **From …** pill beside
  the title (the full session id, pane and manager in its tooltip; on a phone
  on top of the bar), for pending, held, answered, withdrawn and triage
  questions alike. The label comes from `asker`, `native_question.pane_id`,
  `manager`, `native_question.host`/`window`, `submitted_from` and
  `ah_session_id`, and is carried as `origin` in `/api/state`,
  `/api/questions/<id>` and `/api/question/<id>`; a question naming none of
  them shows nothing.
- `fasthtml-ask` (FHA-M19): a blocking native question has no banner and takes
  no messages (FHA-AREQ20). The browser's priority selector reads **Blocking**,
  locked; the comment strip, **Send message** and the thread are gone there and
  in the terminal and client pane; `Ctrl+Enter` / `Ctrl+O` send nothing and
  `POST /api/comment` answers 409. While another question is shown, a `N
  blocking ▶` chip (browser) and `[ N blocking ▶ ^G ]` (terminal status row)
  count the blocking questions waiting and go to the first. "Other" is one of a
  choice's options (FHA-AREQ23): a `__other__` radio or checkbox paired with a
  text field marked `data-ah-other-for`. Typing into the text picks Other and
  unselects the option picked before, and a blank Other is an empty choice.
  After Send the browser shows the next question at once (FHA-AREQ22): the 202
  carries `next_detail`, the state is serialized once per version, and a
  timed-out notify command is killed without the loop waiting for it.
- `fasthtml-ask`'s browser page works on a phone (FHA-AREQ21): at 768 px and
  narrower the top bar wraps with no sideways scrolling, controls are 44 px
  tall and fields 16 px (no iOS zoom on focus), the page fills `100dvh` inside
  the safe-area insets, and the files drawer no longer opens by itself — the
  **Files (N)** button opens it over the whole screen with **× Close**. The
  kit's stylesheet makes question pages fit a phone too (tables and code
  scroll in their own box, 44 px options and buttons). Desktop is unchanged.
- FastHTML pages may carry `<audio>`, `<video>`, safe SVG (inline or `.svg`
  files: shapes, paths, text, gradients, clip paths; never script,
  `foreignObject`, animation, filters, handlers or outside references) and
  script of their own (inline or from the question's directory, never
  remote) — operator R96 / R98, FHA-AREQ24. SVG drawing (resvg's `libresvg`,
  loaded with `dlopen`), audio playback and video playback are add-ons under
  `isonim_tui/fasthtml/addons/` that a client registers in a
  `FastHtmlCapabilities`; a client that registers none compiles none and
  shows a card in their place. `fasthtml-ask` carries all three (opt out with
  `-d:fasthtmlNoSvg` / `-d:fasthtmlNoAudio` / `-d:fasthtmlNoVideo`): SVG as
  pictures in the terminal, ▶ Play / ■ Stop / ↗ Open for audio through the
  host's player (stopped by its exact pid on Stop, on another question and at
  quit), a video's poster, length and player. The web surface sends media
  types, `media-src 'self' blob: data:` and byte ranges (`206 Partial
  Content`), and frames a scripted page without `allow-same-origin`, its
  proposals confirmed outside it. The flake's dev shell provides `resvg` and
  `RESVG_LIB_PATH`.
- `fasthtml-ask` ranks **blocking** questions above urgent ones (FHA-AREQ20): a
  live native question dialog that the asking side queued (`request.json`
  `session_priority: "blocking"` beside a `native_question` object) comes first
  in the list, on Next and after a Send, tagged `[BLOCKING · native]` in the
  terminal and badged "BLOCKING · native question — answering unblocks
  notifications" in the browser. It is never a session's level: no override,
  boost or priority setting reaches or removes it.
- `fasthtml-ask`'s terminal (FHA-M14, FHA-AREQ18): a page with its own
  `comment` control (every `fleet-ask quick` page) shows that one comment box,
  with **Send Message** right under its Send button, instead of a second one;
  cards are whole boxes (both side borders on every row, the controls inside,
  the legend in the top border); words wrap across inline elements, so `(` and
  a link stay together; file links read `[name]` and open on a click or
  Tab + Enter; placeholders are dimmed; messages have a status row of their
  own above the always-visible key help. Clicks hit the control drawn under
  them inside cards at any scroll offset (never the card border; buttons on
  their face only); `1`…`9` choose an option of the focused choice (the
  priority keys stay on `Alt+1`…`4` there), `Esc` leaves a text field, and Tab
  reaches the file links and `[Files (N)]`.
- `fasthtml-ask --graphics=media`, and `auto` over mosh: the prose stays sharp
  text while the page's images and charts are drawn as 24-bit half-block cells.
  Under tmux, one client that shows Sixel gets native Sixel even beside mosh
  clients (tmux sends it only to those that can show it); a tmux client nested
  in a pane of the same server counts by whoever views that pane. The tmux
  probing runs on its own thread, every `tmux` / `ps` killed after 3 s, so a
  slow tmux server never stalls the web server or the terminal.
- `fasthtml-ask client --question <id>` shows one question in a terminal pane
  beside the running app, locked to it and moving nothing else: a pending one
  is answered there (the app holds and writes the answer), an answered one
  shows "✓ ALREADY ANSWERED" with the recorded answer, the question read-only
  and its files, a withdrawn or unknown one says so; it follows the app over
  its event stream and reads the state directory read-only while the app is
  away. `GET /api/question/<id>` answers for every state.
- The browser's top bar has a "Go to q-..." box (an id or a pasted URL), and
  a tab on a question that is no longer pending shows its state in a banner,
  the recorded answer, and the page read-only with its files.
- All tabs of a browser share one event stream (one tab holds it, the others
  get its updates over a BroadcastChannel), so a 7th tab no longer hangs at
  the browser's per-server connection limit; and a held answer's countdown is
  sent as a small `tick` event instead of the whole state every second.

- `fasthtml-ask --graphics=auto|kitty|kitty-direct|sixel|iterm2|unicode|sextant|halfblock|off`
  (and `$FASTHTML_ASK_GRAPHICS`) draws a question's content as pictures in the
  terminal while its form controls stay interactive widgets between them. The
  rich HTML renderer (`isonim_tui/fasthtml/rich_html/`: CSS layout engine,
  pure-Nim TrueType, RGBA raster, PNG, cell tiers and protocol emitters) is
  ported from Metacraft Labs' CodeTracer and relicensed under MIT;
  `layout.layoutPageHybrid` splits a page into pictures and controls, and
  `fasthtml/graphics.nim` draws them as Kitty Unicode placeholders (tmux-safe),
  Kitty placements, Sixel, iTerm2 images or Unicode octant / sextant /
  half-block cells, cached per question, content, width and mode, falling back
  to the text renderer without a font or on a renderer failure.
- `fasthtml-ask`'s browser drawer of referenced files opens by itself on a
  question that lists files, at the first file that can be loaded; closed with
  **×** or the Files chip it stays closed until the tab moves to another
  question. Long lines wrap beside the line numbers (a **Wrap** chip turns it
  off), and a long path in the file list and header keeps its file name whole,
  the directory shortened with `…`.
- `fasthtml-ask`'s browser refuses an empty choice before it posts (the
  `options` rule and `data-ah-choice` pages), showing the reason in its
  notice. The browser suite runs in a loopback-only network namespace of its
  own, and reports SKIP (exit 77) where none can be made.
- `fasthtml-ask` honours `data-ah-choice`: a page of any type marks the
  controls of its choice, and an answer whose marked controls and comment are
  all empty is refused (`400` `empty_choice`); the question JSON lists them as
  `choice_fields`, and the attribute is in the portable subset.
- `fasthtml-ask` keeps every answer's form values in `answers/<id>.json`
  (`values`, beside the mapped `response`), and refuses an `options` answer
  with nothing chosen and no comment on both surfaces (`400` `empty_choice` on
  the web, the reason on the terminal); an empty choice with a comment is
  still accepted.
- `fasthtml-ask` gives every question a URL (`<URL>?q=<id>`, and
  `<URL>question/<id>` redirecting to it; the token bootstrap keeps `q`) and
  lets each browser tab show its own question: Prev / Next / Send / Cancel send
  / messages / priority act on the tab's question, the address bar and title
  follow it, and neither the terminal nor other tabs replace it
  (`POST /api/select` moves the terminal only). `POST /api/next|prev` and the
  answer and undo routes take `"tab": true`; `GET /api/questions/<id>` returns
  the same JSON as `current`, and 404 with `answered` / `withdrawn` /
  `unknown` for a question that is not pending, which the page shows with a
  **Next pending question** button. A Send from a tab no longer moves the
  terminal off its question.
- `fasthtml-ask` has no Undo button any more: the top bar counts held sends
  (`· 1 sending`), and Prev to a held question shows its live countdown with
  Cancel send; `Ctrl+Z` still undoes the latest send.
- `fasthtml-ask` shows every error (unwritable answers or events, failed
  hooks, unreadable queue entries or priorities) on the terminal's row 2 and on
  every browser tab in red until dismissed (`Ctrl+E` / **Dismiss**), whichever
  question it concerns; the state JSON carries it as `error`.
- `fasthtml-ask` keeps the values of a page that answers a structured type
  with its own form (an `options` question without an options list, or a
  `confirmation` / `question` page whose fields are not the synthesized ones)
  instead of mapping them to an empty response.
- `fasthtml-ask` (`tools/fasthtml_ask`, `just build-fasthtml-ask`): one
  process that answers a queue of FastHTML questions in the terminal and in
  a browser. It renders each question's page with the isonim-tui widgets,
  serves the same pages over HTTP with a per-launch URL token, keeps both
  surfaces in step over Server-Sent Events, holds every answer for an undo
  window (15 s by default) before writing it atomically to the state
  directory, logs it to `events.jsonl` and runs an `--on-answer-cmd` hook.
  `fasthtml-ask validate` checks a page against the portable FastHTML
  subset.
- `fasthtml-ask` shows the files a question mentions: `request.json`'s
  `referenced_files` lists files packaged under `queue/<id>/files/`, served as
  nosniff plain text and opened in a **Files (N)** drawer beside the question
  (from the drawer or from the page's `a.ah-file-ref` links, scrolled to and
  highlighting `#L<a>-L<b>`, diffs coloured) and in a `Ctrl+F` viewer in the
  terminal, without touching the form's draft. Symlinks out of `files/` are
  refused.
- `fasthtml-ask` sends messages to the asker without answering
  (`queue/<id>/comments.jsonl`, `POST /api/comment`, `--on-comment-cmd`,
  `question.commented`), shows the thread on both surfaces, and reloads a
  question its asker edits in place (`revision`), keeping what was typed. The
  web Undo Send control is now a compact `Undo (Ns)` chip beside the pending
  count.
- Mouse coordinates from the PosixDriver are 0-based, as `MouseEvent`
  documents and the Windows driver already reported them: the input parser
  converted nothing, so every SGR-1006 click arrived one row and one column
  down-right of where it was made.
- The `fasthtml-ask` terminal draws its form rows itself and resolves each
  click against the row drawn under it, so clicks select the exact radio,
  checkbox, multi-select or select option, focus text fields with the caret
  where they land, and press buttons, at any scroll offset and with or
  without the Undo banner. The focused control has a cyan `▶` / `┃` gutter
  and frame, a reverse-video caret or button, and a key-help row for it;
  `Tab` / `Shift+Tab` (as terminals send it) move by field, `↑` / `↓` move
  inside radio groups, multi-selects and selects, `Space` / `Enter` act, and
  the buttons read `[ Send Answer (^S) ]` and `[ Send Message (^O) ]`. The
  files viewer gains `◀` / `▶` / `[ Close Esc ]` buttons; `G` reaches the end
  again, and a click on the file text beside its list no longer switches
  files.
- `fasthtml-ask` keeps its web URL across restarts: the token lives in
  `<dir>/.web-token` (0600; `--ephemeral-token` opts out), the URL being
  served is in `<dir>/url`, and with a fixed `--port` a new process retries
  the bind for 3 s while the old one releases the port before committing its
  held answers. The browser shell shows a connection pill and a disconnect
  banner (`--reconnect-hint`), resynchronises when the server is back (also
  after a restart that reset its state version), reports every failed request
  instead of swallowing it, says "Sending…" at once, names the extra held
  sends in the Undo chip (`Undo (12s · +1)`), and shows a blocked required
  field in the top bar with the field scrolled into view.
- `fasthtml-ask` orders the queue by session priority (urgent, high,
  normal, low) and the asker's one-level boost (`session_priority`,
  `priority_boost`, `boost_reason`; a boost never reaches urgent), with live
  overrides in `<dir>/session-priorities.json`. The question on screen is
  never replaced by a new arrival: Next goes to the highest-priority question
  not yet seen in the current sweep, a Send moves to the top waiting
  question, and Prev walks back through the questions visited (so it reaches
  a held send to cancel). The terminal shows `[URGENT]` / `[HIGH+]` / … tags
  and sets priorities with `Alt+1`..`Alt+4`; the browser has a priority
  selector, a `+boost` pill and keys `1`..`4`; `POST /api/priority`,
  `POST /api/next` / `/api/prev`, the `priority.changed` event and
  `--on-priority-cmd`.
- `isonim_tui/fasthtml` adds a forgiving HTML parser (`dom`), the
  portable-subset validator (`portable`), the feedback kit's typed form
  values (`forms`) and a terminal layout of FastHTML pages (`layout`).
- Workers reach ViewModels through IsoNim's async values:
  `isonim_tui/worker/worker_stream` adds `toServiceStream` (a worker as a
  service stream whose one chunk is its result) and `createWorkerValue`
  (the async value of a worker's result, with loading, pending, failure,
  and the cancellation of a replaced question's worker).
- **Breaking:** the bridge to IsoNim's retired resource API,
  `bindToDeferredResource` and `toDeferredResource`, is removed from
  `isonim_tui/worker/worker` (and from the testing harness's re-exports),
  together with the worker module's re-exports of IsoNim's resource types.
  IsoNim is removing that resource API, so the bridge could not be kept.
  Replace `w.toDeferredResource()` with `createWorkerValue` (an async
  value that spawns a worker per question), or with `toServiceStream(w)`
  for a single worker you already hold.
- `isonim_tui/loading` adds `Loading`, the terminal renderer's loading
  boundary: a fallback while a value read under it has no answer, the
  content once it has, the content kept while a new question is asked.
- A horizontal `Container` keeps the style a child sets on one of its
  rows (a tree's cursor row in reverse video, say) on that child's slot of
  the row; it used to paint the whole row in the container's style. Rows
  no child styles are built exactly as before.
- The code browser example shows the directory tree and the text area
  side by side, each in half of the screen, so the selected file's
  contents are visible; at 80x20 the text area used to be laid out below
  the tree, off screen. Its golden snapshot is re-recorded and now
  compared by `test_demos_compile_and_run`.
- The system monitor example's golden is re-recorded: it predated the
  compositor's ghost-cell fix for wide glyphs and still showed a space
  after the header's star. It is now compared by
  `test_demos_compile_and_run`.
- The data table example's golden is re-recorded for the same reason, and
  is now compared too.
- The markdown viewer example's golden, which already matched, is now
  compared too, so every example's case fails on a painting change.
- The calculator example's ViewModel keeps its state in signals and its
  display follows them: clicking the keypad paints the result, where the
  display used to stay at the value it was mounted with. Its `pendingOp`
  field is now the `operation` signal.
- The dictionary example's ViewModel keeps the query in a signal and
  derives the matching entries with a memo; typing filters the painted
  list. `newDictionaryVM` and `mountDictionary` take the word list
  (`WordList` by default).
- The code browser example's ViewModel keeps the selected file in a
  signal and derives its contents with a memo; `select` shows another
  file in the text area.
- The log viewer example follows its log: `LogSource` is now a stream of
  lines (`follow`) instead of a one-time read, the ViewModel folds it into
  an async value, and lines that arrive later are appended to the log.
  `standInLogSource` takes the lines that arrive later and their interval,
  `streamAll` is removed, and the stream is cancelled when the ViewModel is
  disposed, directly or with the owner it was mounted under.
- The task app demo's ViewModel keeps its tasks in a signal; added and
  toggled tasks repaint the list, and the empty-list placeholder follows
  the tasks. `mountTaskAppDemo` takes the ViewModel to show;
  `newDemoTaskAppVM` builds the demo's three tasks, its default.

## M27 — Production Release: Docs, Examples, Catalog (current)

The stamp-of-readiness milestone. Ships `docs/` covering every
subsystem, eight standalone demo apps under `examples/`, the
`FEATURE_PARITY.md` feature checklist, and this `CHANGELOG.md`. The
mandatory `test_demos_compile_and_run` mounts each example under
`TerminalTestHarness`, drives a recorded scenario, and gates against
a stored golden snapshot.

## M26 — WebDriver: Textual-compatible D/M/P packet driver

Adds `drivers/web_driver.nim`, a `Driver` implementation that emits
Textual's D/M/P packet stream over stdio. Pairs with the
`isonim-tui-serve` sibling repo, which provides a WebSocket bridge to
xterm.js so a TUI app can serve itself to a browser. Live-browser
Playwright e2e is explicitly deferred to a follow-up.

## M25 — Advanced introspection: Recording, Replay, Time-Travel, Layout debug

Adds the `Recording`/`Replayer` pipeline, byte-identical replay
(`test_record_replay_byte_identical`), an HTML timeline view
(`test_timeline_html_diffable`), and the layout assertions
`assertNoOverlap` / `assertSinglePassPaint`. Recording captures every
event + paint stamped against virtual time so a full session
round-trips through serialisation with no drift.

## M24 — Continuous Benchmarking: github-action-benchmark format + CI

Adds `benchmarks/` with one source per metric, `scripts/collect-bench-
mark-metrics.sh` to produce `bench-results/benchmark_results.json` in
the github-action-benchmark schema, and `scripts/render-bench-report.sh`
for the standalone HTML report. CI publishes the JSON so regressions
flag automatically against a moving baseline.

## M23 — Textual Compatibility Suite: initial 8 ports

Lands `examples/ports/` with eight Nim ports of Textual's own
`tests/snapshot_tests/snapshot_apps/` — `button_outline`,
`button_widths`, `placeholder_disabled`, `rules`, `sparkline`,
`progress_gradient`, `listview_index`, and `data_table_row_labels`.
The `test_textual_compat` suite mounts each port and gates against an
isonim-tui-recorded golden, with a tagged-failure registry left empty
so every port is expected to pass.

## M22 — Cross-Platform Task App: shared core across web and TUI

Demonstrates the IsoNim Layer-1/2/3/4 split end-to-end. The task app's
ViewModel (`examples/task_app/core/vm.nim`) is byte-identical between
the TUI target and the web target; the `tui/leaves.nim` and `web/`
modules pick the platform-specific widgets. Five canonical states ship
as snapshots in `test_task_app_tui_snapshot_five_states`.

## M21 — Tier-3e widgets

RichLog, Log, ProgressBar, Sparkline, Header, Footer, Welcome

Wraps up the widget catalogue with output / chrome widgets. RichLog
adds a configurable ring buffer + auto-follow; ProgressBar threads the
M7 animator for smooth fills; Sparkline ports Textual's three
summary-function variants. Header / Footer dock at top / bottom with
title + key-binding rows.

## M20 — Tier-3d: Markdown + MarkdownViewer

Adds `widgets/markdown.nim` — a CommonMark parser + renderer. Headings,
paragraphs, lists, code blocks, block quotes, links, and tables flow
through the M5 cascade so themes apply uniformly. The
`test_markdown_renders_textual_readme` test renders Textual's actual
README to ensure realistic content survives.

## M19 — Tier-3c: TextArea (multi-line code editor)

Multi-line editor with grapheme-aware cursor, soft wrap, configurable
tab size, undo/redo (depth configurable), read-only mode, and stub
syntax highlighting for Python and Nim keywords. Tree-sitter integration
was scoped out — the API surface is stable, ready for a later upgrade.

## M18 — Tier-3b: Tree + DirectoryTree

Adds the generic `Tree` widget with lazy children loading, plus a
specialised `DirectoryTree` that lists filesystem paths via
`os.walkDir`. `test_directory_tree_real_fs` exercises against a real
on-disk tree to cover lazy expansion semantics.

## M17 — Tier-3a: DataTable

Virtualised rows + columns. Sortable headers, selection, fixed
columns, and a viewport-aware paint path so 1000-row tables stay
cheap to scroll. The `test_datatable_virtualisation_perf` benchmark
gates the perf contract.

## M16 — Command Palette: fuzzy matching + Provider system

Adds `command/palette.nim` and `command/fuzzy.nim`. Commands aren't a
static list — apps register Provider objects that yield commands lazily
based on the active query. The fuzzy matcher implements Sublime-style
scoring (contiguous matches > word-boundary > gapped) gated by a
captured Textual corpus.

## M15 — Workers: background tasks

Per-harness worker manager + cooperative cancellation + a `{.work.}`
decorator macro. State machine
(`pending → running → completed | cancelled | failed`) is exhaustively
tested; cancellation flips a flag that workers check on each yield.
`test_workers_isolated_per_harness` proves no cross-talk between
parallel harnesses.

## M14 — Tier-2 widgets

Eleven widgets in one milestone: Tabs, TabbedContent, ContentSwitcher,
ListView, OptionList, Select, Collapsible, Modal, Toast, LoadingIndicator,
and Image. Modal lands the focus-trap contract; Toast wires into the M7
animator for fade-out; Image probes terminal capabilities for the right
protocol (Kitty / Unicode fallback shipped).

## M13 — Tier-1c: Input widget

Single-line text editing with grapheme-aware cursor, password masking,
suggestions, validators, and `onChange` / `onSubmit` callbacks. The
`test_input_typing_and_cursor` and `test_input_grapheme_cursor` corpora
cover the editing semantics.

## M12 — Focus manager + Tier-1b widgets

Adds `focus/manager.nim` (Tab / Shift-Tab navigation, focus traps,
programmatic focus mutation) plus the interactive widget tier: Button,
Switch, Checkbox, RadioButton, RadioSet. Activation contract (Enter /
Space / mouse click) is uniform across the tier.

## M11 — Tier-1a widgets: Static, Label, Container, Placeholder, Rule

Foundational primitives. Every higher-tier widget builds on these. The
`test_m11_widget_snapshot_coverage` corpus locks in the per-widget
appearance.

## M10 — WindowsDriver: ReadConsoleInputW, VT processing, parity with PosixDriver

Win32-native driver covering raw input via `ReadConsoleInputW`, console
VT mode, ctrl-c handler, and resize. `test_windows_driver_*` tests run
on Windows CI and assert byte-parity with the POSIX driver where the
APIs overlap.

## M9 — PosixDriver: termios, alt-screen, mouse, resize, signals

The production POSIX driver: termios raw mode, alt-screen entry/exit,
mouse SGR encoding, SIGWINCH self-pipe for resize, SIGTERM clean exit.
`test_posix_driver_real_pty` opens an actual pty for end-to-end I/O
testing.

## M8 — Compositor: strip cache, dirty regions, layered output, line diff

Single-pass paint pipeline. Strip cache keys identical lines; dirty
region tracking minimises ANSI emission; layered overlays support
modals / toasts. `test_compositor_idle_no_writes` proves zero bytes
leave the driver when nothing changed.

## M7 — Animation engine: Animator, 33 easings, blend protocol, animate() API

Frame-driven animator with byte-parity easing curves
(`test_easing_byte_parity`), gamma-correct colour blending, and a
clean `animate(...)` callsite that targets any property. The harness
runs against a virtual clock so animations advance deterministically
in tests.

## M6 — Theming: ColorSystem, textual-dark/light, luminosity blending

Token-driven theming. `ColorSystem` mirrors Textual's
luminosity-spread byte-for-byte; `textual-dark` and `textual-light`
ship as reference themes. Runtime swap (`test_runtime_theme_switch`)
invalidates the M5 cache.

## M5 — TCSS engine: tokenize, parse, match, cascade, properties, cache

Full Textual-compatible CSS dialect. Tokenizer + parser cover the
upstream stylesheet corpus
(`test_css_tokenize_real_textual_corpus`); selector matcher returns
specificity triples; cascade applies inheritance + theme tokens; the
result is cached keyed by `(node.id, theme.id, focusedId, hoverId)`.

## M4 — Input parser corpus + adapter wrapping nim-termctl's parser

Wraps `nim-termctl`'s byte-level parser into the
`TerminalEvent`-emitting input layer. Comprehensive corpus tests
(`test_input_simple_keys_corpus`, `test_input_mouse_sgr_corpus`,
`test_input_kitty_protocol`) cover the input grammar.

## M3 — Layout engine integration: cell-snapped Yoga, dock, arrange, reflow

Binds Yoga via FFI for flexbox layout. Cell-snapping rounds half-cell
positions (`test_layout_cell_snap_integer_real_yoga`); dock / arrange
implement Textual's dock layout for top/bottom/left/right pinning.
Reflow delta tracking minimises repaints on resize.

## M2 — TerminalTestHarness: HeadlessDriver, Pilot, Introspection, 6-format snapshots

The user-facing test API. Bundles renderer + headless driver +
compositor + virtual clock + node-id counter + event log + introspection
into one ref object. Six snapshot formats (plaintext / ansi / cellmap /
svg / annotated-svg / treedump) round out the diagnostic surface.

## M1 — Text width, grapheme clusters, Content/Rich Text, ANSI encoding

Wide-character + zwj-emoji-safe cell width measurement. Grapheme
cluster iteration; Content type for styled text spans; ANSI SGR
encoding (truecolor + minimal-transition).
`test_grapheme_width_emoji_zwj` covers the corner cases.

## M0 — Foundation

The starting surface: `Cell` / `Strip` / `ScreenBuffer` value types
with cached display width and content hash; production
`TerminalRenderer` satisfying the `RendererBackend` concept;
value-typed event system parity with `isonim/web/dom_api.nim`. Per-thread
node-id counter as `{.threadvar.}` so parallel harnesses don't alias.
