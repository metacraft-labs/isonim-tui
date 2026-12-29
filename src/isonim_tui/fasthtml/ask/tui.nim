## fasthtml/ask/tui.nim — the terminal surface of FastHTML Ask.
##
## Draws the shared `AskCore` into an isonim-tui `TerminalTestHarness`
## (its renderer and compositor; the harness is the renderer bundle, used
## headless in tests and behind the PosixDriver in the app):
##
## ```
## row 0      the URL, ◀ Prev  n/N  Next ▶, the pending count (`· N sending`
##            while answers are held), [Files (N)]
## row 1      the question's title rule: its priority tag (`[URGENT]`,
##            `[HIGH+]`, …), title, boost reason (and type, id when row 2
##            is not shown)
## row 2      the originating session, when the question names one
##            (FHA-AREQ25): `From <origin label>` in bold bright cyan, the
##            short session id, `type · id`
## body       the question laid out by `fasthtml/layout`, scrolled, its
##            message thread, the comment field, [ Send Message (^O) ] —
##            or, while open (Ctrl+F), the referenced-files viewer
## rows-2     the status row: the latest message or notice (else blank)
## last row   the key help for the focused control, always shown
## ```
##
## **One comment field.** A page with its own control named `comment`
## (every `fleet-ask quick` page) gets no second, shell comment field: that
## control is the comment, `Send Message (^O)` sends it as a message, and
## the Send Message button follows the page's submit button.
##
## **Rows, not widget trees.** Each form control is an isonim-tui widget
## (`Input`, `TextArea`, `Checkbox`, `RadioSet`, `Select`, `Button`) that
## holds the control's state and edits it from keys, but the view draws
## every row itself from that state: a two-column focus gutter (`▶` on the
## focused row), the control's frame in the accent colour while focused, a
## reverse-video caret in text fields, a dimmed placeholder, and
## reverse-video buttons. A control inside a card is drawn inside the
## card's side borders (`layout.frameLine`). File links in the text are
## chips (`[name]`) that a click, or Tab then Enter, opens. Every drawn row is recorded with what
## it shows (which field, which option, which text column), so a mouse
## click is resolved against exactly what is on the screen — the same map,
## at any scroll offset, with or without a held question's Cancel send line.
##
## **Undo Send** has no button or banner while another question is shown
## (spec FHA-AREQ14): row 0 counts the held sends, and a held question —
## reached with Prev — leads its body with "This answer is being sent in
## N s — [ Cancel send: u ]", repainted every second while anything is
## held. `Ctrl+Z` still cancels the most recent held send.
##
## **Focus** is per field: `Tab` / `Shift+Tab` move between fields (a
## radio group or a multi-select is one stop), `↑` / `↓` move between
## fields and inside radio groups, multi-selects and an open select.
## The body scrolls to keep the focused row in view with a row of margin.
##
## The referenced-files viewer replaces the body only: the question's view
## (its widgets, so its draft) is kept as it is and shown again on close.
## A question edited in place by its asker is rebuilt with what the
## operator had changed carried over by field name (`forms.carryDraft`).
## A question's widgets are kept while the app runs, so going to another
## question and back keeps what was typed; Undo rebuilds them from the
## restored draft.
##
## **Go to** (FHA-AREQ26): `Ctrl+K`, or `/` outside a text field, opens a
## `Find:` prompt on the status row; any part of a question's id
## (`2230a1`), a whole id or a URL finds it in every state
## (`lookup.resolveQuestionId`), with the matches listed above the prompt as
## it is typed (`↑` / `↓` pick, `Enter` goes, `Esc` cancels). A pending
## question becomes the current one (the one it replaces onto the visit
## history); one that is not pending (answered, withdrawn, triage) is shown
## read-only over the current one — its banner, the recorded answer and its
## page with the recorded values, as `fasthtml-ask client` shows it — until
## `Esc` (or Prev / Next) goes back. The prompt is the app's terminal's
## only: a client pane shows one question.

import std/[strutils, tables, options, json, base64, sets, os, hashes]
from std/unicode import Rune, runes, `$`, runeLen, runeAt, validateUtf8
import ../../renderer, ../../events
import ../../testing/harness
from ../../compositor import nil
from ../../drivers/headless_driver import writeRaw
import ../../widgets/[input, textarea, checkbox, radio_set, radio_button, select, button, borders]
import ../../text/width
from ../../css/properties import bsRound
import ../forms, ../layout, ../portable, ../graphics, ../capabilities
from ../rich_html/png import encodePng
import ./core, ./question, ./store, ./lookup, ./record_card, ./tags

type
  FieldKind* = enum
    fkInput, fkTextArea, fkCheckbox, fkRadios, fkSelect, fkMultiCheck, fkButton, fkComment,
    fkSendMessage,
    fkLink,                      ## a file link in the page's text (a Tab stop; Enter opens it)
    fkFiles,                     ## row 0's [Files (N)] (a Tab stop; Enter opens the viewer)
    fkMedia                      ## an `<audio>` / `<video>` with its add-on: Play / Stop / Open

  MediaAction* = enum
    maPlay = "▶ Play"
    maStop = "■ Stop"
    maOpen = "↗ Open"
    maWebUi = "↗ WebUI"

  Field = ref object
    kind: FieldKind
    controls: seq[int]           ## control indices this field edits
    label: string
    required: bool
    input: InputWidget
    area: TextAreaWidget
    check: CheckboxWidget
    radios: RadioSetWidget
    select: SelectWidget
    checks: seq[CheckboxWidget]
    button: ButtonWidget
    text: string                 ## a button's face: "[ Send Answer (^S) ]"
    cursor: int                  ## the option under the keyboard (radios, multi-select, open select)
    open: bool                   ## a select's option list is shown
    hscroll: int                 ## first cell of an input shown
    isComment: bool              ## the page's own `comment` control: the one comment field
    placeholder: string          ## a textarea's placeholder (an input's is in its widget)
    frames: seq[Frame]           ## the card borders around its rows, innermost first
    href: string                 ## fkLink: the file it opens
    media: MediaRef              ## fkMedia: the element
    mediaPath: string            ## fkMedia: the file it plays ("" when it is not available)
    actions: seq[MediaAction]    ## fkMedia: its buttons, left to right (`cursor` is the focused one)
    playingPid: int              ## fkMedia: the player running for it (0: none)

  PartKind = enum pkLine, pkLabel, pkField, pkGraphic

  Part = object
    kind: PartKind
    line: Line
    field: int                   ## index into QuestionView.fields
    graphic: PageGraphic         ## pkGraphic: the picture
    grow: int                    ## pkGraphic: its row
    frames: seq[Frame]           ## pkGraphic: the card borders around it
    links: seq[(int, int)]       ## pkLine: (segment, fkLink field) of its file links

  QuestionView = ref object
    q: Question
    width: int
    submits: seq[FhControl]      ## the submit buttons it shows
    parts: seq[Part]
    fields: seq[Field]
    stops: seq[int]              ## field indices in Tab order
    focus: int                   ## focused field (index into fields), -1 = none
    reveal: bool                 ## scroll the focused row into view at the next paint
    scrollTop: int               ## first virtual row shown
    totalRows: int               ## virtual rows at the last paint
    draftEpoch: int
    shownHeld: bool              ## built from the held values (read-only)
    recorded: bool               ## built read-only for a client lock (`ClientLock.readOnly`)
    blocking: bool               ## a blocking native question: no comment, Send Message or thread
    lockEpoch: int               ## the `ClientLock.epoch` it was built with
    commentsKey: string          ## the thread it was built with
    dropped: bool                ## its pictures were let go: built again when it is shown

  RowKind* = enum
    vrText,                      ## a line of the page, the thread, a notice
    vrLabel,                     ## a field's label
    vrFrame,                     ## a text field's top / bottom border
    vrInputText,                 ## an input's text row
    vrAreaText,                  ## one of a textarea's text rows
    vrCheck,                     ## a checkbox
    vrOption,                    ## a radio, a multi-select checkbox, an open select's option
    vrSelect,                    ## a select's closed face
    vrButton,                    ## a button
    vrMoreAbove, vrMoreBelow,    ## the scroll indicators
    vrGraphic,                   ## a row of a picture of the page (graphics mode)
    vrMedia                      ## a media element's buttons (`spans`)

  VRow = object
    kind: RowKind
    line: Line
    field: int                   ## -1 for page text
    sub: int                     ## option index (vrOption), text row (vrAreaText), picture row (vrGraphic)
    textCol: int                 ## screen column of the first text cell (vrInputText, vrAreaText)
    graphic: PageGraphic         ## vrGraphic: the picture
    xoff: int                    ## cells of card border left of the content
    marker: bool                 ## the focus row (`▶`, or a focused link chip)
    col0, col1: int              ## vrButton: the button's face, [col0, col1)
    spans: seq[(int, int)]       ## vrMedia: each action's face, [col0, col1)

  ScreenRow* = object
    ## What one body row of the screen shows (tests, diagnostics, clicks).
    row*: int
    kind*: RowKind
    field*: int
    fieldKind*: FieldKind
    sub*: int

  HitAction = enum haPrev, haNext, haCancelSend, haDismissError, haFiles, haFilePrev, haFileNext,
                   haFileClose, haBlocking, haGotoMatch,
                   haFilterTag, haFilterSession, haClearFilter, haClose

  Hit = object
    row, col0, col1: int
    action: HitAction
    arg: int                     ## haGotoMatch: the match's index; haFilterTag: the tag's

  FilterPrompt* = object
    ## The `Ctrl+T` tag / session filter prompt (FHA-REQ27).
    open*: bool
    text*: string                ## what was typed

  GotoPrompt* = object
    ## The `Ctrl+K` / `/` Go to prompt (FHA-AREQ26).
    open*: bool
    text*: string                ## what was typed
    found*: ResolveResult        ## the matches of `text` (live from `GotoLiveChars` characters)
    searched: string             ## the text `found` is for
    ids: int                     ## the first `ids` of `found.matches` are matches of the id;
                                 ## the others, pending questions the text filters (FHA-REQ28)
    filtered: int                ## how many pending questions the text filters
    sel*: int                    ## the highlighted match
    error*: string               ## the last Enter's refusal ("No question matches: …")

  ClientLock* = ref object
    ## `fasthtml-ask client` (`client.nim`): this view shows one question
    ## only, which may no longer be pending. nil on the app's own terminal,
    ## where nothing below applies.
    id*: string
    headerNote*: string          ## row 0, after the id: the connection ("live", "offline …")
    banner*: Line                ## a status row under the title (empty: none)
    lead*: seq[Line]             ## rows above the question's body (the recorded answer);
                                 ## the whole body when there is no question to show
    readOnly*: bool              ## nothing can be sent from this pane (answered, withdrawn, offline)
    readOnlyWhy*: string         ## what a refused Send, message or priority key says
    values*: JsonNode            ## the values the read-only page shows (the recorded answer); nil: its defaults
    epoch*: int                  ## bumped by the client on every change (the view is rebuilt)
    onStep*: proc(delta: int) {.closure.}  ## Prev / Next within the pane's questions (`--among`);
                                 ## nil: the pane is locked to one
    position*, total*: int       ## which of them this is (1-based), of how many still open

  AskTui* = ref object
    lock*: ClientLock            ## non-nil in `fasthtml-ask client`
    h*: TerminalTestHarness
    core*: AskCore
    url*: string
    stateDir*: string
    views: Table[string, QuestionView]
    hits: seq[Hit]
    shown: seq[(int, VRow)]      ## (screen row, row) of the body at the last paint
    bodyTop*, bodyHeight*: int
    quitRequested*: bool
    paintedVersion: int
    dismissedError*: int         ## the last `core.errorId` dismissed here (Ctrl+E)
    message*: string             ## a local, transient message (validation)
    pendingOutput*: string       ## bytes to write before the next paint
    filesOpen*: bool             ## the referenced-files viewer is shown
    fileQid: string              ## the question the viewer was opened on
    fileIdx*: int                ## the file shown
    fileTop*: int                ## first line shown (0-based)
    fileLeft: int                ## first column shown
    fileRange: (int, int)        ## the range highlighted (0 = none)
    fileCache: Table[string, seq[string]]
    listRows: seq[(int, int)]    ## (screen row, file index) of the viewer's list
    listCols: int                ## the list's width (clicks right of it are not on the list)
    gfx*: GraphicsConfig         ## the graphics tier (gtAsciiFallback: the text renderer)
    rasterCache: Table[string, PageGraphic]  ## pictures by `rasterKey`
    maxPictureBytes*: int        ## what the pictures of all questions may take (`boundPictures`)
    rasterCount*: int            ## pictures drawn (cache misses), for tests and diagnostics
    kept: Table[string, QuestionView]  ## the form a read-only view (offline, recorded) replaced
    buildCount*: int             ## how many question views were laid out (tests)
    rasterFailed*: bool          ## the last build fell back to text after a raster failure
    overBudget: Table[string, (Question, int)]  ## the pages, and widths, that were over a budget
    kittySent: HashSet[uint32]   ## Kitty images uploaded to this terminal
    overlayKey: string           ## the pixel-overlay slices at the last paint
    kittyPlaced: seq[uint32]     ## Kitty images placed at the last overlay
    lastOverlay*: string         ## the pixel-overlay bytes of the last paint that wrote one
    caps*: FastHtmlCapabilities  ## the add-ons this client registered (FHA-AREQ24)
    playing*: ActivePlayback     ## the one player running for this terminal
    mediaNote: string            ## the last media action's outcome (the status row)
    goto*: GotoPrompt            ## the Go to prompt (FHA-AREQ26)
    filterPrompt*: FilterPrompt  ## the filter prompt (FHA-REQ27)
    peek*: string                ## a question that is not pending shown read-only by Go to; "" = none
    peekQ: Question              ## its content (nil when it cannot be read)
    peekLock: ClientLock         ## its banner, recorded answer and refusal
    peekRecord*: JsonNode        ## its `recordJson`
    gotoCache: ResolveCache

  ActivePlayback* = object
    ## A player started from this terminal: stopped by its exact pid on
    ## Stop, when the terminal shows another question, and at teardown.
    kind*: MediaKind
    pid*: int                    ## 0: nothing playing
    qid*: string
    path*: string

const
  HeaderBg = "#2e3440"
  BannerBg = "#5c4a1e"
  Muted = "bright_black"
  Accent = "bright_cyan"
  FocusBg = "#1d3b53"            ## behind the focused option / checkbox row
  ButtonBg = "#3b4252"
  MaxFieldWidth = 72
  Gutter = 2                     ## the focus gutter's width
  WheelStep = 3
  GotoLiveChars* = 3             ## matches are listed as the prompt is typed from this many characters
  GotoListMax = 8                ## match rows shown above the prompt

# ----------------------------------------------------------------------------
# Rows
# ----------------------------------------------------------------------------

proc styleText(r: TerminalRenderer; node: TerminalNode; st: TextStyle) =
  if st.fg.len > 0: r.setStyle(node, "color", st.fg)
  if st.bg.len > 0: r.setStyle(node, "background-color", st.bg)
  if st.bold: r.setStyle(node, "bold", "true")
  if st.italic: r.setStyle(node, "italic", "true")
  if st.underline: r.setStyle(node, "underline", "true")
  if st.dim: r.setStyle(node, "dim", "true")
  if st.reverse: r.setStyle(node, "reverse", "true")

proc rowNode(r: TerminalRenderer; line: Line; width: int): TerminalNode =
  ## One terminal row: a box whose children are styled text nodes (the
  ## compositor draws an all-text box as one row, segment by segment).
  result = r.createElement("div")
  var l = line
  if lineWidth(l) > width:
    var cut: Line = @[]
    var used = 0
    for s in l:
      let w = displayWidth(s.text)
      if used + w <= width:
        cut.add s
        used += w
      else:
        var part = ""
        var pw = 0
        for ch in s.text.runes:
          let cw = displayWidth($ch)
          if used + pw + cw > width: break
          part.add $ch
          pw += cw
        if part.len > 0: cut.add Seg(text: part, style: s.style)
        break
    l = cut
  if l.len == 0: l = @[Seg(text: " ")]
  for s in l:
    if s.text.len == 0: continue
    let t = r.createTextNode(s.text)
    styleText(r, t, s.style)
    r.appendChild(result, t)
  if result.children.len == 0: r.appendChild(result, r.createTextNode(" "))

proc clusters(s: string): seq[string] =
  for c in graphemeClusters(s): result.add c.text

proc cellsOf(cs: seq[string]; a, b: int): int =
  for i in a ..< min(b, cs.len): result += clusterDisplayWidth(cs[i])

# ----------------------------------------------------------------------------
# Building a question's view
# ----------------------------------------------------------------------------

proc fieldWidth(width: int): int = max(10, min(MaxFieldWidth, width - Gutter - 2))

proc innerWidth(width: int; frames: seq[Frame]): int =
  ## The cells a framed block's rows have (the innermost frame's).
  if frames.len > 0: frames[0].innerW else: width

proc addField(v: QuestionView; f: Field): int =
  v.fields.add f
  v.fields.high

const MaxThreadShown = 8

proc commentsKeyOf(q: Question): string =
  $q.comments.len & ":" & (if q.comments.len > 0: q.comments[^1].getOrDefault("id").getStr else: "")

proc clockOf(ts: string): string =
  ## `HH:MM` of an RFC 3339 time, as written (UTC); "" when malformed.
  let t = ts.find('T')
  if t >= 0 and ts.len >= t + 6: ts[t + 1 .. t + 5] else: ""

proc threadLines(q: Question; width: int): seq[Line] =
  ## The last `MaxThreadShown` messages, wrapped to `width`.
  if q.comments.len == 0: return
  result.add plainLine("  Messages (" & $q.comments.len & ")", TextStyle(fg: Muted, bold: true))
  let first = max(0, q.comments.len - MaxThreadShown)
  if first > 0:
    result.add plainLine("    … " & $first & " earlier", TextStyle(fg: Muted))
  for c in q.comments[first .. ^1]:
    let author = (let a = c.getOrDefault("author").getStr; if a.len > 0: a else: "agent")
    let head = "    " & author & " " & clockOf(c.getOrDefault("ts").getStr) & "  "
    let style = TextStyle(fg: (if author == "operator": "bright_cyan" else: "bright_yellow"), bold: true)
    var text = c.getOrDefault("text").getStr.replace("\t", "    ")
    var firstLine = true
    let avail = max(10, width - displayWidth(head) - 1)
    for para in text.splitLines:
      var rest = para
      while true:
        var cut = ""
        var w = 0
        for ch in rest.runes:
          let cw = displayWidth($ch)
          if w + cw > avail: break
          cut.add $ch
          w += cw
        rest = rest[cut.len .. ^1]
        if firstLine:
          result.add @[Seg(text: head, style: style), Seg(text: cut)]
          firstLine = false
        else:
          result.add @[Seg(text: spaces(displayWidth(head))), Seg(text: cut)]
        if rest.len == 0 or cut.len == 0: break

proc isGenericSend(label: string): bool =
  label.strip.toLowerAscii in ["", "send", "submit", "send answer", "ok"]

const
  MaxRasterCache = 96
  OverBudgetNote* = "Shown as text, without its pictures: drawing this page takes more than the limit."

const MaxPngFileBytes = 8_000_000

const MaxResolvedBytes* = 64 * 1024 * 1024
  ## What the picture files of a page may take in it together, as data URIs.

proc imageResolver*(dir: string; caps: FastHtmlCapabilities;
                    maxBytes = MaxResolvedBytes): ImageResolver =
  ## A page's `img` source (a PNG of the question's directory `dir`, or an SVG
  ## drawn by the SVG add-on) as a PNG data URI; `LeftOutSrc` for one that would
  ## take the page's files over `maxBytes`, counted each time the page names
  ## one, or is over a limit by itself, and "" for one that is no picture.
  ##
  ## A file that fits is read once, whatever names it has: it is known by its
  ## device and number once it is open. Nothing is kept of one that does not
  ## fit, and a PNG that does not is not read. What an SVG takes is known once
  ## it is drawn, so after the first that does not fit no other is drawn.
  const prefix = "data:image/png;base64,"
  var known: Table[(DeviceId, FileId), string]
  var used = 0
  var drawSvg = true
  proc read(f: File; lower: string; size: BiggestInt): string =
    if lower.endsWith(".svg"):
      if caps.svg == nil: return ""
      if size > MaxSvgBytes or not drawSvg: return LeftOutSrc
      let r = caps.svg(f.readAll, MaxSvgPixels, MaxSvgPixels)
      if r.image.isNone: return if r.error == OverPageLimit: LeftOutSrc else: ""
      let img = r.image.get
      result = prefix & base64.encode(encodePng(img.width, img.height, img.pixels))
      if result.len > maxBytes - used:
        drawSvg = false
        result = LeftOutSrc
      return
    if not lower.endsWith(".png"): return ""
    if size > MaxPngFileBytes or prefix.len + (size + 2) div 3 * 4 > maxBytes - used: return LeftOutSrc
    prefix & base64.encode(f.readAll)
  result = proc (src: string): string =
    let path = containedFile(dir, src.split('?')[0].split('#')[0])
    if path.isNone: return ""
    try:
      let f = open(path.get)
      defer: f.close()
      let info = f.getFileInfo
      if info.kind != pcFile: return ""
      if info.id notin known: known[info.id] = read(f, path.get.toLowerAscii, info.size)
      result = known.getOrDefault(info.id)
      if result.len == 0 or result == LeftOutSrc: return
      if result.len > maxBytes - used: return LeftOutSrc
      used += result.len
    except CatchableError, OSError:
      result = ""

proc mediaFile*(q: Question; src: string): string =
  ## The file a media source plays: a file of the question's directory, or
  ## a `data:` URI written once to a private temporary file; "" when none.
  let s = src.strip
  if s.len == 0: return ""
  if s.toLowerAscii.startsWith("data:"):
    let comma = s.find(',')
    if comma < 0 or ";base64" notin s[0 ..< comma].toLowerAscii: return ""
    let mime = s[5 ..< comma].split(';')[0].toLowerAscii
    let ext = if "wav" in mime: ".wav" elif "mpeg" in mime: ".mp3" elif "ogg" in mime: ".ogg"
              elif "flac" in mime: ".flac" elif "mp4" in mime: ".mp4" elif "webm" in mime: ".webm"
              else: ".bin"
    try:
      let bytes = base64.decode(s[comma + 1 .. ^1])
      let dir = getTempDir() / ("fasthtml-ask-media-" & $getCurrentProcessId())
      createDir(dir)
      let path = dir / (q.id & "-" & $hash(bytes) & ext)
      if not fileExists(path):
        writeFile(path, bytes)
        setFilePermissions(path, {fpUserRead, fpUserWrite})
      return path
    except CatchableError, OSError:
      return ""
  let p = containedFile(q.qd.dir, s.split('?')[0].split('#')[0])
  if p.isSome: p.get else: ""

proc blockCols(b: Block; cols: int): int =
  ## The cells a picture block is drawn in: its own (media mode, inside its
  ## frames), else the page's.
  if b.cols > 0: min(b.cols, cols) else: cols

proc canvasBytes(g: PageGraphic): int =
  ## What `g` takes: its pixels and what is kept to send them again.
  if g == nil: return 0
  result = g.img.pixels.len
  for u in g.uploads: result += u.len

proc makeRoom(t: AskTui; bytes: int; keep: HashSet[string]) =
  ## Empty the picture cache, but for the pictures `keep` of the page being
  ## built, before another one of `bytes` would fill it.
  var held = bytes
  for g in t.rasterCache.values: held += g.canvasBytes
  if t.rasterCache.len < MaxRasterCache and held <= MaxCanvasBytes: return
  var gone: seq[string] = @[]
  for key in t.rasterCache.keys:
    if key notin keep: gone.add key
  if gone.len == 0: return
  for key in gone: t.rasterCache.del key
  t.kittySent.clear()

proc graphicBlocks(t: AskTui; q: Question; cols: int): seq[Block] =
  ## The page as pictures and control blocks, each picture drawn once per
  ## (question, content, pixel width, cell size, theme, tier) and cached.
  ## In media mode the page is laid out as text and only its images and
  ## charts are pictures. Raises when the renderer fails or the page's
  ## pictures are over `MaxCanvasBytes` together (the caller falls back to
  ## text).
  let caps = t.caps.forOnePage
  result = if t.gfx.textProse:
             layoutPage(q.doc, q.form, cols, media = true, resolveImage = imageResolver(q.qd.dir, caps),
                        cellW = t.gfx.cellW, caps = caps)
           else:
             layoutPageHybrid(q.doc, q.form, t.gfx.pixelWidth(cols), imageResolver(q.qd.dir, caps),
                              caps = caps)
  # A video's poster, through the video add-on, as a picture above its controls.
  if caps.video != nil:
    var withPosters: seq[Block] = @[]
    for b in result:
      if b.kind == bkMedia and b.media.kind == mkVideo and b.media.poster.len > 0:
        let pp = containedFile(q.qd.dir, b.media.poster)
        if pp.isSome:
          let r = caps.video.poster(pp.get, t.gfx.pixelWidth(cols), MaxSvgPixels)
          if r.image.isSome:
            let img = r.image.get
            withPosters.add Block(kind: bkGraphic, cols: (if t.gfx.textProse: cols else: 0),
              html: "<img src=\"data:image/png;base64," &
                    base64.encode(encodePng(img.width, img.height, img.pixels)) & "\" alt=\"poster\">",
              lines: @[plainLine("▣ poster: " & b.media.poster, TextStyle(fg: Muted))])
          elif r.error == OverPageLimit:
            withPosters.add Block(kind: bkLines,
              lines: @[plainLine("▣ poster " & OverPageLimit & ": " & b.media.poster, TextStyle(fg: Muted))])
      withPosters.add b
    result = withPosters
  let css = pageCss(q.doc)
  # The page's pictures share one limit, however its controls divide it.
  var mine: HashSet[string]
  let budget = newPageBudget()
  for b in result:
    if b.kind != bkGraphic: continue
    let bc = blockCols(b, cols)
    let key = t.gfx.rasterKey(q.id, b.html, css, bc)
    if key in mine: continue
    # A picture that did not fit in the page's budget is drawn when it does.
    let old = t.rasterCache.getOrDefault(key)
    if old != nil and old.leftOut > 0 and old.leftOut <= budget.pictures - old.imageBytes:
      t.rasterCache.del key
    if not t.rasterCache.hasKey(key):
      inc t.rasterCount
      let g = rasterizeFragment(t.gfx, b.html, (if t.gfx.textProse: "" else: css), bc, b.refs,
                                key, budget = budget,
                                makeRoom = proc (bytes: int) = t.makeRoom(bytes, mine))
      if g != nil: g.prepareCells(t.gfx)
      t.rasterCache[key] = g
    elif t.rasterCache[key] != nil:
      let g = t.rasterCache[key]
      budget.pictures = max(0, budget.pictures - g.imageBytes)
      budget.canvas -= g.img.pixels.len
      budget.work -= g.work
    mine.incl key
    if budget.canvas < 0 or budget.work < 0:
      raise newException(PageLimitError, "the page's pictures are over the limit")

proc shownQuestion*(t: AskTui): Question =
  ## The question on screen: the one Go to shows read-only, else the
  ## current one.
  if t.peek.len > 0: t.peekQ else: t.core.currentQuestion

proc recordLock(t: AskTui): ClientLock =
  ## What makes the view read-only: the question Go to shows, else a client
  ## pane's lock (nil on the app's terminal showing a pending question).
  if t.peek.len > 0: t.peekLock else: t.lock

proc viewEpoch(lk: ClientLock): int =
  ## What of the pane's state a view is built from: a recorded question's
  ## changes with every record; a pending one takes nothing from the lock, so
  ## its view (built ahead, or left by Prev / Next) stays good.
  if lk.readOnly or lk.lead.len > 0: lk.epoch else: 0

proc shownSubmits(form: FhForm; blocks: seq[Block]): seq[FhControl] =
  ## The submit buttons on the screen. ^S presses no other.
  for c in form.submitButtons:
    for b in blocks:
      if b.kind == bkSubmit and b.control == c.index:
        result.add c
        break

proc build(t: AskTui; q: Question; width: int; st: FormState;
           comment: string; readOnly: bool): QuestionView =
  inc t.buildCount
  let r = t.h.renderer
  let v = QuestionView(q: q, width: width, focus: -1, shownHeld: readOnly,
                       commentsKey: commentsKeyOf(q))
  proc addLines(lines: seq[Line]) =
    for l in lines: v.parts.add Part(kind: pkLine, line: l, field: -1)
  # A client pane on an answered (withdrawn, offline) question: its
  # recorded answer above the page, and no button that could send.
  let lk = t.recordLock
  let recorded = readOnly and lk != nil and lk.readOnly
  v.recorded = recorded
  if lk != nil:
    addLines(lk.lead)
    v.lockEpoch = lk.viewEpoch
  if not q.portable:
    var lines: seq[Line] = @[]
    lines.add plainLine("This question needs a web browser.", TextStyle(bold: true))
    lines.add @[]
    if q.request.prompt.len > 0:
      for w in q.request.prompt.splitLines(): lines.add plainLine(w)
      lines.add @[]
    lines.add plainLine($q.violations.len & " part(s) of the page are outside the portable subset:",
                        TextStyle(fg: Muted))
    for i, x in q.violations:
      if i >= 3: break
      lines.add plainLine("  " & x.file & ":" & $x.line & "  " & x.kind & "  " & x.name,
                          TextStyle(fg: Muted))
    lines.add @[]
    lines.add @[Seg(text: "Open it at "), Seg(text: t.url & "q/" & q.id & "/",
                                              style: TextStyle(fg: "bright_blue", underline: true))]
    addLines(lines)
    return v
  let gcols = max(20, width - 1)
  var blocks: seq[Block] = @[]
  t.rasterFailed = false
  if t.gfx.graphical:
    try:
      # A page that was over its budget is over it until it changes.
      if t.overBudget.getOrDefault(q.id) == (q, gcols):
        raise newException(PageLimitError, "over the page's limit")
      blocks = t.graphicBlocks(q, gcols)
    except PageLimitError:
      t.rasterFailed = true
      blocks = @[]
      t.overBudget[q.id] = (q, gcols)
      addLines(@[plainLine(OverBudgetNote, TextStyle(fg: Muted, italic: true)), @[]])
    except CatchableError:
      t.rasterFailed = true
      blocks = @[]
  if blocks.len == 0 or not t.gfx.graphical:
    blocks = layoutPage(q.doc, q.form, gcols, caps = t.caps)
  let form = q.form
  # The button ^S presses: the first submit button, unless several named
  # ones make the operator choose.
  let submitButtons = shownSubmits(form, blocks)
  v.submits = submitButtons
  var named = 0
  for b in submitButtons:
    if b.name.len > 0: inc named
  let ctrlSTarget = if submitButtons.len > 0 and named <= 1: submitButtons[0].index else: -1
  # A blocking native question (FHA-AREQ20) takes no messages: no comment
  # field of the shell's, no Send Message, no thread. A page's own field
  # named `comment` stays one of its fields, sent with the answer.
  let blocking = t.core.priorityOf(q).blocking
  v.blocking = blocking
  # The page's own comment control, when it has one, is the comment field.
  var commentCtl = -1
  if not blocking:
    for c in form.controls:
      if c.name.toLowerAscii == "comment" and c.kind in {fcTextarea, fcText}:
        commentCtl = c.index
        break
  var lastSubmitBlock = -1
  for i, b in blocks:
    if b.kind == bkSubmit: lastSubmitBlock = i
  proc state(i: int): FieldState = (if i < st.len: st[i] else: FieldState())
  proc labelPart(fi: int) = v.parts.add Part(kind: pkLabel, field: fi)
  proc fieldPart(fi: int) = v.parts.add Part(kind: pkField, field: fi)
  proc addSendMessage() =
    let mf = Field(kind: fkSendMessage, label: "Send Message", text: "[ Send Message (^O) ]")
    mf.button = newButton(r, mf.text)
    fieldPart(v.addField(mf))
  for bi, b in blocks:
    let fw = fieldWidth(innerWidth(width, b.frames))
    case b.kind
    of bkLines:
      for l in b.lines:
        var p = Part(kind: pkLine, line: l, field: -1)
        for si, sg in l:
          if sg.href.len > 0:
            let lf = Field(kind: fkLink, label: sg.text, href: sg.href)
            p.links.add (si, v.addField(lf))
        v.parts.add p
    of bkMedia:
      let m = b.media
      let enabled = (m.kind == mkAudio and t.caps.audio != nil) or
                    (m.kind == mkVideo and t.caps.video != nil)
      if not enabled:
        # The card of a client without the add-on.
        addLines(b.lines)
        if m.kind == mkVideo:
          addLines(@[@[Seg(text: "  Open it at "),
                       Seg(text: t.url & "q/" & q.id & "/",
                           style: TextStyle(fg: "bright_blue", underline: true))]])
        continue
      let path = mediaFile(q, m.src)
      let info = if path.len == 0: MediaInfo(durationSecs: -1, error: "no playable source")
                 elif m.kind == mkAudio: t.caps.audio.probe(path)
                 else: t.caps.video.probe(path)
      let about = if info.error.len > 0: info.error else: info.describe
      addLines(@[@[Seg(text: (if m.kind == mkAudio: "♪ " else: "▶ "), style: TextStyle(fg: Accent, bold: true)),
                   Seg(text: (if m.kind == mkAudio: "Audio: " else: "Video: ") & m.label, style: TextStyle(bold: true)),
                   Seg(text: (if about.len > 0: "  · " & about else: ""), style: TextStyle(fg: Muted))]])
      var f = Field(kind: fkMedia, label: m.label, media: m, mediaPath: path, frames: b.frames,
                    actions: (if m.kind == mkAudio: @[maPlay, maStop, maOpen]
                              else: @[maPlay, maStop, maWebUi]))
      if t.playing.pid > 0 and t.playing.qid == q.id and t.playing.path == path:
        f.playingPid = t.playing.pid
      fieldPart(v.addField(f))
    of bkGraphic:
      let g = t.rasterCache.getOrDefault(t.gfx.rasterKey(q.id, b.html, pageCss(q.doc), blockCols(b, gcols)))
      if g != nil:
        for r in 0 ..< g.rows:
          v.parts.add Part(kind: pkGraphic, field: -1, graphic: g, grow: r, frames: b.frames)
      else:
        addLines(b.lines)            # media mode: the text rendering when it draws nothing
    of bkControl:
      let c = form.controls[b.control]
      let s = state(c.index)
      var f = Field(controls: @[c.index], label: c.label, required: c.required, frames: b.frames,
                    placeholder: c.placeholder)
      if c.index == commentCtl:
        f.isComment = true
        f.label = "Comment — sent with the answer (^S), or alone as a message (^O)"
      case c.kind
      of fcText, fcNumber, fcRange:
        f.kind = fkInput
        if c.kind == fcRange and (c.min.len > 0 or c.max.len > 0):
          f.label.add " (" & c.min & "–" & c.max & ")"
        f.input = newInput(r, value = s.text, placeholder = c.placeholder, width = fw)
        let fi = v.addField(f)
        labelPart(fi)
        fieldPart(fi)
      of fcTextarea:
        f.kind = fkTextArea
        f.area = newTextArea(r, text = s.text, width = fw, viewportHeight = 4)
        let fi = v.addField(f)
        labelPart(fi)
        fieldPart(fi)
      of fcCheckbox:
        f.kind = fkCheckbox
        f.check = newCheckbox(r, label = c.label, value = s.checked)
        fieldPart(v.addField(f))
      of fcSelect:
        if c.multiple:
          f.kind = fkMultiCheck
          for i, o in c.options:
            f.checks.add newCheckbox(r, label = o.label, value = i in s.selected)
          let fi = v.addField(f)
          labelPart(fi)
          fieldPart(fi)
        else:
          f.kind = fkSelect
          var choices: seq[SelectChoice] = @[]
          for o in c.options: choices.add SelectChoice(id: o.value, label: o.label)
          f.select = newSelect(t.h, choices, selectedIndex = (if s.selected.len > 0: s.selected[0] else: -1),
                               width = min(fw, 40))
          let fi = v.addField(f)
          labelPart(fi)
          fieldPart(fi)
      else: discard
    of bkRadioGroup:
      let first = form.controls[b.radios[0]]
      var f = Field(kind: fkRadios, controls: b.radios, label: first.name,
                    required: first.required, frames: b.frames)
      f.radios = newRadioSet(r)
      for ci in b.radios:
        let c = form.controls[ci]
        f.radios.add newRadioButton(r, label = c.label, value = c.value,
                                    selected = state(ci).checked)
      f.cursor = max(0, f.radios.selectedIndex)
      fieldPart(v.addField(f))
    of bkSubmit:
      if recorded: continue
      let c = form.controls[b.control]
      let label = if isGenericSend(c.label): "Send Answer" else: c.label
      var f = Field(kind: fkButton, controls: @[c.index], label: label, frames: b.frames)
      f.text = "[ " & label & (if c.index == ctrlSTarget: " (^S)" else: "") & " ]"
      f.button = newButton(r, f.text)
      fieldPart(v.addField(f))
      # One comment field: Send Message sits right after the page's (last)
      # submit button.
      if commentCtl >= 0 and bi == lastSubmitBlock: addSendMessage()
  let fw = fieldWidth(width)
  if commentCtl < 0 and not blocking:
    # The message thread, then the shell's comment field and its Send
    # Message button (none on a recorded, read-only view).
    addLines(@[newSeq[Seg]()])
    addLines(threadLines(q, width))
    if not recorded:
      var cf = Field(kind: fkComment,
                     label: "Comment — sent with the answer, or alone with Send Message (^O)")
      cf.input = newInput(r, value = comment, placeholder = "a note or a message for the asker", width = fw)
      let ci = v.addField(cf)
      labelPart(ci)
      fieldPart(ci)
      addSendMessage()
  if recorded:
    return v
  # A page without a submit button still has one, at the end.
  var hasSubmit = false
  for f in v.fields:
    if f.kind == fkButton: hasSubmit = true
  if not hasSubmit:
    let bf = Field(kind: fkButton, controls: @[], label: "Send Answer",
                   text: "[ Send Answer (^S) ]")
    bf.button = newButton(r, bf.text)
    fieldPart(v.addField(bf))
    if commentCtl >= 0: addSendMessage()
  if commentCtl >= 0:
    # The thread under the buttons (the comment field is the page's).
    addLines(@[newSeq[Seg]()])
    addLines(threadLines(q, width))
  for p in v.parts:
    if p.kind == pkField: v.stops.add p.field
    elif p.kind == pkLine:
      for (_, fi) in p.links: v.stops.add fi
  if q.files.len > 0:
    v.stops.add v.addField(Field(kind: fkFiles, label: "Files"))
  # The first stop that is not a link (the page's first control).
  for fi in v.stops:
    if v.fields[fi].kind notin {fkLink, fkFiles}:
      v.focus = fi
      break
  if v.focus < 0 and v.stops.len > 0: v.focus = v.stops[0]
  v

proc formState(v: QuestionView): FormState =
  ## The field states the widgets hold now.
  result = v.q.form.initialState
  for f in v.fields:
    case f.kind
    of fkInput: result[f.controls[0]].text = f.input.value
    of fkTextArea: result[f.controls[0]].text = f.area.text
    of fkCheckbox: result[f.controls[0]].checked = f.check.value
    of fkRadios:
      for k, ci in f.controls: result[ci].checked = f.radios.buttons[k].selected
    of fkSelect:
      result[f.controls[0]].selected =
        if f.select.selectedIndex >= 0: @[f.select.selectedIndex] else: @[]
    of fkMultiCheck:
      var sel: seq[int] = @[]
      for i, c in f.checks:
        if c.value: sel.add i
      result[f.controls[0]].selected = sel
    of fkButton, fkComment, fkSendMessage, fkLink, fkFiles, fkMedia: discard

proc commentField(v: QuestionView): int =
  ## The comment field: the shell's, or the page's own `comment` control.
  for i, f in v.fields:
    if f.kind == fkComment or f.isComment: return i
  -1

proc fieldText(f: Field): string =
  case f.kind
  of fkTextArea: f.area.text
  of fkInput, fkComment: f.input.value
  else: ""

proc comment(v: QuestionView): string =
  ## The shell comment field's text ("" when the comment is a page control:
  ## its text travels with the page's values).
  for f in v.fields:
    if f.kind == fkComment: return f.input.value

# ----------------------------------------------------------------------------
# The view for the current question
# ----------------------------------------------------------------------------

proc newAskTui*(h: TerminalTestHarness; core: AskCore; url, stateDir: string;
                gfx = GraphicsConfig(tier: gtAsciiFallback, cellW: DefaultCellW,
                                     cellH: DefaultCellH);
                caps = FastHtmlCapabilities()): AskTui =
  ## `caps`: the add-ons the client registered; without them `<svg>`,
  ## `<audio>` and `<video>` show their fallback cards.
  AskTui(h: h, core: core, url: url, stateDir: stateDir, paintedVersion: -1, gfx: gfx, caps: caps,
         maxPictureBytes: 2 * MaxCanvasBytes)

proc setGraphics*(t: AskTui; gfx: GraphicsConfig) =
  ## Switch the graphics tier: every view is rebuilt at the next paint.
  t.gfx = gfx
  t.views.clear()
  t.overBudget.clear()
  t.overlayKey = ""
  t.paintedVersion = -1

proc heldPictureBytes*(t: AskTui): int =
  ## What the pictures kept for all questions take: in the views, in the forms
  ## put aside and in the cache, each picture once.
  var seen: HashSet[pointer]
  proc add(sum: var int; g: PageGraphic) =
    if g != nil and not seen.containsOrIncl(cast[pointer](g)): sum += g.canvasBytes
  for views in [t.views, t.kept]:
    for v in views.values:
      for p in v.parts: result.add p.graphic
  for g in t.rasterCache.values: result.add g

proc boundPictures(t: AskTui; built: string) =
  ## Let go of the pictures of the questions that are neither on screen nor
  ## just `built`, when all of them are over `maxPictureBytes`. A view keeps
  ## its form, and is laid out again when it is shown.
  if t.heldPictureBytes <= t.maxPictureBytes: return
  let q = t.shownQuestion
  let onScreen = if q == nil: "" else: q.id
  var used: HashSet[pointer]
  for views in [t.views, t.kept]:
    for id, v in views:
      let keep = id == built or id == onScreen
      for p in v.parts.mitems:
        if p.graphic == nil: continue
        if keep: used.incl cast[pointer](p.graphic)
        else:
          p.graphic = nil
          v.dropped = true
  var gone: seq[string] = @[]
  for key, g in t.rasterCache:
    if cast[pointer](g) notin used: gone.add key
  if gone.len == 0: return
  for key in gone: t.rasterCache.del key
  t.kittySent.clear()

proc warm*(t: AskTui; q: Question) =
  ## Build the view of a pending question that is not on screen yet, its
  ## pictures included, so that showing it only draws it.
  if q == nil or t.lock == nil or t.core.isHeld(q.id): return
  if t.views.hasKey(q.id):
    # Seen before: its view holds what was typed, and is carried over to an
    # edited page when shown. Only the pictures are drawn ahead.
    if q.portable and t.gfx.graphical:
      try: discard t.graphicBlocks(q, max(20, t.h.cols - 1))
      except CatchableError: discard     # shown as text, as `build` does
      t.boundPictures(q.id)
    return
  # As a pending question: what the lock says is about the one on screen.
  let (readOnly, lead) = (t.lock.readOnly, t.lock.lead)
  t.lock.readOnly = false
  t.lock.lead = @[]
  defer:
    t.lock.readOnly = readOnly
    t.lock.lead = lead
  let draft = t.core.draftFor(q.id)
  let nv = if draft.isSome: t.build(q, t.h.cols, q.form.stateFromValues(draft.get.values), draft.get.comment, false)
           else: t.build(q, t.h.cols, q.form.initialState, "", false)
  if draft.isSome: nv.draftEpoch = draft.get.epoch
  t.views[q.id] = nv
  t.boundPictures(q.id)

proc currentView(t: AskTui): QuestionView =
  ## The view of the current question, (re)built when it is new, when the
  ## width changed, when Undo restored a draft, or when it became or
  ## stopped being held.
  let q = t.shownQuestion
  if q == nil: return nil
  let lk = t.recordLock
  let recorded = lk != nil and lk.readOnly
  let held = t.core.isHeld(q.id) or recorded
  let draft = t.core.draftFor(q.id)
  var v = t.views.getOrDefault(q.id)
  let width = t.h.cols
  var rebuild = v == nil or v.dropped or v.width != width or v.shownHeld != held or v.q != q or
                v.commentsKey != commentsKeyOf(q) or v.recorded != recorded or
                (lk != nil and v.lockEpoch != lk.viewEpoch)
  if not rebuild and draft.isSome and draft.get.epoch != v.draftEpoch: rebuild = true
  if not rebuild: return v
  var st: FormState
  var comment = ""
  var epoch = 0
  if recorded:
    let vals = lk.values
    st = if vals != nil and vals.kind == JObject: q.form.stateFromValues(vals)
         else: q.form.initialState
  elif held:
    let h = t.core.held[q.id]
    st = q.form.stateFromValues(h.values)
    comment = h.comment
  elif draft.isSome and (v == nil or draft.get.epoch != v.draftEpoch):
    st = q.form.stateFromValues(draft.get.values)
    comment = draft.get.comment
    epoch = draft.get.epoch
  elif t.kept.hasKey(q.id):
    # Pending again (the app came back): what was typed before.
    let k = t.kept[q.id]
    st = if k.q == q: k.formState else: carryDraft(k.q.form, k.formState, q.form)
    comment = k.comment
    epoch = k.draftEpoch
  elif v != nil and not v.shownHeld:
    # The same page keeps its widgets' state; a page the asker edited in
    # place keeps what the operator had changed, by field name.
    st = if v.q == q: v.formState else: carryDraft(v.q.form, v.formState, q.form)
    comment = v.comment
    epoch = v.draftEpoch
  else:
    st = q.form.initialState
  if recorded and v != nil and not v.shownHeld: t.kept[q.id] = v
  let nv = t.build(q, width, st, comment, held)
  if not held: t.kept.del q.id
  nv.draftEpoch = (if epoch != 0: epoch elif draft.isSome: draft.get.epoch else: 0)
  if v != nil and v.width == width and not held and not v.shownHeld and v.focus >= 0:
    if v.q == q and v.fields.len == nv.fields.len:
      # A rebuild for the thread or a resize: the same fields, the same focus.
      nv.focus = v.focus
      nv.fields[nv.focus].cursor = v.fields[v.focus].cursor
    else:
      nv.focus = min(v.focus, nv.fields.high)
      let fk = v.fields[v.focus].kind
      if fk in {fkComment, fkSendMessage}:
        for i, f in nv.fields:
          if f.kind == fk: nv.focus = i
    nv.scrollTop = v.scrollTop
  t.views[q.id] = nv
  t.boundPictures(q.id)
  nv

proc forgetGone(t: AskTui) =
  var gone: seq[string] = @[]
  for id in t.views.keys:
    if t.core.find(id) == nil and id != t.peek: gone.add id
  for id in gone:
    t.views.del id
    t.kept.del id
    t.overBudget.del id

proc unsent*(t: AskTui): int =
  ## How many questions hold something typed or chosen that was not sent.
  for id, v in t.views:
    let e = if v.shownHeld: t.kept.getOrDefault(id) else: v
    if e != nil and (e.formState != e.q.form.initialState or e.comment.len > 0): inc result

proc leaveQuestion*(t: AskTui) =
  ## The pane shows another question from now on: until it is painted, no
  ## row or button of the old one can be clicked.
  t.shown.setLen(0)
  t.hits.setLen(0)
  t.filesOpen = false

# ----------------------------------------------------------------------------
# Drawing a field
# ----------------------------------------------------------------------------

proc gutter(mark: string): Seg =
  Seg(text: mark, style: TextStyle(fg: Accent, bold: true))

const PlaceholderStyle = TextStyle(fg: Muted, italic: true, dim: true)

proc frameRows(f: Field; inner: int; focused: bool): (Line, Line) =
  let g = bordersGlyphs(bsRound)
  let st = TextStyle(fg: (if focused: Accent else: Muted), bold: focused)
  let mark = gutter("  ")
  (@[mark, Seg(text: topBorderRow(g, inner), style: st)],
   @[mark, Seg(text: bottomBorderRow(g, inner), style: st)])

proc inputTextRow(f: Field; focused: bool): Line =
  ## `│text│` with the caret drawn in reverse video while focused, the
  ## text scrolled sideways so the caret stays inside the frame.
  let w = f.input
  let inner = max(1, w.width)
  let frame = TextStyle(fg: (if focused: Accent else: Muted), bold: focused)
  let mark = gutter("  ")
  result = @[mark, Seg(text: "│", style: frame)]
  if w.value.len == 0:
    let ph = w.placeholder
    let phStyle = PlaceholderStyle
    if focused:
      # The caret on an empty cell, the placeholder dimmed after it: never
      # mistaken for typed text, gone at the first key.
      result.add Seg(text: " ", style: TextStyle(reverse: true))
      var restCut = ""
      var used = 1
      for c in clusters(ph):
        if used + clusterDisplayWidth(c) > inner: break
        restCut.add c
        used += clusterDisplayWidth(c)
      result.add Seg(text: restCut, style: phStyle)
      result.add Seg(text: spaces(max(0, inner - used)))
    else:
      var shown = ""
      var used = 0
      for c in clusters(ph):
        if used + clusterDisplayWidth(c) > inner: break
        shown.add c
        used += clusterDisplayWidth(c)
      result.add Seg(text: shown, style: phStyle)
      result.add Seg(text: spaces(inner - used))
    f.hscroll = 0
  else:
    var cs = clusters(w.value)
    if w.password:
      for i in 0 ..< cs.len: cs[i] = "•"
    let cur = max(0, min(w.cursorPos, cs.len))
    let curCell = cellsOf(cs, 0, cur)
    let caretW = if cur < cs.len: clusterDisplayWidth(cs[cur]) else: 1
    if focused:
      if curCell < f.hscroll: f.hscroll = curCell
      if curCell + caretW > f.hscroll + inner: f.hscroll = curCell + caretW - inner
    else:
      f.hscroll = 0
    f.hscroll = max(0, f.hscroll)
    var before, caret, after = ""
    var pos = 0
    var used = 0
    for i, c in cs:
      let cw = clusterDisplayWidth(c)
      if pos >= f.hscroll and pos + cw <= f.hscroll + inner:
        if focused and i == cur: caret = c
        elif focused and i > cur: after.add c
        else: before.add c
        used += cw
      pos += cw
    result.add Seg(text: before)
    if focused:
      if caret.len == 0 and cur >= cs.len and used < inner:
        caret = " "
        used += 1
      if caret.len > 0: result.add Seg(text: caret, style: TextStyle(reverse: true))
      result.add Seg(text: after)
    result.add Seg(text: spaces(max(0, inner - used)))
  result.add Seg(text: "│", style: frame)

proc areaClampScroll(a: TextAreaWidget; rows: seq[DisplayRow]) =
  if rows.len == 0: return
  let cur = a.displayRowOf(a.selection.cursor, rows)
  if cur < a.scrollY: a.scrollY = cur
  if cur > a.scrollY + a.viewportHeight - 1: a.scrollY = cur - a.viewportHeight + 1
  a.scrollY = max(0, min(a.scrollY, max(0, rows.len - a.viewportHeight)))

proc areaTextRows(f: Field; focused: bool): seq[Line] =
  let a = f.area
  let inner = max(1, a.width)
  let frame = TextStyle(fg: (if focused: Accent else: Muted), bold: focused)
  let mark = gutter("  ")
  let rows = a.allDisplayRows
  let empty = a.text.len == 0
  a.areaClampScroll(rows)
  let curRow = if rows.len > 0: a.displayRowOf(a.selection.cursor, rows) else: -1
  for k in 0 ..< a.viewportHeight:
    var l: Line = @[mark, Seg(text: "│", style: frame)]
    let abs = a.scrollY + k
    var used = 0
    if abs < rows.len:
      let dr = rows[abs]
      let cs = clusters(a.lines[dr.lineIndex])
      var before, caret, after = ""
      for i in dr.startCluster ..< min(dr.endCluster, cs.len):
        let c = if cs[i] == "\t": " " else: cs[i]
        let cw = clusterDisplayWidth(c)
        if used + cw > inner: break
        used += cw
        if focused and abs == curRow and i == a.selection.cursor.column: caret = c
        elif focused and abs == curRow and i > a.selection.cursor.column: after.add c
        else: before.add c
      if focused and abs == curRow and caret.len == 0 and used < inner:
        caret = " "
        used += 1
      l.add Seg(text: before)
      if caret.len > 0: l.add Seg(text: caret, style: TextStyle(reverse: true))
      l.add Seg(text: after)
    if empty and k == 0 and f.placeholder.len > 0:
      var ph = ""
      for c in clusters(f.placeholder):
        if used + clusterDisplayWidth(c) > inner: break
        ph.add c
        used += clusterDisplayWidth(c)
      l.add Seg(text: ph, style: PlaceholderStyle)
    l.add Seg(text: spaces(max(0, inner - used)))
    l.add Seg(text: "│", style: frame)
    result.add l

proc optionRow(mark, glyph, label: string; current, focused, selected: bool): Line =
  let st = if focused and current: TextStyle(bg: FocusBg, fg: "bright_white", bold: true)
           elif selected: TextStyle(bold: true)
           else: TextStyle()
  let g = if focused and current: "▶ " else: "  "
  @[gutter(mark & g), Seg(text: glyph & " " & label & " ", style: st)]

proc fieldRows(v: QuestionView; fi: int; focused: bool): seq[VRow] =
  let f = v.fields[fi]
  let xoff = frameOffset(f.frames)
  let base = VRow(field: fi, sub: -1, xoff: xoff)
  proc row(kind: RowKind; line: Line; sub = -1; textCol = 0): VRow =
    result = base
    result.kind = kind
    result.marker = line.len > 0 and line[0].text.startsWith("▶")
    result.line = if f.frames.len > 0: frameLine(line, f.frames) else: line
    result.sub = sub
    result.textCol = if textCol > 0: textCol + xoff else: 0
  case f.kind
  of fkInput, fkComment:
    let (top, bottom) = frameRows(f, max(1, f.input.width), focused)
    result.add row(vrFrame, top)
    result.add row(vrInputText, inputTextRow(f, focused), textCol = Gutter + 1)
    result.add row(vrFrame, bottom)
  of fkTextArea:
    let (top, bottom) = frameRows(f, max(1, f.area.width), focused)
    result.add row(vrFrame, top)
    for k, l in areaTextRows(f, focused):
      result.add row(vrAreaText, l, sub = k, textCol = Gutter + 1)
    result.add row(vrFrame, bottom)
  of fkCheckbox:
    let c = f.check
    let st = if focused: TextStyle(bg: FocusBg, fg: "bright_white", bold: true) else: TextStyle()
    var l: Line = @[gutter(if focused: "▶ " else: "  "),
                    Seg(text: (if c.value: "[x]" else: "[ ]") & " " & c.label & " ", style: st)]
    if f.required: l.add Seg(text: "*", style: TextStyle(fg: "bright_red"))
    result.add row(vrCheck, l)
  of fkMultiCheck:
    for k, c in f.checks:
      result.add row(vrOption, optionRow("", (if c.value: "[x]" else: "[ ]"), c.label,
                                         k == f.cursor, focused, c.value), sub = k)
  of fkRadios:
    for k, b in f.radios.buttons:
      result.add row(vrOption, optionRow("", (if b.selected: "(•)" else: "( )"), b.label,
                                         k == f.cursor, focused, b.selected), sub = k)
  of fkSelect:
    let s = f.select
    let w = max(4, s.width)
    let shownLabel = if s.selectedIndex >= 0 and s.selectedIndex < s.choices.len:
                       s.choices[s.selectedIndex].label
                     else: s.placeholder
    let face = padOrTruncate(shownLabel, w - 2) & (if f.open: " ▴" else: " ▾")
    let st = if focused: TextStyle(bg: FocusBg, fg: "bright_white", bold: true)
             else: TextStyle(bg: ButtonBg, fg: "white")
    result.add row(vrSelect, @[gutter(if focused and not f.open: "▶ " else: "  "),
                               Seg(text: "[ " & face & " ]", style: st)])
    if f.open:
      for k, c in s.choices:
        result.add row(vrOption, optionRow("", (if k == s.selectedIndex: "  ●" else: "   "),
                                           c.label, k == f.cursor, focused, k == s.selectedIndex),
                       sub = k)
  of fkButton, fkSendMessage:
    let st = if focused: TextStyle(bg: Accent, fg: "black", bold: true)
             else: TextStyle(bg: ButtonBg, fg: "bright_white", bold: true)
    var b = row(vrButton, @[gutter(if focused: "▶ " else: "  "), Seg(text: f.text, style: st)])
    b.col0 = xoff + Gutter
    b.col1 = b.col0 + displayWidth(f.text)
    result.add b
  of fkMedia:
    var l: Line = @[gutter(if focused: "▶ " else: "  ")]
    var col = xoff + Gutter
    var spans: seq[(int, int)] = @[]
    for k, a in f.actions:
      if k > 0:
        l.add Seg(text: "  ")
        col += 2
      let face = "[ " & $a & " ]"
      let active = a == maStop and f.playingPid > 0
      let st = if focused and k == f.cursor: TextStyle(bg: Accent, fg: "black", bold: true)
               elif active: TextStyle(bg: "#5c2b2b", fg: "bright_white", bold: true)
               else: TextStyle(bg: ButtonBg, fg: "bright_white", bold: true)
      l.add Seg(text: face, style: st)
      let w = displayWidth(face)
      spans.add (col, col + w)
      col += w
    if f.playingPid > 0:
      l.add Seg(text: "  ● playing", style: TextStyle(fg: "bright_green", bold: true))
    var r = row(vrMedia, l)
    r.spans = spans
    result.add r
  of fkLink, fkFiles: discard

proc hasOptionCursor(f: Field): bool =
  ## The focus marker sits on the option under the keyboard, not the label.
  f.kind in {fkRadios, fkMultiCheck} or (f.kind == fkSelect and f.open)

proc labelRow(v: QuestionView; fi: int; focused: bool): VRow =
  let f = v.fields[fi]
  let marker = focused and not f.hasOptionCursor and f.kind != fkSelect
  let line = @[
    gutter(if marker: "▶ " else: "  "),
    Seg(text: f.label, style: TextStyle(bold: true, fg: (if focused: Accent else: ""))),
    Seg(text: (if f.required: " *" else: ""), style: TextStyle(fg: "bright_red"))]
  VRow(kind: vrLabel, field: fi, sub: -1, marker: marker, xoff: frameOffset(f.frames),
       line: (if f.frames.len > 0: frameLine(line, f.frames) else: line))

proc hrefAt(l: Line; col: int): string =
  ## The file link drawn at cell `col` of `l`, else "".
  var c = 0
  for s in l:
    let w = displayWidth(s.text)
    if col >= c and col < c + w: return s.href
    c += w
  ""

proc virtualRows(v: QuestionView): seq[VRow] =
  ## Every row of the question's body, top to bottom.
  for p in v.parts:
    case p.kind
    of pkLine:
      var vr = VRow(kind: vrText, line: p.line, field: -1, sub: -1)
      for (si, fi) in p.links:
        if fi == v.focus and not v.shownHeld:
          # The focused link chip, in reverse colours.
          vr.line[si].style = TextStyle(bg: Accent, fg: "black", bold: true, underline: true)
          vr.marker = true
          vr.field = fi
      result.add vr
    of pkGraphic:
      let l = p.graphic.rowLine(p.grow)
      result.add VRow(kind: vrGraphic, line: (if p.frames.len > 0: frameLine(l, p.frames) else: l),
                      field: -1, sub: p.grow, graphic: p.graphic, xoff: frameOffset(p.frames))
    of pkLabel:
      result.add labelRow(v, p.field, p.field == v.focus and not v.shownHeld)
    of pkField:
      for r in fieldRows(v, p.field, p.field == v.focus and not v.shownHeld): result.add r

# ----------------------------------------------------------------------------
# Painting
# ----------------------------------------------------------------------------

proc fmtSecs(s: float): string = $int(s + 0.999)

proc clip(s: string; cells: int): string =
  ## `s` cut to `cells` display cells, with `…` when cut.
  if displayWidth(s) <= cells: return s
  if cells <= 0: return ""
  for ch in s.runes:
    if displayWidth(result & $ch) > cells - 1: break
    result.add $ch
  result.add "…"

proc clientHeaderLine(t: AskTui): Line =
  ## Row 0 of a client pane: which question it shows and how it is
  ## connected. Prev / Next and the way back to the list only when it was
  ## given several questions (`--among`); a pane locked to one never moves.
  var l: Line = @[]
  var col = 0
  proc add(text: string; st = TextStyle(bg: HeaderBg, fg: "white")) =
    l.add Seg(text: text, style: st)
    col += displayWidth(text)
  proc button(text: string; action: HitAction) =
    let x = col
    add(text, TextStyle(bg: HeaderBg, fg: "bright_white", bold: true))
    t.hits.add Hit(row: 0, col0: x, col1: col, action: action)
  add(" ")
  if t.lock.onStep != nil:
    # First, so that a narrow pane cuts the id and not the way on.
    button("☰ List q", haClose)
    add("   ")
    button("◀ Prev ^P", haPrev)
    add("  " & (if t.lock.position > 0: $t.lock.position else: "—") & "/" & $t.lock.total & "  ")
    button("Next ^N ▶", haNext)
    add("   ")
  add("◆ " & t.lock.id, TextStyle(bg: HeaderBg, fg: "bright_cyan", bold: true))
  if t.lock.headerNote.len > 0:
    add("   " & t.lock.headerNote, TextStyle(bg: HeaderBg, fg: "bright_yellow"))
  let q = t.shownQuestion
  if q != nil and q.files.len > 0:
    add("   ")
    let f0 = col
    add("[Files (" & $q.files.len & ")]",
        TextStyle(bg: (if t.filesOpen: "bright_black" else: HeaderBg), fg: "bright_cyan", bold: true))
    t.hits.add Hit(row: 0, col0: f0, col1: col, action: haFiles)
  if t.lock.onStep == nil: add("   q / ^Q close", TextStyle(bg: HeaderBg, fg: Muted))
  add(spaces(max(0, t.h.cols - col)))
  l

proc headerLine(t: AskTui): Line =
  if t.lock != nil: return t.clientHeaderLine
  let c = t.core
  var l: Line = @[]
  let base = TextStyle(bg: HeaderBg, fg: "white")
  var col = 0
  proc add(text: string; st = base) =
    l.add Seg(text: text, style: st)
    col += displayWidth(text)
  add(" ")
  add(t.url, TextStyle(bg: HeaderBg, fg: "bright_cyan", bold: true, underline: true))
  add("   ")
  let p0 = col
  add("◀ Prev", TextStyle(bg: HeaderBg, fg: "bright_white", bold: true))
  t.hits.add Hit(row: 0, col0: p0, col1: col, action: haPrev)
  if c.filter.active:
    # Within the filter's matches (FHA-REQ27): `<i>/<N> matching`.
    let ids = c.filterIds(c.filter)
    let i = if t.peek.len > 0: -1 else: ids.find(c.current)
    add("  " & (if i >= 0: $(i + 1) else: "—") & "/" & $ids.len & " matching  ",
        TextStyle(bg: HeaderBg, fg: (if ids.len == 0: "bright_red" else: "bright_magenta"), bold: true))
  else:
    add("  " & (if t.peek.len > 0: "—" else: $c.position) & "/" & $c.questions.len & "  ")
  let n0 = col
  add("Next ▶", TextStyle(bg: HeaderBg, fg: "bright_white", bold: true))
  t.hits.add Hit(row: 0, col0: n0, col1: col, action: haNext)
  add("   " & $c.pendingCount & " pending", TextStyle(bg: HeaderBg, fg: "bright_yellow"))
  if c.held.len > 0: add(" · " & $c.held.len & " sending", TextStyle(bg: HeaderBg, fg: "yellow"))
  if c.filter.active:
    add("   ")
    let x0 = col
    add("[ ⧩ " & clip(c.filter.query.strip, 32) & " × ^T ]",
        TextStyle(bg: HeaderBg, fg: "bright_magenta", bold: true))
    t.hits.add Hit(row: 0, col0: x0, col1: col, action: haClearFilter)
  let q = t.shownQuestion
  if q != nil and q.files.len > 0:
    add("   ")
    let f0 = col
    let v = t.views.getOrDefault(q.id)
    let focused = v != nil and v.focus >= 0 and v.focus < v.fields.len and
                  v.fields[v.focus].kind == fkFiles and not t.filesOpen
    add("[Files (" & $q.files.len & ")]",
        if focused: TextStyle(bg: Accent, fg: "black", bold: true)
        else: TextStyle(bg: (if t.filesOpen: "bright_black" else: HeaderBg), fg: "bright_cyan", bold: true))
    t.hits.add Hit(row: 0, col0: f0, col1: col, action: haFiles)
  add(spaces(max(0, t.h.cols - col)))
  l

proc priorityStyle(p: PriorityInfo): TextStyle =
  case p.effective
  of prUrgent: TextStyle(fg: "bright_white", bg: "#a3283a", bold: true)
  of prHigh: TextStyle(fg: "bright_yellow", bold: true)
  of prNormal: TextStyle(fg: Accent, bold: true)
  of prLow: TextStyle(fg: Muted)

const DismissButton = "[ Dismiss ^E ]"
const ErrorBg = "#a3283a"

proc showsError*(t: AskTui): bool =
  ## An error newer than the last one dismissed here (FHA-AREQ15).
  t.core.errorId > t.dismissedError

proc dismissError*(t: AskTui) =
  t.dismissedError = t.core.errorId
  t.paintedVersion = -1

proc errorLine(t: AskTui; row: int): Line =
  ## Row 2 while an error is shown, whatever question is on screen.
  let st = TextStyle(bg: ErrorBg, fg: "bright_white", bold: true)
  let w = t.h.cols
  let room = max(4, w - displayWidth(DismissButton) - 4)
  let text = clip(" ⚠ " & t.core.errorMessage, room)
  let pad = max(1, w - displayWidth(text) - displayWidth(DismissButton) - 1)
  let col = displayWidth(text) + pad
  t.hits.add Hit(row: row, col0: col, col1: col + displayWidth(DismissButton), action: haDismissError)
  @[Seg(text: text, style: st), Seg(text: spaces(pad), style: st),
    Seg(text: DismissButton, style: TextStyle(bg: ErrorBg, fg: "bright_yellow", bold: true, underline: true)),
    Seg(text: " ", style: st)]

proc hasOriginRow(q: Question): bool =
  ## Row 2 is drawn: something names the question's session, or it has tags.
  q != nil and (q.request.originLabel.len > 0 or q.request.tags.len > 0)

proc originLine*(t: AskTui; row = 2): Line =
  ## Row 2, the originating session (FHA-AREQ25): ` From ` then the
  ## canonical `originLabel` in bold bright cyan, the question's tags
  ## (FHA-REQ27) as ` · #<tag> …` in bold bright magenta, the short
  ## `ah_session_id` when the label does not already hold it, and
  ## `<type> · <id>` muted at the right. Narrow, the short id goes first,
  ## then `type · id`, then the tags are cut with `…`; the label itself is
  ## cut only when it alone is wider than the row. Without a label but with
  ## tags the row reads ` Tags #<tag> …`. Empty (no row at all) when there
  ## is no question or neither a label nor a tag. On the app's terminal
  ## the label and each tag are filter buttons (`row` is where they are).
  let q = t.shownQuestion
  if not q.hasOriginRow: return @[]
  let label = q.request.originLabel
  let tags = q.request.tags
  let w = t.h.cols
  let lead = if label.len > 0: " From " else: " Tags "
  let sid = shortSessionId(originField(q.request.ahSessionId))
  let short = if label.len > 0 and sid.len > 0 and sid notin label: " · " & sid else: ""
  let right = " " & q.qtype & " · " & q.id & " "
  var tagText = ""
  for i, tg in tags:
    if i > 0: tagText.add " "
    tagText.add "#" & tg
  let tagSep = if label.len > 0 and tags.len > 0: " · " else: ""
  let leadW = displayWidth(lead)
  let labelW = displayWidth(label)
  let tagsW = displayWidth(tagSep) + displayWidth(tagText)
  var shown = label
  var extra, tail = ""
  var tagsShown = tagText
  # The first of these that fits whole: everything, without the short id,
  # without `type · id`, the label and the tags alone; else the tags cut.
  var fits = false
  for (e, r) in [(short, right), ("", right), (short, ""), ("", "")]:
    if leadW + labelW + tagsW + displayWidth(e) + displayWidth(r) <= w:
      extra = e
      tail = r
      fits = true
      break
  if not fits:
    let room = w - leadW - labelW - displayWidth(tagSep)
    tagsShown = if room >= 2: clip(tagText, room) else: ""
  if leadW + labelW > w: shown = clip(label, max(1, w - leadW))
  result = @[Seg(text: lead, style: TextStyle(fg: Muted)),
             Seg(text: shown, style: TextStyle(fg: "bright_cyan", bold: true))]
  var col = leadW + displayWidth(shown)
  let clickable = t.lock == nil
  if clickable and shown.len > 0:
    t.hits.add Hit(row: row, col0: leadW, col1: col, action: haFilterSession)
  if tagsShown.len > 0:
    if tagSep.len > 0:
      result.add Seg(text: tagSep, style: TextStyle(fg: Muted))
      col += displayWidth(tagSep)
    # One segment per tag, so a click maps to the tag drawn there.
    var rest = tagsShown
    for i, tg in tags:
      if rest.len == 0: break
      let full = "#" & tg
      let piece = if rest.startsWith(full): full else: rest   # the cut one is the last
      let active = t.core.filter.active and t.core.filter.query.strip == tagFilter(tg)
      result.add Seg(text: piece, style: TextStyle(fg: "bright_magenta", bold: true, reverse: active))
      let pw = displayWidth(piece)
      if clickable: t.hits.add Hit(row: row, col0: col, col1: col + pw, action: haFilterTag, arg: i)
      col += pw
      rest = rest[piece.len .. ^1]
      if rest.startsWith(" "):
        result.add Seg(text: " ")
        col += 1
        rest = rest[1 .. ^1]
  if extra.len > 0:
    result.add Seg(text: extra, style: TextStyle(fg: "cyan"))
    col += displayWidth(extra)
  if tail.len > 0:
    result.add Seg(text: spaces(max(0, w - col - displayWidth(tail))))
    result.add Seg(text: tail, style: TextStyle(fg: Muted))

proc titleLine(t: AskTui): Line =
  let q = t.shownQuestion
  let w = t.h.cols
  if q == nil:
    return plainLine(repeat("─", w), TextStyle(fg: Muted))
  let p = t.core.priorityOf(q)
  let tag = p.tag
  # `type · id` moves to the origin row when there is one (FHA-AREQ25).
  let right = if q.hasOriginRow: ""
              else: " " & q.qtype & " · " & q.id & " "
  let tagW = if tag.len > 0: displayWidth(tag) + 1 else: 0
  let room = max(4, w - displayWidth(right) - 6 - tagW)
  let title = clip(q.title, max(4, room - (if p.boosted and p.boostReason.len > 0: min(room div 2, 24) else: 0)))
  var reason = ""
  if p.boosted and p.boostReason.len > 0:
    reason = clip(" ↑ " & p.boostReason, max(0, room - displayWidth(title)))
  let fill = max(1, w - 4 - tagW - displayWidth(title) - displayWidth(reason) - displayWidth(right) - 1)
  result = @[Seg(text: "── ", style: TextStyle(fg: Muted))]
  if tag.len > 0:
    result.add Seg(text: tag, style: priorityStyle(p))
    result.add Seg(text: " ")
  result.add Seg(text: title, style: TextStyle(bold: true, fg: "bright_white"))
  if reason.len > 0:
    result.add Seg(text: reason, style: TextStyle(fg: "yellow"))
  result.add [Seg(text: " " & repeat("─", fill), style: TextStyle(fg: Muted)),
              Seg(text: right, style: TextStyle(fg: Muted)),
              Seg(text: "─", style: TextStyle(fg: Muted))]

proc keyHelp(pairs: openArray[(string, string)]): Line =
  ## ` key what · key what …` with the keys bright and the words muted.
  result.add Seg(text: " ")
  for i, (k, what) in pairs:
    if i > 0: result.add Seg(text: " · ", style: TextStyle(fg: Muted))
    result.add Seg(text: k, style: TextStyle(fg: Accent, bold: true))
    if what.len > 0: result.add Seg(text: " " & what, style: TextStyle(fg: Muted))

proc focusedField(t: AskTui): Field =
  let v = t.currentView
  if v == nil or v.shownHeld or v.focus < 0 or v.focus >= v.fields.len: return nil
  v.fields[v.focus]

proc blockingChip(t: AskTui): string =
  ## "[ N blocking ▶ ^G ]" while the question on screen is not blocking and
  ## blocking ones wait unheld (FHA-AREQ20); "" otherwise and in a client
  ## pane, which shows one question only.
  if t.lock != nil: return ""
  let q = t.shownQuestion
  if q != nil and t.core.priorityOf(q).blocking: return ""
  let n = t.core.blockingWaiting.len
  if n == 0: "" else: "[ " & $n & " blocking ▶ ^G ]"

proc statusLine*(t: AskTui): Line =
  ## The status row above the key help: the latest message (a refusal, in
  ## red) or notice (in yellow), else blank, and at its right end the
  ## blocking chip when blocking questions wait. It never covers the key help.
  let msg = if t.message.len > 0: t.message
            elif t.mediaNote.len > 0: t.mediaNote
            else: t.core.notice
  if msg.len > 0:
    result = plainLine(" " & msg, TextStyle(fg: (if t.message.len > 0: "bright_red" else: "bright_yellow"),
                                            bold: t.message.len > 0))
  let chip = t.blockingChip
  if chip.len == 0: return
  let w = t.h.cols
  let used = lineWidth(result)
  let cw = displayWidth(chip)
  if used + cw + 2 > w: return               # a message that fills the row wins
  let col = w - cw - 1
  result.add Seg(text: spaces(col - used))
  result.add Seg(text: chip, style: TextStyle(fg: "bright_red", bold: true))
  t.hits.add Hit(row: t.h.rows - 2, col0: col, col1: col + cw, action: haBlocking)

proc goToBlocking*(t: AskTui) =
  ## Show the first blocking question waiting (the chip, `Ctrl+G`).
  let bw = t.core.blockingWaiting
  if bw.len == 0:
    t.message = "No blocking question is waiting."
    return
  discard t.core.select(bw[0])

proc closeWord(t: AskTui): string =
  ## What leaving a client pane is called: with several questions it is the
  ## way back to the list that opened it.
  if t.lock.onStep != nil: "back to list" else: "close"

proc helpLine(t: AskTui): Line =
  ## The key help, always on the last row.
  if t.filterPrompt.open:
    return keyHelp([("type", "a tag or session"), ("Enter", "filter"), ("Esc", "clear"),
                    ("^U", "erase"), ("^Q", "quit")])
  if t.goto.open:
    return keyHelp([("type", "any part of an id"), ("↑↓", "pick"), ("Enter", "go"), ("Esc", "cancel"),
                    ("^Q", "quit")])
  if t.filesOpen:
    return keyHelp([("[ ] ↑↓", "switch file"), ("PgUp/PgDn j/k", "scroll"), ("←→", "pan"),
                    ("Esc", "back"), ("^S", "send"), ("^Q", "quit")])
  let q = t.shownQuestion
  let v = t.currentView
  if t.peek.len > 0:
    var pairs = @[("Esc", "back"), ("^K", "find"), ("PgUp/PgDn ↑↓", "scroll")]
    if q != nil and q.files.len > 0: pairs.add ("^F", "files")
    pairs.add ("^Q", "quit")
    return keyHelp(pairs)
  if t.lock != nil and (v == nil or v.recorded):
    var pairs = @[("PgUp/PgDn ↑↓", "scroll")]
    if q != nil and q.files.len > 0: pairs.add ("^F", "files")
    if t.lock.onStep != nil: pairs.insert(("^P/^N", "prev/next"), 0)
    pairs.add ("q / ^Q", t.closeWord)
    return keyHelp(pairs)
  if v != nil and v.shownHeld:
    if t.lock != nil and t.lock.onStep != nil:
      return keyHelp([("u", "cancel send"), ("^P/^N", "prev/next"), ("q / ^Q", t.closeWord)])
    if t.lock != nil: return keyHelp([("u", "cancel send"), ("q / ^Q", t.closeWord)])
    return keyHelp([("u", "cancel send"), ("^P/^N", "prev/next"), ("^Q", "quit")])
  var pairs: seq[(string, string)] = @[]
  let f = t.focusedField
  if f != nil:
    case f.kind
    of fkInput: pairs.add [("type", "to edit"), ("Enter", "next"), ("Esc", "back")]
    of fkComment: pairs.add [("type", "a message"), ("Enter", "next"), ("Esc", "back")]
    of fkTextArea: pairs.add [("type", "to edit"), ("Enter", "new line"), ("Esc", "back")]
    of fkCheckbox: pairs.add [("Space", "toggle"), ("Enter", "next")]
    of fkRadios: pairs.add [("↑↓", "choose"), ("1-9/Space", "select")]
    of fkMultiCheck: pairs.add [("↑↓", "move"), ("1-9/Space", "toggle")]
    of fkLink: pairs.add ("Enter", "open file")
    of fkMedia: pairs.add [("←→", "choose"), ("Enter", "press")]
    of fkFiles: pairs.add ("Enter", "open files")
    of fkSelect:
      if f.open: pairs.add [("↑↓", "move"), ("Enter", "pick"), ("Esc", "close")]
      else: pairs.add [("Enter", "open"), ("←→", "change")]
    of fkButton: pairs.add ("Enter", "send answer")
    of fkSendMessage: pairs.add ("Enter", "send message")
  let among = t.lock != nil and t.lock.onStep != nil
  pairs.add [("Tab", "next"), ("^S", (if among: "send, go on" else: "send"))]
  if among: pairs.add ("^P/^N", "prev/next")
  if among: pairs.add ("^Q", t.closeWord)
  if v == nil or not v.blocking: pairs.add ("^O", "msg")
  if not among: pairs.add ("^Q", (if t.lock != nil: t.closeWord else: "quit"))
  if t.lock == nil: pairs.add ("^K", "find")
  if t.lock == nil: pairs.add ("^T", "filter")
  if q != nil and q.files.len > 0: pairs.add ("^F", "files")
  if t.lock == nil: pairs.add ("^P/^N", "prev/next")
  pairs.add ("PgUp/PgDn", "scroll")
  pairs.add ("M-1..4", "priority")     # last: dropped first on a narrow screen
  # Whole entries are dropped from the end until the line fits.
  while pairs.len > 1 and lineWidth(keyHelp(pairs)) > t.h.cols: discard pairs.pop()
  keyHelp(pairs)

# ----------------------------------------------------------------------------
# The referenced-files viewer
# ----------------------------------------------------------------------------

const
  MaxViewerLines = 200_000
  ListPaneMinCols = 100           ## the file list is shown beside the text from this width

proc sanitizeLine(s: string): string =
  ## A line of a referenced file made safe to draw: tabs to 4 spaces,
  ## control characters (ESC above all: no file may drive the terminal) to
  ## `·`, and bytes that are not UTF-8 to `?`.
  var src = s
  if src.len > 0 and src[^1] == '\r': src.setLen(src.len - 1)
  if validateUtf8(src) >= 0:
    var fixed = ""
    for c in src: fixed.add(if ord(c) >= 0x80: '?' else: c)
    src = fixed
  for ch in src.runes:
    let o = ord(ch)
    if o == 9: result.add "    "
    elif o < 0x20 or o == 0x7f or (o >= 0x80 and o < 0xa0): result.add "·"
    else: result.add $ch

proc fileLines(t: AskTui; q: Question; i: int): seq[string] =
  ## The lines of `q`'s `i`-th referenced file (read once per page load),
  ## or one line saying why it cannot be shown.
  let f = q.files[i]
  let key = q.id & ":" & $q.reloads & ":" & f.meta.src
  if t.fileCache.hasKey(key): return t.fileCache[key]
  if t.fileCache.len >= 16: t.fileCache.clear()   # files can be large; keep a few
  if f.path.len == 0:
    result = @["(unavailable: " & f.problem & ")"]
  else:
    # Resolved again now: the file must still be inside the question's
    # directory (a symlink may have been swapped in since the load).
    let v = resolveRefFile(q.qd.dir, f.meta)
    if v.path.len == 0:
      result = @["(unavailable: " & v.problem & ")"]
    else:
      try:
        var text = readFile(v.path)
        var lines = text.split('\n')
        if lines.len > 1 and lines[^1] == "": lines.setLen(lines.len - 1)
        if lines.len > MaxViewerLines: lines.setLen(MaxViewerLines)
        for l in lines: result.add sanitizeLine(l)
      except IOError, OSError:
        result = @["(cannot read: " & getCurrentExceptionMsg() & ")"]
  t.fileCache[key] = result

proc viewerHeight(t: AskTui): int = max(1, t.bodyHeight - 1)

proc showFile*(t: AskTui; i: int; range = (0, 0)) =
  ## Show the `i`-th referenced file of the current question, scrolled to
  ## `range` (else to its `lines`).
  let q = t.shownQuestion
  if q == nil or q.files.len == 0: return
  t.fileIdx = max(0, min(i, q.files.high))
  t.fileQid = q.id
  t.fileLeft = 0
  let m = q.files[t.fileIdx].meta
  t.fileRange = if range[0] > 0: range
                elif m.lineStart > 0: (m.lineStart, m.lineEnd)
                else: (0, 0)
  t.fileTop = if t.fileRange[0] > 0: max(0, t.fileRange[0] - 1 - max(1, t.viewerHeight div 4)) else: 0

proc openFiles*(t: AskTui) =
  let q = t.shownQuestion
  if q == nil or q.files.len == 0:
    t.message = "This question references no files."
    return
  t.filesOpen = true
  if t.fileQid != q.id or t.fileIdx > q.files.high: t.showFile(0)

proc closeFiles*(t: AskTui) = t.filesOpen = false

proc toggleFiles*(t: AskTui) =
  if t.filesOpen: t.closeFiles() else: t.openFiles()

proc stepFile(t: AskTui; delta: int) =
  let q = t.shownQuestion
  if q == nil or q.files.len == 0: return
  t.showFile((t.fileIdx + delta + q.files.len) mod q.files.len)

proc openRef*(t: AskTui; href: string) =
  ## Open `files/<name>[#L<a>-L<b>]` (a page's `a.ah-file-ref`) in the viewer.
  let q = t.shownQuestion
  if q == nil: return
  var path = href
  var range = (0, 0)
  let h = path.find('#')
  if h >= 0:
    let frag = path[h + 1 .. ^1]
    path = path[0 ..< h]
    if frag.startsWith("L"):
      let parts = frag[1 .. ^1].split('-')
      try:
        let a = parseInt(parts[0])
        let b = if parts.len > 1: parseInt(parts[1].strip(chars = {'L'}, trailing = false)) else: a
        if a > 0 and b >= a: range = (a, b)
      except ValueError: discard
  if path.startsWith("./"): path = path[2 .. ^1]
  if not path.startsWith("files/"): return
  let i = q.refFileIndex(path["files/".len .. ^1])
  if i < 0:
    t.message = path & " is not a referenced file of this question."
    return
  t.filesOpen = true
  t.showFile(i, range)

const CloseButton = "[ Close Esc ]"

proc viewerRows(t: AskTui; q: Question; w: int): seq[Line] =
  ## The body while the viewer is open: a switcher row, then the file's
  ## lines (with the file list beside them on a wide terminal).
  let f = q.files[t.fileIdx]
  let m = f.meta
  let lines = t.fileLines(q, t.fileIdx)
  let height = t.viewerHeight
  t.fileTop = max(0, min(t.fileTop, lines.len - height))
  var meta = "  " & $m.kind
  if m.origin.len > 0: meta.add " · " & m.origin
  if m.rev.len > 0: meta.add " @ " & m.rev
  if t.fileRange[0] > 0: meta.add " · lines " & $t.fileRange[0] & "–" & $t.fileRange[1]
  if m.truncated: meta.add " · truncated"
  let counter = $(t.fileIdx + 1) & "/" & $q.files.len
  # ` ◀ [ i/N ] ▶  [ Close Esc ]  label  meta` — ◀, ▶ and Close are buttons.
  let row = t.bodyTop
  t.hits.add Hit(row: row, col0: 0, col1: 2, action: haFilePrev)
  let nextCol = 2 + displayWidth("[ " & counter & " ] ")
  t.hits.add Hit(row: row, col0: nextCol, col1: nextCol + 2, action: haFileNext)
  let closeCol = nextCol + 3
  t.hits.add Hit(row: row, col0: closeCol, col1: closeCol + displayWidth(CloseButton),
                 action: haFileClose)
  result.add @[Seg(text: " ◀ [ ", style: TextStyle(fg: Accent, bold: true)),
               Seg(text: counter, style: TextStyle(bold: true)),
               Seg(text: " ] ▶ ", style: TextStyle(fg: Accent, bold: true)),
               Seg(text: CloseButton, style: TextStyle(bg: ButtonBg, fg: "bright_white", bold: true)),
               Seg(text: "  "),
               Seg(text: m.label, style: TextStyle(fg: "bright_white", bold: true, underline: true)),
               Seg(text: meta, style: TextStyle(fg: Muted))]
  let listW = if w >= ListPaneMinCols: min(34, w div 4) else: 0
  t.listCols = listW
  let numW = max(3, len($lines.len))
  t.listRows.setLen(0)
  for k in 0 ..< height:
    var row: Line = @[]
    if listW > 0:
      var cell = ""
      var st = TextStyle(fg: Muted)
      if k < q.files.len:
        let mark = if k == t.fileIdx: "▶ " else: "  "
        cell = mark & q.files[k].meta.label
        if k == t.fileIdx: st = TextStyle(fg: Accent, bold: true)
        elif q.files[k].path.len == 0: st = TextStyle(fg: Muted, dim: true)
        else: st = TextStyle()
        t.listRows.add (t.bodyTop + 1 + k, k)
      var cut = ""
      for ch in cell.runes:
        if displayWidth(cut & $ch) > listW - 1: break
        cut.add $ch
      row.add Seg(text: cut & spaces(max(0, listW - 1 - displayWidth(cut))), style: st)
      row.add Seg(text: "│", style: TextStyle(fg: Muted))
    let n = t.fileTop + k
    if n < lines.len:
      let text = lines[n]
      var shown = ""
      var skipped = 0
      for ch in text.runes:
        if skipped < t.fileLeft:
          inc skipped
          continue
        shown.add $ch
      var st = TextStyle()
      if m.kind == rkDiff:
        if text.startsWith("+++") or text.startsWith("---") or text.startsWith("diff ") or
           text.startsWith("index "): st = TextStyle(fg: Muted, bold: true)
        elif text.startsWith("@@"): st = TextStyle(fg: "bright_blue")
        elif text.startsWith("+"): st = TextStyle(fg: "bright_green")
        elif text.startsWith("-"): st = TextStyle(fg: "bright_red")
      let lineNo = n + 1
      let hl = t.fileRange[0] > 0 and lineNo >= t.fileRange[0] and lineNo <= t.fileRange[1]
      if hl: st.bg = "#4a4126"
      row.add Seg(text: align($lineNo, numW) & (if hl: "▌" else: "│"),
                  style: TextStyle(fg: (if hl: "bright_yellow" else: Muted), bg: st.bg))
      row.add Seg(text: (if shown.len > 0: shown else: " "), style: st)
    result.add row

# ----------------------------------------------------------------------------
# Scrolling the body
# ----------------------------------------------------------------------------

proc focusField(v: QuestionView; fi: int; reveal = true) =
  if fi < 0 or fi >= v.fields.len: return
  if v.focus >= 0 and v.focus < v.fields.len and v.focus != fi:
    v.fields[v.focus].open = false
  v.focus = fi
  if reveal: v.reveal = true


proc contentRows(total, scrollTop, avail: int): (int, bool, bool) =
  ## How many question rows fit at `scrollTop` in `avail` screen rows, and
  ## whether the "more above" / "more below" indicators take a row each.
  let above = scrollTop > 0
  var n = avail - (if above: 1 else: 0)
  let below = scrollTop + n < total
  if below: n -= 1
  (max(1, n), above, below)

proc maxScroll(total, avail: int): int =
  ## The scroll offset that shows the last row (with "more above" shown).
  if total <= avail: 0 else: total - avail + 1

proc fieldSpan(v: QuestionView; rows: seq[VRow]; fi: int): (int, int) =
  ## The rows [a, b) of field `fi`, its label included.
  var a = -1
  var b = -1
  for i, r in rows:
    if r.field == fi:
      if a < 0: a = i
      b = i + 1
  (a, b)

proc focusSpan(v: QuestionView; rows: seq[VRow]; room: int): (int, int) =
  ## The rows to keep in view for the focused field: all of it, or, when it
  ## is taller than the room, its current option or its text row.
  let (a, b) = fieldSpan(v, rows, v.focus)
  if a < 0 or b - a <= room: return (a, b)
  let f = v.fields[v.focus]
  for i in a ..< b:
    let r = rows[i]
    if (r.kind == vrOption and r.sub == f.cursor) or r.kind in {vrInputText, vrSelect}:
      return (i, i + 1)
    if r.kind == vrAreaText:
      return (i, min(b, i + f.area.viewportHeight))
  (a, min(b, a + room))

proc revealFocus(v: QuestionView; rows: seq[VRow]; avail: int) =
  ## Scroll so the focused field is in view with a row of margin on either
  ## side (when there is room for it).
  if v.focus < 0: return
  let total = rows.len
  let (n0, _, _) = contentRows(total, 1, avail)
  let margin = if n0 >= 8: 1 else: 0
  let (a, b) = focusSpan(v, rows, max(1, n0 - 2 * margin))
  if a < 0: return
  let top = max(0, a - margin)
  let bottom = min(total, b + margin)
  if top < v.scrollTop:
    v.scrollTop = top
  else:
    var guard = 0
    while guard < total:
      let (n, _, _) = contentRows(total, v.scrollTop, avail)
      if bottom <= v.scrollTop + n or v.scrollTop >= top: break
      inc v.scrollTop
      inc guard
  v.scrollTop = max(0, min(v.scrollTop, maxScroll(total, avail)))

proc bodyAvail(t: AskTui; v: QuestionView): int =
  max(1, t.bodyHeight - (if v.shownHeld: 1 else: 0))

proc markerRow(rows: seq[VRow]; fi: int): int =
  ## The row of field `fi` that carries the focus marker `▶` (-1: none).
  for i, r in rows:
    if r.field == fi and r.marker: return i
  -1

proc focusVisible(t: AskTui; v: QuestionView): bool =
  if v.focus >= 0 and v.focus < v.fields.len and v.fields[v.focus].kind == fkFiles:
    return true                    # on row 0, always on screen
  let rows = v.virtualRows
  let m = markerRow(rows, v.focus)
  let (n, _, _) = contentRows(rows.len, v.scrollTop, t.bodyAvail(v))
  m >= v.scrollTop and m < v.scrollTop + n

proc focusOnScreen(t: AskTui; v: QuestionView; fromBottom: bool) =
  ## After a scroll took the focused row off screen: focus the first (or,
  ## scrolling up, the last) field whose first row is on screen, a group on
  ## its first visible option.
  let rows = v.virtualRows
  let (n, _, _) = contentRows(rows.len, v.scrollTop, t.bodyAvail(v))
  let lo = v.scrollTop
  let hi = min(rows.len, v.scrollTop + n)
  var pick = -1
  for fi in v.stops:
    var first = -1
    for i, r in rows:
      if r.field == fi:
        first = i
        break
    if first >= lo and first < hi:
      pick = fi
      if not fromBottom: break
  if pick < 0: return
  v.focusField(pick, reveal = false)
  let f = v.fields[pick]
  if f.kind in {fkRadios, fkMultiCheck}:
    for i in lo ..< hi:
      if rows[i].field == pick and rows[i].kind == vrOption:
        f.cursor = rows[i].sub
        break

proc scrollBy(t: AskTui; delta: int; keepFocus: bool) =
  ## Scroll the body; with `keepFocus` a focused field that leaves the
  ## screen hands the focus to the nearest one still on it.
  let v = t.currentView
  if v == nil: return
  let rows = v.virtualRows
  let avail = t.bodyAvail(v)
  v.scrollTop = max(0, min(v.scrollTop + delta, maxScroll(rows.len, avail)))
  v.reveal = false
  if keepFocus and v.focus >= 0 and not v.shownHeld and not t.focusVisible(v):
    t.focusOnScreen(v, fromBottom = delta < 0)

# ----------------------------------------------------------------------------
# paint
# ----------------------------------------------------------------------------

proc syncMedia*(t: AskTui)

proc gotoLine(t: AskTui): Line =
  ## The status row while the prompt is open: `Find: <text>` and a caret,
  ## then the refusal in red, or how many questions match.
  let st = TextStyle(fg: Accent, bold: true)
  result = @[Seg(text: " Find: ", style: st),
             Seg(text: t.goto.text, style: TextStyle(fg: "bright_white", bold: true)),
             Seg(text: " ", style: TextStyle(reverse: true))]
  let f = t.goto.found
  if t.goto.error.len > 0:
    result.add Seg(text: "  " & t.goto.error, style: TextStyle(fg: "bright_red", bold: true))
  elif t.goto.searched.len > 0:
    let n = f.total
    let what = if f.exact: "  the whole id"
               elif n == 1: "  1 question"
               elif n == 0: "  no question matches yet"
               elif t.goto.ids == 0: "  " & $n & " questions · Enter: only these"
               else: "  " & $n & " questions"
    result.add Seg(text: what, style: TextStyle(fg: Muted))
  elif t.goto.text.len > 0 and idQuery(t.goto.text).query.len < GotoLiveChars:
    result.add Seg(text: "  (Enter to look it up)", style: TextStyle(fg: Muted))
  elif t.goto.text.len == 0:
    result.add Seg(text: "  part of an id, a #tag, a session or words of the title", style: TextStyle(fg: Muted))

proc filterLine(t: AskTui): Line =
  ## The status row while the filter prompt is open (FHA-REQ27):
  ## `Filter tag/session: <text>` and a caret, then how many pending
  ## questions it matches as typed (`0 matching` in red).
  let st = TextStyle(fg: "bright_magenta", bold: true)
  result = @[Seg(text: " Filter tag/session: ", style: st),
             Seg(text: t.filterPrompt.text, style: TextStyle(fg: "bright_white", bold: true)),
             Seg(text: " ", style: TextStyle(reverse: true))]
  let f = parseFilter(t.filterPrompt.text)
  if f.active:
    let n = t.core.filterIds(f).len
    result.add Seg(text: "  " & $n & " matching",
                   style: TextStyle(fg: (if n == 0: "bright_red" else: Muted), bold: n == 0))
  else:
    result.add Seg(text: "  (empty: all questions)", style: TextStyle(fg: Muted))

proc gotoRows(t: AskTui; room: int): seq[(Line, int)] =
  ## The match rows above the prompt, each with its match's index (-1: the
  ## "… more" row): `▶` and a highlight on the picked one, its id, status,
  ## origin and title; at most `room` rows.
  let f = t.goto.found
  if not t.goto.open or t.goto.searched.len == 0 or f.matches.len == 0 or room <= 0: return
  let w = t.h.cols
  let more = f.total - f.matches.len
  var shown = min(f.matches.len, min(GotoListMax, room))
  if shown < f.matches.len or more > 0:
    shown = min(shown, max(1, room - 1))
  # Keep the picked one on screen.
  let first = max(0, min(t.goto.sel - shown + 1, f.matches.len - shown))
  for i in first ..< first + shown:
    let m = f.matches[i]
    let picked = i == t.goto.sel
    let bg = if picked: FocusBg else: ""
    var l: Line = @[Seg(text: (if picked: " ▶ " else: "   "), style: TextStyle(fg: Accent, bold: true, bg: bg)),
                    Seg(text: m.id, style: TextStyle(fg: "bright_white", bold: picked, bg: bg)),
                    Seg(text: "  " & m.status, style: TextStyle(fg: (case m.status
                                                                      of "pending", "held": "bright_green"
                                                                      of "answered": "green"
                                                                      else: "yellow"), bg: bg))]
    if m.originLabel.len > 0:
      l.add Seg(text: "  From " & m.originLabel, style: TextStyle(fg: "cyan", bg: bg))
    l.add Seg(text: "  " & m.title, style: TextStyle(fg: (if picked: "bright_white" else: "white"), bg: bg))
    let used = lineWidth(l)
    if used < w and picked: l.add Seg(text: spaces(w - used), style: TextStyle(bg: bg))
    result.add (l, i)
  let rest = f.matches.len - (first + shown) + more
  if rest > 0 and result.len < room:
    result.add (plainLine("   … " & $rest & " more: type more", TextStyle(fg: Muted)), -1)

proc paint*(t: AskTui) =
  ## Rebuild the tree for the current state and flush it through the
  ## harness (compositor diff → driver bytes).
  t.syncMedia()
  t.forgetGone()
  let r = t.h.renderer
  let w = t.h.cols
  let root = r.createElement("div")
  t.hits.setLen(0)
  r.appendChild(root, rowNode(r, t.headerLine, w))
  r.appendChild(root, rowNode(r, t.titleLine, w))
  var top = 2
  # The originating session (FHA-AREQ25) and the tags (FHA-REQ27) on row 2
  # when the question has either.
  let origin = t.originLine(top)
  if origin.len > 0:
    r.appendChild(root, rowNode(r, origin, w))
    inc top
  # No Undo banner (a held send shows on its own question); an error the
  # operator has not dismissed takes the next row, whatever question is shown.
  if t.showsError:
    r.appendChild(root, rowNode(r, t.errorLine(top), w))
    inc top
  let lk = t.recordLock
  if lk != nil and lk.banner.len > 0:
    r.appendChild(root, rowNode(r, lk.banner, w))
    inc top
  t.bodyTop = top
  t.bodyHeight = max(1, t.h.rows - top - 2)   # the status row and the key help below
  # The Go to prompt's matches take rows above the prompt (FHA-AREQ26).
  let gotoList = t.gotoRows(max(0, t.bodyHeight - 3))
  t.bodyHeight = max(1, t.bodyHeight - gotoList.len)
  t.shown.setLen(0)
  t.listRows.setLen(0)
  var slices: seq[GraphicSlice] = @[]
  let v = t.currentView
  var used = 0
  let cq = t.shownQuestion
  if t.filesOpen and (cq == nil or cq.files.len == 0):
    t.filesOpen = false
  elif t.filesOpen and cq.id != t.fileQid:
    t.showFile(0)                  # another question: its first file
  if t.filesOpen:
    for l in t.viewerRows(cq, w):
      if used >= t.bodyHeight: break
      r.appendChild(root, rowNode(r, l, w))
      inc used
  elif v == nil and lk != nil:
    for l in lk.lead:
      if used >= t.bodyHeight: break
      r.appendChild(root, rowNode(r, l, w))
      inc used
  elif v == nil:
    let lines = @[plainLine(""), plainLine("  No pending questions.", TextStyle(bold: true)),
                  plainLine(""),
                  plainLine("  New ones appear here as they are written to " & t.stateDir & "/queue/",
                            TextStyle(fg: Muted)),
                  plainLine("  The same queue is served at " & t.url, TextStyle(fg: Muted))]
    for l in lines:
      if used >= t.bodyHeight: break
      r.appendChild(root, rowNode(r, l, w))
      inc used
  else:
    if v.shownHeld and not v.recorded and used < t.bodyHeight:
      let lead = " This answer is being sent in " & fmtSecs(t.core.remaining(v.q.id)) & " s — "
      const cancel = "[ Cancel send: u ]"
      let line = @[Seg(text: lead, style: TextStyle(fg: "bright_yellow", bold: true)),
                   Seg(text: cancel, style: TextStyle(bg: BannerBg, fg: "bright_yellow", bold: true,
                                                      underline: true))]
      let col = displayWidth(lead)
      t.hits.add Hit(row: top + used, col0: col, col1: col + displayWidth(cancel),
                     action: haCancelSend)
      r.appendChild(root, rowNode(r, line, w))
      inc used
    let avail = t.bodyHeight - used
    let rows = v.virtualRows
    v.totalRows = rows.len
    if v.reveal:
      v.revealFocus(rows, avail)
      v.reveal = false
    v.scrollTop = max(0, min(v.scrollTop, maxScroll(rows.len, avail)))
    let (n, above, below) = contentRows(rows.len, v.scrollTop, avail)
    # The pictures on screen: Kitty images uploaded before the cells that
    # show them, pixel overlays collected for after the paint.
    for i in v.scrollTop ..< min(rows.len, v.scrollTop + n):
      let g = rows[i].graphic
      if rows[i].kind != vrGraphic or g == nil: continue
      if t.gfx.tier in {gtKittyPlaceholder, gtKittyDirect}:
        for k, id in g.imageIds:
          if id notin t.kittySent:
            t.h.driver.writeRaw(g.uploads[k])
            t.kittySent.incl id
    if above:
      let hint = VRow(kind: vrMoreAbove, field: -1, sub: -1,
                      line: plainLine("  ↑ " & $v.scrollTop & " more above (PgUp)", TextStyle(fg: Muted)))
      t.shown.add (top + used, hint)
      r.appendChild(root, rowNode(r, hint.line, w))
      inc used
    for i in v.scrollTop ..< min(rows.len, v.scrollTop + n):
      t.shown.add (top + used, rows[i])
      if rows[i].kind == vrGraphic and rows[i].graphic != nil:
        if slices.len > 0 and slices[^1].g == rows[i].graphic and
           slices[^1].first + slices[^1].n == rows[i].sub and
           slices[^1].screenRow + slices[^1].n == top + used:
          inc slices[^1].n
        else:
          slices.add GraphicSlice(g: rows[i].graphic, first: rows[i].sub, n: 1, screenRow: top + used)
      r.appendChild(root, rowNode(r, rows[i].line, w))
      inc used
    if below:
      let rest = rows.len - (v.scrollTop + n)
      let hint = VRow(kind: vrMoreBelow, field: -1, sub: -1,
                      line: plainLine("  ↓ " & $rest & " more below (PgDn)", TextStyle(fg: Muted)))
      t.shown.add (top + used, hint)
      r.appendChild(root, rowNode(r, hint.line, w))
      inc used
  while used < t.bodyHeight:
    r.appendChild(root, rowNode(r, @[], w))
    inc used
  for i, (l, m) in gotoList:
    if m >= 0: t.hits.add Hit(row: top + used + i, col0: 0, col1: w, action: haGotoMatch, arg: m)
    r.appendChild(root, rowNode(r, l, w))
  r.appendChild(root, rowNode(r, (if t.filterPrompt.open: t.filterLine
                                  elif t.goto.open: t.gotoLine else: t.statusLine), w))
  r.appendChild(root, rowNode(r, t.helpLine, w))
  # Pixel tiers draw over blank cells: when what is on screen moved, the
  # cells are all written again (erasing the old pictures) and the visible
  # slices drawn over them.
  var overlay = ""
  if t.gfx.tier.isPixelOverlay:
    let key = sliceKey(slices) & "|" & $w & "x" & $t.h.rows
    if key != t.overlayKey:
      if t.gfx.tier == gtKittyDirect:
        for id in t.kittyPlaced: overlay.add kittyDeletePlacements(id, t.gfx.tmux)
        t.kittyPlaced.setLen(0)
        for sl in slices:
          for id in sl.g.imageIds:
            if id notin t.kittyPlaced: t.kittyPlaced.add id
      elif t.overlayKey.len > 0:
        compositor.resize(t.h.compositor, w, t.h.rows)
      overlay.add overlayBytes(t.gfx, slices)
      t.overlayKey = key
  t.h.mountTree(root)
  if overlay.len > 0:
    t.h.driver.writeRaw(overlay)
    t.lastOverlay = overlay
  t.paintedVersion = t.core.version

proc resizeTo*(t: AskTui; cols, rows: int): string =
  ## Adopt a new terminal size (a resize event, or tmux sending SIGWINCH
  ## when it creates the window, often with the same size). Returns the
  ## bytes to write before the next paint: a screen clear. The compositor
  ## is reset after the harness's own resize paint, because that paint's
  ## bytes are never written; without the reset the next `paint` would diff
  ## against a frame that is not on the screen and skip its unchanged rows,
  ## leaving them blank. Views rebuild at the new width from their widgets'
  ## state.
  t.h.resize(cols, rows)
  t.h.clearBytesEmitted()
  compositor.resize(t.h.compositor, cols, rows)
  t.paintedVersion = -1
  t.overlayKey = ""
  "\x1b[2J"

proc switchGraphics*(t: AskTui; gfx: GraphicsConfig): string =
  ## Adopt another graphics configuration (tmux's clients changed): views
  ## rebuild, and the bytes returned clear the screen, pictures included, so
  ## the next paint draws everything again.
  t.setGraphics(gfx)
  t.h.clearBytesEmitted()
  compositor.resize(t.h.compositor, t.h.cols, t.h.rows)
  "\x1b[2J"

proc needsPaint*(t: AskTui): bool =
  t.paintedVersion != t.core.version or t.core.held.len > 0

# ----------------------------------------------------------------------------
# Introspection (tests, diagnostics)
# ----------------------------------------------------------------------------

proc screenRows*(t: AskTui): seq[ScreenRow] =
  ## What each body row showed at the last paint.
  let v = t.currentView
  for (row, vr) in t.shown:
    var sr = ScreenRow(row: row, kind: vr.kind, field: vr.field, sub: vr.sub)
    if v != nil and vr.field >= 0 and vr.field < v.fields.len: sr.fieldKind = v.fields[vr.field].kind
    result.add sr

proc pictures*(t: AskTui): seq[PageGraphic] =
  ## The pictures of the current question's page, in order (graphics mode).
  let v = t.currentView
  if v == nil: return
  for p in v.parts:
    if p.kind == pkGraphic and (result.len == 0 or result[^1] != p.graphic): result.add p.graphic

proc focusedKind*(t: AskTui): Option[FieldKind] =
  let f = t.focusedField
  if f != nil: some(f.kind) else: none(FieldKind)

proc focusedLabel*(t: AskTui): string =
  let f = t.focusedField
  if f != nil: f.label else: ""

proc focusedOption*(t: AskTui): int =
  ## The option under the keyboard in the focused radio group, multi-select
  ## or open select (-1 otherwise).
  let f = t.focusedField
  if f != nil and f.kind in {fkRadios, fkMultiCheck, fkSelect}: f.cursor else: -1

proc scrollTop*(t: AskTui): int =
  let v = t.currentView
  if v != nil: v.scrollTop else: 0

proc setScrollTop*(t: AskTui; top: int) =
  ## Scroll the body to `top` (clamped at the next paint).
  let v = t.currentView
  if v != nil:
    v.scrollTop = max(0, top)
    v.reveal = false

proc fieldValue*(t: AskTui; label: string): string =
  ## The current value of the field labelled `label` as text: an input's or
  ## textarea's text, "true"/"false" for a checkbox, the selected label of a
  ## radio group (by its name) or a select, the checked labels of a
  ## multi-select joined by ",".
  let v = t.currentView
  if v == nil: return ""
  for f in v.fields:
    if f.label != label and not (f.kind == fkCheckbox and f.check.label == label): continue
    case f.kind
    of fkInput, fkComment: return f.input.value
    of fkTextArea: return f.area.text
    of fkCheckbox: return $f.check.value
    of fkRadios:
      let i = f.radios.selectedIndex
      return (if i >= 0: f.radios.buttons[i].label else: "")
    of fkSelect:
      let i = f.select.selectedIndex
      return (if i >= 0: f.select.choices[i].label else: "")
    of fkMultiCheck:
      var sel: seq[string] = @[]
      for c in f.checks:
        if c.value: sel.add c.label
      return sel.join(",")
    of fkButton, fkSendMessage: return f.text
    of fkMedia: return (if f.playingPid > 0: "playing" else: "stopped")
    of fkLink: return f.href
    of fkFiles: return ""
  ""

proc caretCol*(t: AskTui): int =
  ## The screen column of the drawn caret on the focused input's text row
  ## (-1 when none is drawn).
  let f = t.focusedField
  if f == nil or f.kind notin {fkInput, fkComment, fkTextArea}: return -1
  let v = t.currentView
  for (row, vr) in t.shown:
    if vr.kind notin {vrInputText, vrAreaText} or vr.field != v.focus: continue
    var col = 0
    for s in vr.line:
      if s.style.reverse: return col
      col += displayWidth(s.text)
  -1

# ----------------------------------------------------------------------------
# Actions
# ----------------------------------------------------------------------------

proc submitCurrent*(t: AskTui; submitter = -1): SubmitResult =
  ## Collect the current question's values and hold them (Undo Send).
  let lk = t.recordLock
  if lk != nil and lk.readOnly:
    t.message = lk.readOnlyWhy
    return SubmitResult(status: ssBadValues, message: lk.readOnlyWhy)
  let v = t.currentView
  if v == nil: return SubmitResult(status: ssUnknownQuestion, message: "no question")
  if v.shownHeld:
    t.message = "This answer is already being sent; press u to cancel it."
    return SubmitResult(status: ssAlreadyHeld)
  if not v.q.portable:
    t.message = "Answer this question in the browser: " & t.url & "q/" & v.q.id & "/"
    return SubmitResult(status: ssBadValues)
  var sub = submitter
  if sub < 0:
    let buttons = v.submits
    var named = 0
    for b in buttons:
      if b.name.len > 0: inc named
    if v.focus >= 0:
      let f = v.fields[v.focus]
      if f.kind == fkButton and f.controls.len > 0: sub = f.controls[0]
    if sub < 0 and named > 1:
      t.message = "Choose one of the buttons (Tab to it, then Enter)."
      return SubmitResult(status: ssBadValues)
    if sub < 0 and buttons.len > 0: sub = buttons[0].index
  let values = v.q.form.collectValues(v.formState, sub)
  result = t.core.submit(v.q.id, values, v.comment, sfTui)
  case result.status
  of ssMissingRequired:
    t.message = "Required: " & result.missing.join(", ")
    # Focus the first missing field.
    for fi in v.stops:
      let f = v.fields[fi]
      let names = [f.label, f.label & " *", (if f.kind == fkCheckbox: f.check.label else: "")]
      var hit = false
      for n in names:
        if n.len > 0 and n in result.missing: hit = true
      if hit:
        v.focusField(fi)
        break
  of ssHeld, ssCommitted:
    t.message = ""
    t.kept.del v.q.id
    t.views.del v.q.id      # rebuilt read-only while held, fresh after
  else:
    t.message = result.message

proc moveFocus(t: AskTui; delta: int; entering = 0) =
  ## Move to the previous / next field in Tab order (wrapping). `entering`
  ## places the option cursor of a group: 1 its first option, -1 its last,
  ## 0 its selected option.
  let v = t.currentView
  if v == nil or v.stops.len == 0 or v.shownHeld: return
  var k = v.stops.find(v.focus)
  if k < 0: k = 0
  else: k = (k + delta + v.stops.len) mod v.stops.len
  let fi = v.stops[k]
  v.focusField(fi)
  let f = v.fields[fi]
  case f.kind
  of fkRadios:
    let n = f.radios.buttons.len
    f.cursor = if entering > 0: 0 elif entering < 0: n - 1 else: max(0, f.radios.selectedIndex)
  of fkMultiCheck:
    let n = f.checks.len
    if entering > 0: f.cursor = 0
    elif entering < 0: f.cursor = n - 1
  else: discard

proc undoAction(t: AskTui; current: bool) =
  let q = t.shownQuestion
  let target = if current and q != nil and t.core.isHeld(q.id): q.id else: ""
  if current and target.len == 0: return
  let h = t.core.undo(target)
  if h.isSome:
    t.views.del h.get.id
    t.message = ""

proc keyName(ev: TerminalEvent): string = ev.key.key.toLowerAscii

proc isKey(ev: TerminalEvent; name: string; mods: set[Modifier] = {}): bool =
  ## `ev` is the key `name` (case-insensitive) with exactly `mods` among
  ## Ctrl/Alt (Shift is ignored for letters).
  if ev.kind != ekKey: return false
  let k = ev.keyName
  let want = name.toLowerAscii
  let m = ev.key.modifiers * {modCtrl, modAlt}
  if k == want and m == mods: return true
  # Drivers that spell control chords as "ctrl+x".
  if mods == {modCtrl} and k == "ctrl+" & want: return true
  if mods == {modAlt} and k == "alt+" & want: return true
  false

proc isEnter(ev: TerminalEvent): bool = ev.isKey("enter") or ev.isKey("return")
proc isSpace(ev: TerminalEvent): bool = ev.isKey(" ") or ev.isKey("space")
proc isBackTab(ev: TerminalEvent): bool =
  ## Shift+Tab: the PosixDriver's "shift+tab", a "backtab", or Tab with Shift.
  ev.kind == ekKey and (ev.keyName in ["shift+tab", "backtab"] or
                        (ev.keyName == "tab" and modShift in ev.key.modifiers))
proc isTab(ev: TerminalEvent): bool =
  ev.kind == ekKey and ev.keyName == "tab" and modShift notin ev.key.modifiers and
    ev.key.modifiers * {modCtrl, modAlt} == {}

const PriorityKeys = [("1", "urgent"), ("2", "high"), ("3", "normal"), ("4", "low")]

proc priorityLevel(ev: TerminalEvent; mods: set[Modifier]): string =
  ## The level a digit key `1`..`4` (with exactly `mods`) names, else "".
  for (k, level) in PriorityKeys:
    if ev.isKey(k, mods): return level
  ""

proc textFocused(t: AskTui): bool =
  ## A digit typed now belongs to a text field (not to the priority keys).
  if t.filesOpen: return false
  let f = t.focusedField
  f != nil and f.kind in {fkInput, fkTextArea, fkComment}

proc setPriority*(t: AskTui; level: string): PriorityResult =
  ## Set the priority of the session of the question on screen; it stays
  ## on screen.
  let lk = t.recordLock
  if lk != nil and lk.readOnly:
    t.message = lk.readOnlyWhy
    return PriorityResult(status: psUnknownQuestion, message: lk.readOnlyWhy)
  let q = t.shownQuestion
  if q == nil: return PriorityResult(status: psUnknownQuestion, message: "no question")
  result = t.core.setSessionPriority(q.id, level, sfTui)
  if result.status != psOk: t.message = result.message

# ----------------------------------------------------------------------------
# Go to (FHA-AREQ26)
# ----------------------------------------------------------------------------

const MaxGotoText = 512

proc leavePeek*(t: AskTui) =
  ## Back from a question Go to showed read-only to the current one.
  if t.peek.len == 0: return
  t.views.del t.peek
  if t.filesOpen and t.fileQid == t.peek: t.filesOpen = false
  t.peek = ""
  t.peekQ = nil
  t.peekLock = nil
  t.peekRecord = nil
  t.paintedVersion = -1

proc showPeek(t: AskTui; id: sink string): bool =
  ## Show `id`, which is not pending, read-only: its state's banner, the
  ## recorded answer and its page (`record_card`). False when it is not
  ## a question in any state.
  ##
  ## `id` is a `sink`: a resize passes `t.peek`, which `leavePeek` clears,
  ## so the proc keeps its own copy.
  let l = lookupQuestion(t.core.store, id, t.core)
  if l.status in {lsNotFound, lsPending}: return false
  let rec = l.recordJson(t.core.store, t.core)
  let rv = recordView(rec, t.h.cols, hasPage = l.question != nil)
  t.leavePeek()
  t.views.del id
  t.peek = id
  t.peekQ = l.question
  t.peekRecord = rec
  t.peekLock = ClientLock(id: id, banner: rv.banner, lead: rv.lead, readOnly: true,
                          readOnlyWhy: rv.why, values: rv.values)
  t.paintedVersion = -1
  true

proc closeGoto*(t: AskTui) =
  t.goto = GotoPrompt()
  t.paintedVersion = -1

proc openGoto*(t: AskTui) =
  ## `Ctrl+K` / `/`: the empty Go to prompt.
  t.goto = GotoPrompt(open: true)
  t.paintedVersion = -1

proc gotoJump*(t: AskTui; id: sink string): bool =
  ## Show question `id` and close the prompt: a pending one becomes the
  ## current question (the one it replaces onto the visit history), any
  ## other is shown read-only. Nothing else moves.
  ##
  ## `id` is a `sink`: callers pass an id out of `t.goto.found`, which
  ## `closeGoto` frees, so the proc must own its copy.
  t.closeGoto()
  if t.core.find(id) != nil:
    t.leavePeek()
    if id != t.core.current: discard t.core.select(id)
    return true
  if t.showPeek(id): return true
  t.message = "No question " & id & "."
  false

proc gotoSearch(t: AskTui) =
  ## The matches of what is typed now (FHA-REQ28): the questions whose id
  ## holds it, then the pending ones it filters by tag, session or title.
  let f = parseFilter(t.goto.text)
  var found = if f.hasPrefixTerm and not idQuery(t.goto.text).fromUrl: ResolveResult(raw: t.goto.text)
              else: resolveQuestionId(t.core.store, t.goto.text, t.core, addr t.gotoCache)
  t.goto.ids = found.matches.len
  t.goto.filtered = 0
  if f.active and not found.exact:
    var byId = initHashSet[string]()
    for m in found.matches: byId.incl m.id
    for id in t.core.filterIds(f):
      inc t.goto.filtered
      if id in byId: continue
      inc found.total
      if found.matches.len >= MaxResolveMatches: continue
      let q = t.core.find(id)
      found.matches.add ResolveMatch(id: id, status: (if t.core.isHeld(id): "held" else: "pending"),
        title: q.title, originLabel: q.request.originLabel)
  t.goto.found = found
  t.goto.searched = t.goto.text
  t.goto.sel = 0

proc gotoTyped(t: AskTui) =
  ## The text changed: the matches follow it from `GotoLiveChars` characters.
  t.goto.error = ""
  t.paintedVersion = -1
  if idQuery(t.goto.text).query.len >= GotoLiveChars or parseFilter(t.goto.text).hasPrefixTerm:
    t.gotoSearch()
  else:
    t.goto.found = ResolveResult()
    t.goto.searched = ""
    t.goto.ids = 0
    t.goto.filtered = 0
    t.goto.sel = 0

proc applyFilter*(t: AskTui; query: sink string)

proc gotoPick(t: AskTui; i: int) =
  ## Go to the `i`th match; one the text filtered sets the filter too.
  let i = max(0, min(i, t.goto.found.matches.high))
  let id = t.goto.found.matches[i].id
  if i >= t.goto.ids and t.goto.filtered > 1:
    let query = t.goto.text
    t.closeGoto()
    t.applyFilter(query)
  discard t.gotoJump(id)

proc gotoSubmit*(t: AskTui) =
  ## Enter on the prompt: one match (or a whole id) goes there; several go
  ## to the highlighted one once they are listed (listed first when they
  ## were not); none is said on the prompt and nothing moves. A question the
  ## text found by tag, session or title (not by id) also makes the text the
  ## terminal's filter, so Prev / Next then walk what it found.
  let text = t.goto.text
  if text.strip.len == 0:
    t.closeGoto()
    return
  t.paintedVersion = -1
  let listed = t.goto.searched == text and t.goto.found.matches.len > 1
  if t.goto.searched != text: t.gotoSearch()
  let f = t.goto.found
  if f.matches.len == 0:
    t.goto.error = "No question matches: " & text.strip
    return
  if f.exact or f.matches.len == 1 or listed or t.goto.ids == 0:
    t.gotoPick(if listed: t.goto.sel else: 0)
  else:
    t.goto.error = ""

proc gotoKey(t: AskTui; ev: TerminalEvent) =
  ## A key while the prompt is open: it takes every key but Ctrl+Q / Ctrl+C.
  let n = t.goto.found.matches.len
  t.paintedVersion = -1
  if ev.isKey("escape") or ev.isKey("k", {modCtrl}):
    t.closeGoto()
  elif ev.isEnter:
    t.gotoSubmit()
  elif ev.isKey("down") or ev.isTab:
    if n > 0: t.goto.sel = (t.goto.sel + 1) mod n
  elif ev.isKey("up") or ev.isBackTab:
    if n > 0: t.goto.sel = (t.goto.sel + n - 1) mod n
  elif ev.isKey("backspace"):
    var s = t.goto.text
    while s.len > 0 and (ord(s[^1]) and 0xC0) == 0x80: s.setLen(s.len - 1)
    if s.len > 0: s.setLen(s.len - 1)
    t.goto.text = s
    t.gotoTyped()
  elif ev.isKey("u", {modCtrl}):
    t.goto.text = ""
    t.gotoTyped()
  elif ev.kind == ekKey and ev.key.modifiers * {modCtrl, modAlt} == {} and
       not int(ev.key.rune).isForbidden and t.goto.text.len < MaxGotoText:
    t.goto.text.add $Rune(int32(ev.key.rune))
    t.gotoTyped()

proc applyFilter*(t: AskTui; query: sink string) =
  ## Set (and activate) the terminal's filter, or clear it when `query` has
  ## no terms (FHA-REQ27, spec §6 Filter). A question shown read-only by Go
  ## to gives way first: the filter scopes the pending ones.
  ##
  ## `query` is a `sink`: Enter passes the prompt's own text, and the prompt
  ## is closed before the text is parsed, so the proc keeps its own copy.
  t.filterPrompt = FilterPrompt()
  t.paintedVersion = -1
  # Whatever set it (a click, the prompt, a caller), the filter the terminal
  # keeps, shows in its chip and repeats in "0 matches" holds no control or
  # format character.
  let query = safeText(query, control = "")
  let f = parseFilter(query)
  if not f.active:
    let had = t.core.filter.active
    discard t.core.setFilter("")
    if had: t.message = "Filter cleared: Prev / Next walk every question."
    return
  t.leavePeek()
  let n = t.core.setFilter(query)
  if n == 0:
    t.message = "0 matches for “" & query.strip & "” — ^T then Esc clears the filter."

proc toggleFilter(t: AskTui; query: string) =
  ## A click on a tag or the session label: its filter, or none when it is
  ## the filter already.
  if t.core.filter.active and t.core.filter.query.strip == query: t.applyFilter("")
  else: t.applyFilter(query)

proc openFilter*(t: AskTui) =
  ## `Ctrl+T`: the prompt, holding the filter set now (to edit).
  t.filterPrompt = FilterPrompt(open: true, text: t.core.filter.query.strip)
  t.paintedVersion = -1

proc filterKey(t: AskTui; ev: TerminalEvent) =
  ## A key while the filter prompt is open: it takes every key but Ctrl+Q /
  ## Ctrl+C.
  t.paintedVersion = -1
  if ev.isKey("escape"):
    t.applyFilter("")
  elif ev.isEnter:
    t.applyFilter(t.filterPrompt.text)
  elif ev.isKey("t", {modCtrl}):
    t.filterPrompt = FilterPrompt()          # closed, the filter as it was
  elif ev.isKey("backspace"):
    var s = t.filterPrompt.text
    while s.len > 0 and (ord(s[^1]) and 0xC0) == 0x80: s.setLen(s.len - 1)
    if s.len > 0: s.setLen(s.len - 1)
    t.filterPrompt.text = s
  elif ev.isKey("u", {modCtrl}):
    t.filterPrompt.text = ""
  elif ev.kind == ekKey and ev.key.modifiers * {modCtrl, modAlt} == {} and
       not int(ev.key.rune).isForbidden and
       t.filterPrompt.text.len + ($Rune(int32(ev.key.rune))).len <= MaxFilterBytes:
    t.filterPrompt.text.add $Rune(int32(ev.key.rune))

proc doHit(t: AskTui; a: HitAction; arg = 0) =
  case a
  of haClose: t.quitRequested = true
  of haPrev, haNext:
    if t.lock != nil and t.lock.onStep != nil:
      t.lock.onStep(if a == haPrev: -1 else: 1)
    elif a == haNext:
      t.leavePeek()
      t.core.next()
    elif t.peek.len > 0: t.leavePeek() else: t.core.prev()
  of haGotoMatch:
    if arg >= 0 and arg < t.goto.found.matches.len: t.gotoPick(arg)
  of haCancelSend: t.undoAction(true)
  of haDismissError: t.dismissError()
  of haFiles: t.toggleFiles()
  of haFilePrev: t.stepFile(-1)
  of haFileNext: t.stepFile(1)
  of haFileClose: t.closeFiles()
  of haFilterTag:
    let q = t.shownQuestion
    if q != nil and arg >= 0 and arg < q.request.tags.len: t.toggleFilter(tagFilter(q.request.tags[arg]))
  of haFilterSession:
    let q = t.shownQuestion
    if q != nil: t.toggleFilter(sessionFilter(q.request.sessionKey))
  of haClearFilter: t.applyFilter("")
  of haBlocking:
    t.leavePeek()
    t.goToBlocking()

proc sendMessage*(t: AskTui): CommentResult =
  ## Send the comment field as a message to the asker, without answering:
  ## the question stays pending and the rest of the form is untouched.
  let lk = t.recordLock
  if lk != nil and lk.readOnly:
    t.message = lk.readOnlyWhy
    return CommentResult(message: lk.readOnlyWhy)
  let v = t.currentView
  if v == nil: return CommentResult(message: "no question")
  if v.blocking:
    # `^O` does nothing on a blocking native question (FHA-AREQ20).
    t.message = "A blocking native question takes no messages — answer it (^S)."
    return CommentResult(message: BlockingNoMessages)
  let cfi = v.commentField
  if cfi < 0: return CommentResult(message: "no comment field")
  let cf = v.fields[cfi]
  let text = cf.fieldText
  if text.strip.len == 0:
    t.message = "Type a message in the comment field first."
    if not v.shownHeld: v.focusField(cfi)
    return CommentResult(message: "empty")
  result = t.core.comment(v.q.id, text, sfTui)
  if result.ok:
    if cf.kind == fkTextArea: cf.area.setText("")
    else: cf.input.setValue("")
    t.message = ""
  else:
    t.message = result.message

proc viewerKey(t: AskTui; ev: TerminalEvent): bool =
  ## Keys of the open viewer; false for keys it leaves to the app.
  let q = t.shownQuestion
  if q == nil or q.files.len == 0:
    t.filesOpen = false
    return false
  let page = max(1, t.viewerHeight - 2)
  let rune = if ev.kind == ekKey and ev.key.kind == kkChar: ev.key.rune else: 0'u32
  if ev.isKey("escape") or ev.isKey("f", {modCtrl}): t.closeFiles()
  elif ev.isKey("]") or ev.isKey("down") or ev.isTab: t.stepFile(1)
  elif ev.isKey("[") or ev.isKey("up") or ev.isBackTab: t.stepFile(-1)
  elif ev.isKey("pagedown") or ev.isKey("pgdn") or ev.isSpace: t.fileTop += page
  elif ev.isKey("pageup") or ev.isKey("pgup"): t.fileTop = max(0, t.fileTop - page)
  elif ev.isKey("j"): t.fileTop += 1
  elif ev.isKey("k"): t.fileTop = max(0, t.fileTop - 1)
  elif ev.isKey("end") or rune == uint32('G'.ord): t.fileTop = high(int) div 2
  elif ev.isKey("home") or rune == uint32('g'.ord): t.fileTop = 0
  elif ev.isKey("right"): t.fileLeft += 8
  elif ev.isKey("left"): t.fileLeft = max(0, t.fileLeft - 8)
  else: return false
  true

proc forward(f: Field; node: TerminalNode; ev: TerminalEvent) =
  var e = ev
  e.targetId = node.id
  e.currentTargetId = node.id
  fireEventWith(node, "keydown", e)

proc selectChoose(f: Field; idx: int) =
  let s = f.select
  if idx < 0 or idx >= s.choices.len or s.choices[idx].disabled: return
  s.selectedIndex = idx
  s.renderTree()

proc escapeText(t: AskTui; v: QuestionView) =
  ## `Esc` in a text field: back to the nearest choice before it (the radio
  ## group an "Other" field follows), else the previous field.
  let k = v.stops.find(v.focus)
  if k < 0: return
  var i = k - 1
  while i >= 0:
    let f = v.fields[v.stops[i]]
    if f.kind in {fkRadios, fkMultiCheck, fkCheckbox, fkSelect}:
      v.focusField(v.stops[i])
      if f.kind in {fkRadios}: f.cursor = max(0, f.radios.selectedIndex)
      return
    dec i
  t.moveFocus(-1)

proc otherTextField(v: QuestionView; group: string): int =
  ## The field that is `group`'s Other text (`data-ah-other-for`), or -1.
  for i, f in v.fields:
    if f.kind in {fkInput, fkTextArea} and f.controls.len > 0 and
       v.q.form.controls[f.controls[0]].otherFor == group: return i
  -1

proc pickedOther(t: AskTui; v: QuestionView; f: Field) =
  ## After a pick in a radio group, or checking a checkbox: Other
  ## (`__other__`) takes the focus to its text field, where typing goes
  ## (spec §4.4, §6.2).
  var ci = -1
  if f.kind == fkRadios:
    let k = f.radios.selectedIndex
    if k >= 0 and k < f.controls.len: ci = f.controls[k]
  elif f.kind == fkCheckbox and f.check.value and f.controls.len > 0:
    ci = f.controls[0]
  if ci < 0: return
  let c = v.q.form.controls[ci]
  if c.value != OtherValue: return
  let fi = v.otherTextField(c.name)
  if fi >= 0: v.focusField(fi)

proc typedOther(v: QuestionView; f: Field) =
  ## Typing into an Other text field picks its group's `__other__`: a radio
  ## unselects every other option of the group; a checkbox (a multi-choice
  ## group) is checked beside the others.
  if f.controls.len == 0: return
  let group = v.q.form.controls[f.controls[0]].otherFor
  if group.len == 0: return
  for g in v.fields:
    if g.kind == fkCheckbox and g.controls.len > 0:
      let c = v.q.form.controls[g.controls[0]]
      if c.name == group and c.value == OtherValue:
        if not g.check.value: g.check.toggle()
        return
    if g.kind != fkRadios: continue
    for k, ci in g.controls:
      let c = v.q.form.controls[ci]
      if c.name == group and c.value == OtherValue:
        if g.radios.selectedIndex != k:
          g.radios.selectIndex(k)
          g.cursor = k
        return

proc chooseOption(f: Field; k: int): bool =
  ## Digit `k + 1` on a choice group: select (radio) or toggle (multi-select)
  ## option `k`. False when there is no such option.
  case f.kind
  of fkRadios:
    if k >= f.radios.buttons.len: return false
    f.cursor = k
    f.radios.selectIndex(k)
  of fkMultiCheck:
    if k >= f.checks.len: return false
    f.cursor = k
    f.checks[k].toggle()
  of fkSelect:
    if k >= f.select.choices.len: return false
    f.cursor = k
    f.selectChoose(k)
    f.open = false
  else: return false
  true

proc optionDigit(ev: TerminalEvent): int =
  ## `1`..`9` without Ctrl / Alt as the option index 0..8, else -1.
  if ev.kind != ekKey or ev.key.modifiers * {modCtrl, modAlt} != {}: return -1
  let k = ev.keyName
  if k.len == 1 and k[0] in {'1'..'9'}: ord(k[0]) - ord('1') else: -1

# ----------------------------------------------------------------------------
# Media (FHA-AREQ24): one player per terminal, stopped by its exact pid
# ----------------------------------------------------------------------------

proc markPlaying(t: AskTui; pid: int) =
  ## Every built view's media field for the playing file shows `pid`.
  for v in t.views.values:
    for f in v.fields:
      if f.kind == fkMedia:
        f.playingPid = if pid > 0 and v.q.id == t.playing.qid and f.mediaPath == t.playing.path: pid else: 0

proc stopMedia*(t: AskTui): bool =
  ## Stop the player this terminal started (that process only). False when
  ## nothing was playing.
  let p = t.playing
  if p.pid <= 0: return false
  t.playing = ActivePlayback()
  t.markPlaying(0)
  case p.kind
  of mkAudio:
    if t.caps.audio != nil: result = t.caps.audio.stop(p.pid)
  of mkVideo:
    if t.caps.video != nil: result = t.caps.video.stop(p.pid)
  t.paintedVersion = -1

proc syncMedia*(t: AskTui) =
  ## Before a paint: a player whose question is no longer shown is stopped;
  ## one that ended by itself is forgotten.
  let p = t.playing
  if p.pid <= 0: return
  let cq = t.shownQuestion
  if cq == nil or cq.id != p.qid:
    discard t.stopMedia()
    t.mediaNote = "Stopped playback (another question)"
    return
  let alive = case p.kind
              of mkAudio: t.caps.audio != nil and t.caps.audio.running(p.pid)
              of mkVideo: t.caps.video != nil and t.caps.video.running(p.pid)
  if not alive:
    t.playing = ActivePlayback()
    t.markPlaying(0)
    t.mediaNote = "Finished playing"

proc shutdownMedia*(t: AskTui) =
  ## Teardown: stop this terminal's player and every one the add-ons started.
  discard t.stopMedia()
  if t.caps.audio != nil and t.caps.audio.teardown != nil: t.caps.audio.teardown()
  if t.caps.video != nil and t.caps.video.teardown != nil: t.caps.video.teardown()

proc mediaAct*(t: AskTui; f: Field; a: MediaAction) =
  let q = t.shownQuestion
  if q == nil: return
  t.message = ""
  case a
  of maPlay:
    if f.mediaPath.len == 0:
      t.mediaNote = "Nothing to play: " & f.media.src
      return
    discard t.stopMedia()
    let pb = if f.media.kind == mkAudio: t.caps.audio.play(f.mediaPath)
             else: t.caps.video.play(f.mediaPath)
    if pb.pid <= 0:
      t.mediaNote = "Cannot play " & f.media.label & ": " & pb.error
      return
    t.playing = ActivePlayback(kind: f.media.kind, pid: pb.pid, qid: q.id, path: f.mediaPath)
    t.markPlaying(pb.pid)
    t.mediaNote = "Playing " & f.media.label
  of maStop:
    t.mediaNote = if t.stopMedia(): "Stopped " & f.media.label else: "Nothing is playing"
  of maOpen:
    if f.mediaPath.len == 0 or t.caps.audio == nil or t.caps.audio.open == nil:
      t.mediaNote = "Nothing to open: " & f.media.src
      return
    let pb = t.caps.audio.open(f.mediaPath)
    t.mediaNote = if pb.pid > 0: "Opened " & f.media.label else: "Cannot open: " & pb.error
  of maWebUi:
    t.mediaNote = "Open it in the browser: " & t.url & "q/" & q.id & "/"
  t.paintedVersion = -1

proc mediaActionsOf*(t: AskTui): seq[(string, seq[MediaAction])] =
  ## The current view's media fields: (label, buttons) (tests, diagnostics).
  let v = t.currentView
  if v == nil: return
  for f in v.fields:
    if f.kind == fkMedia: result.add (f.label, f.actions)

proc pressMedia*(t: AskTui; label: string; a: MediaAction): bool =
  ## Press `a` on the current view's media field named `label` (tests and
  ## scripted use; the keys and the pointer reach the same action).
  let v = t.currentView
  if v == nil: return false
  for f in v.fields:
    if f.kind == fkMedia and f.label == label and a in f.actions:
      t.mediaAct(f, a)
      return true
  false

proc fieldKey(t: AskTui; v: QuestionView; ev: TerminalEvent) =
  ## A key for the focused field.
  let f = v.fields[v.focus]
  let up = ev.isKey("up")
  let down = ev.isKey("down")
  if ev.isKey("escape") and f.kind in {fkInput, fkTextArea, fkComment}:
    t.escapeText(v)
    v.reveal = true
    return
  case f.kind
  of fkLink:
    if ev.isEnter or ev.isSpace: t.openRef(f.href)
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
  of fkFiles:
    if ev.isEnter or ev.isSpace: t.openFiles()
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
  of fkMedia:
    if ev.isKey("right"): f.cursor = min(f.actions.high, f.cursor + 1)
    elif ev.isKey("left"): f.cursor = max(0, f.cursor - 1)
    elif ev.isEnter or ev.isSpace: t.mediaAct(f, f.actions[max(0, min(f.cursor, f.actions.high))])
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
  of fkButton:
    if ev.isEnter or ev.isSpace: discard t.submitCurrent(if f.controls.len > 0: f.controls[0] else: -1)
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
  of fkSendMessage:
    if ev.isEnter or ev.isSpace: discard t.sendMessage()
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
  of fkInput, fkComment:
    if ev.isEnter or up or down:
      t.moveFocus(if up: -1 else: 1, entering = (if up: -1 else: 1))
    else:
      let before = f.input.value
      f.forward(f.input.node, ev)
      if f.input.value != before: v.typedOther(f)
      v.reveal = true
  of fkTextArea:
    let before = f.area.text
    f.forward(f.area.node, ev)
    if f.area.text != before: v.typedOther(f)
    v.reveal = true
  of fkCheckbox:
    if ev.isSpace:
      f.check.toggle()
      t.pickedOther(v, f)
    elif ev.isEnter: t.moveFocus(1, entering = 1)
    elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
    v.reveal = true
  of fkRadios, fkMultiCheck:
    let n = if f.kind == fkRadios: f.radios.buttons.len else: f.checks.len
    if down and f.cursor < n - 1: inc f.cursor
    elif up and f.cursor > 0: dec f.cursor
    elif down: t.moveFocus(1, entering = 1)
    elif up: t.moveFocus(-1, entering = -1)
    elif ev.isSpace or (ev.isEnter and f.kind == fkRadios):
      if f.kind == fkRadios:
        f.radios.selectIndex(f.cursor)
        t.pickedOther(v, f)
      else: f.checks[f.cursor].toggle()
    elif ev.isEnter: t.moveFocus(1, entering = 1)
    v.reveal = true
  of fkSelect:
    let n = f.select.choices.len
    if f.open:
      if down: f.cursor = min(n - 1, f.cursor + 1)
      elif up: f.cursor = max(0, f.cursor - 1)
      elif ev.isEnter or ev.isSpace:
        f.selectChoose(f.cursor)
        f.open = false
      elif ev.isKey("escape"): f.open = false
    else:
      if ev.isEnter or ev.isSpace:
        f.open = true
        f.cursor = max(0, f.select.selectedIndex)
      elif ev.isKey("right") and n > 0: f.selectChoose(min(n - 1, f.select.selectedIndex + 1))
      elif ev.isKey("left") and n > 0: f.selectChoose(max(0, f.select.selectedIndex - 1))
      elif up or down: t.moveFocus(if down: 1 else: -1, entering = (if down: 1 else: -1))
    v.reveal = true

proc clickClusterIndex(cs: seq[string]; first, last, target: int): int =
  ## The cluster of `cs[first ..< last]` whose cells cover cell `target`
  ## (counted from `first`); a click right of the text lands after it.
  var pos = 0
  for i in first ..< min(last, cs.len):
    let w = clusterDisplayWidth(cs[i])
    if target < pos + w: return i
    pos += w
  min(last, cs.len)

proc clickBody(t: AskTui; v: QuestionView; vr: VRow; col: int) =
  case vr.kind
  of vrMoreAbove:
    t.scrollBy(-max(1, t.bodyHeight - 2), keepFocus = true)
    return
  of vrMoreBelow:
    t.scrollBy(max(1, t.bodyHeight - 2), keepFocus = true)
    return
  of vrText:
    # A file link chip opens that file — on its own cells only.
    let href = hrefAt(vr.line, col)
    if href.len > 0: t.openRef(href)
    return
  of vrGraphic:
    # A file link drawn in a picture opens that file.
    if vr.graphic != nil:
      let pc = col - vr.xoff
      for rf in vr.graphic.refs:
        if vr.sub in rf.row ..< rf.row + rf.rows and pc >= rf.col0 and pc < rf.col1:
          t.openRef(rf.href)
          return
    return
  of vrMedia:
    # Listening is not answering: the buttons work on a held or read-only
    # page too, each pressed on its face only.
    if vr.field < 0: return
    let mf = v.fields[vr.field]
    for k, (c0, c1) in vr.spans:
      if col >= c0 and col < c1:
        mf.cursor = k
        t.mediaAct(mf, mf.actions[k])
        return
    return
  else: discard
  if v.shownHeld or vr.field < 0: return
  # The card's border left of the control is not the control.
  if col < vr.xoff: return
  let f = v.fields[vr.field]
  # The row is on screen: focusing it must not scroll under the pointer.
  v.focusField(vr.field, reveal = false)
  case vr.kind
  of vrInputText:
    let cs = clusters(f.input.value)
    let cell = max(0, col - vr.textCol)
    f.input.moveCursor(clickClusterIndex(cs, 0, cs.len, f.hscroll + cell))
  of vrAreaText:
    let a = f.area
    let rows = a.allDisplayRows
    let abs = a.scrollY + vr.sub
    if abs < rows.len:
      let dr = rows[abs]
      let cs = clusters(a.lines[dr.lineIndex])
      let cell = max(0, col - vr.textCol)
      a.moveCursorTo(Caret(line: dr.lineIndex,
                           column: clickClusterIndex(cs, dr.startCluster, dr.endCluster, cell)))
    else:
      a.moveCursorTo(Caret(line: a.lines.high, column: clusters(a.lines[^1]).len))
  of vrCheck:
    f.check.toggle()
    t.pickedOther(v, f)
  of vrOption:
    f.cursor = vr.sub
    case f.kind
    of fkRadios:
      f.radios.selectIndex(vr.sub)
      t.pickedOther(v, f)
    of fkMultiCheck: f.checks[vr.sub].toggle()
    of fkSelect:
      f.selectChoose(vr.sub)
      f.open = false
    else: discard
  of vrSelect:
    f.open = not f.open
    if f.open: f.cursor = max(0, f.select.selectedIndex)
  of vrButton:
    # Pressed on its face only; beside it the click just focuses it.
    if col < vr.col0 or col >= vr.col1: return
    if f.kind == fkButton: discard t.submitCurrent(if f.controls.len > 0: f.controls[0] else: -1)
    else: discard t.sendMessage()
  of vrLabel:
    if f.kind == fkMultiCheck: f.cursor = max(0, f.cursor)
  else: discard

proc handleEvent*(t: AskTui; ev: TerminalEvent) =
  ## One input event from the driver (or a test).
  t.message = if ev.kind in {ekKey, ekMouseDown}: "" else: t.message
  case ev.kind
  of ekKey:
    let altLevel = ev.priorityLevel({modAlt})
    let digitLevel = ev.priorityLevel({})
    if ev.isKey("q", {modCtrl}) or ev.isKey("c", {modCtrl}):
      t.quitRequested = true
    elif t.filterPrompt.open:
      t.filterKey(ev)
    elif t.goto.open:
      t.gotoKey(ev)
    elif ev.isKey("t", {modCtrl}) and t.lock != nil:
      t.message = "This pane shows " & t.lock.id & " only; the filter is in the questions app."
    elif ev.isKey("t", {modCtrl}):
      t.openFilter()
    elif ev.isKey("k", {modCtrl}) and t.lock != nil:
      # With several questions the list that opened the pane is where to
      # search. In a text field the key is the shell's "delete to the end".
      if t.lock.onStep != nil and t.textFocused: t.message = "Ctrl+Q goes back to the list."
      elif t.lock.onStep != nil: t.quitRequested = true
      else: t.message = "This pane shows " & t.lock.id & " only; Go to is in the questions app."
    elif t.lock == nil and (ev.isKey("k", {modCtrl}) or ev.isKey("/") and not t.textFocused):
      t.openGoto()
    elif t.peek.len > 0 and (ev.isKey("escape") or ev.isKey("p", {modCtrl}) or ev.isKey("left", {modAlt})):
      t.leavePeek()
    elif t.peek.len > 0 and (ev.isKey("n", {modCtrl}) or ev.isKey("right", {modAlt})):
      t.leavePeek()
      t.core.next()
    elif t.lock != nil and ev.isKey("q") and not t.textFocused:
      # A client pane closes on `q` too, outside a text field.
      t.quitRequested = true
    elif t.lock != nil and (ev.isKey("p", {modCtrl}) or ev.isKey("n", {modCtrl}) or
                            ev.isKey("left", {modAlt}) or ev.isKey("right", {modAlt})):
      if t.lock.onStep != nil:
        t.lock.onStep(if ev.isKey("n", {modCtrl}) or ev.isKey("right", {modAlt}): 1 else: -1)
      else: t.message = "This pane shows " & t.lock.id & " only; Prev / Next are in the questions app."
    elif ev.isKey("e", {modCtrl}):
      t.dismissError()
    elif altLevel.len > 0:
      discard t.setPriority(altLevel)
    elif not t.filesOpen and ev.optionDigit >= 0 and t.focusedField != nil and
         t.focusedField.kind in {fkRadios, fkMultiCheck} or
         (not t.filesOpen and ev.optionDigit >= 0 and t.focusedField != nil and
          t.focusedField.kind == fkSelect and t.focusedField.open):
      # 1..9 on a choice group pick its option (priority stays on M-1..4).
      let v = t.currentView
      let ff = t.focusedField
      if not ff.chooseOption(ev.optionDigit):
        t.message = "No option " & $(ev.optionDigit + 1) & " here."
      else: t.pickedOther(v, ff)
      v.reveal = true
    elif digitLevel.len > 0 and not t.textFocused:
      discard t.setPriority(digitLevel)
    elif t.filesOpen and t.viewerKey(ev):
      discard
    elif ev.isKey("f", {modCtrl}):
      t.toggleFiles()
    elif ev.isKey("g", {modCtrl}) and t.lock == nil:
      t.leavePeek()
      t.goToBlocking()
    elif ev.isKey("o", {modCtrl}):
      discard t.sendMessage()
    elif ev.isKey("p", {modCtrl}) or ev.isKey("left", {modAlt}):
      t.core.prev()
    elif ev.isKey("n", {modCtrl}) or ev.isKey("right", {modAlt}):
      t.core.next()
    elif ev.isKey("s", {modCtrl}):
      discard t.submitCurrent()
    elif ev.isKey("z", {modCtrl}):
      t.undoAction(false)
    elif ev.isBackTab:
      t.moveFocus(-1)
    elif ev.isTab:
      t.moveFocus(1)
    elif ev.isKey("pagedown") or ev.isKey("pgdn"):
      t.scrollBy(max(1, t.bodyHeight - 2), keepFocus = true)
    elif ev.isKey("pageup") or ev.isKey("pgup"):
      t.scrollBy(-max(1, t.bodyHeight - 2), keepFocus = true)
    else:
      let v = t.currentView
      if v == nil: return
      if v.shownHeld:
        if ev.isKey("u") or ev.isKey("escape"): t.undoAction(true)
        elif ev.isKey("down"): t.scrollBy(1, keepFocus = false)
        elif ev.isKey("up"): t.scrollBy(-1, keepFocus = false)
        return
      if v.focus < 0 or v.focus >= v.fields.len: return
      t.fieldKey(v, ev)
  of ekMouseDown:
    if ev.mouse.button != mbLeft: return
    let row = ev.mouse.row
    let col = ev.mouse.col
    for hit in t.hits:
      if hit.row == row and col >= hit.col0 and col < hit.col1:
        t.doHit(hit.action, hit.arg)
        return
    if t.filesOpen:
      if t.listCols > 0 and col < t.listCols:
        for (r, i) in t.listRows:
          if r == row: t.showFile(i)
      return
    let v = t.currentView
    if v == nil: return
    for (r, vr) in t.shown:
      if r == row:
        t.clickBody(v, vr, col)
        return
  of ekScroll:
    let delta = case ev.mouse.button
                of mbWheelDown: WheelStep
                of mbWheelUp: -WheelStep
                else: 0
    if delta == 0: return
    if t.filesOpen:
      t.fileTop = max(0, t.fileTop + delta)
    else:
      # The wheel moves the view only; the next key brings the focus back.
      t.scrollBy(delta, keepFocus = false)
  of ekResize:
    t.pendingOutput.add t.resizeTo(ev.resize.cols, ev.resize.rows)
    if t.peek.len > 0: discard t.showPeek(t.peek)   # the banner and card to the new width
  of ekPaste:
    if t.filterPrompt.open:
      # Pasted text the way it would be typed: no control or format
      # character (a pasted session key must not carry CSI or a bidi
      # override to the terminal), at most MaxFilterBytes.
      for ch in safeText(ev.paste.text, control = "").runes:
        if t.filterPrompt.text.len + ($ch).len > MaxFilterBytes: break
        t.filterPrompt.text.add $ch
      t.paintedVersion = -1
    elif t.goto.open:
      for ch in safeText(ev.paste.text, control = "").runes:
        if t.goto.text.len < MaxGotoText: t.goto.text.add $ch
      t.gotoTyped()
  else: discard

proc keyEvent*(name: string; mods: set[Modifier] = {}): TerminalEvent =
  ## A key event as the driver produces it (for tests and scripted use).
  let lower = name.toLowerAscii
  var kind = kkChar
  var rune = 0'u32
  if lower in ["enter", "return", "escape", "tab", "backspace", "delete", "space", "shift+tab"]:
    kind = kkNamed
    if lower == "space": rune = uint32(' '.ord)
  elif lower in ["up", "down", "left", "right", "home", "end", "pageup", "pagedown"]:
    kind = kkNavigation
  elif name.runeLen == 1:
    rune = uint32(name.runeAt(0).int32)
  newKeyTerminalEvent("keydown", newKeyEvent(name, rune, mods, kind))

proc typeText*(t: AskTui; text: string) =
  for ch in text.runes:
    t.handleEvent(keyEvent($ch))

proc screenText*(t: AskTui): seq[string] =
  ## The screen as plain text, one string per row (tests, diagnostics).
  let buf = t.h.screenBuffer
  for r in 0 ..< t.h.rows:
    var s = ""
    for c in 0 ..< t.h.cols:
      let cell = buf.rows[r].cells[c]
      if cell.width == 0: continue
      s.add $cell.rune & cell.extra
    result.add s.strip(leading = false)
