## fasthtml/ask/tui.nim — the terminal surface of FastHTML Ask.
##
## Draws the shared `AskCore` into an isonim-tui `TerminalTestHarness`
## (its renderer, compositor and focus manager; the harness is the
## renderer bundle, used headless in tests and behind the PosixDriver in
## the app):
##
## ```
## row 0      the URL, ◀ Prev  n/N  Next ▶, the pending count
## row 1      the question's title rule
## row 2      the Undo Send banner, while answers are held
## body       the question laid out by `fasthtml/layout`, scrolled
## last row   the latest notice, else the key help
## ```
##
## Text blocks become rows of styled text nodes; each form control becomes
## an isonim-tui widget (`Input`, `TextArea`, `Checkbox`, `RadioSet`,
## `Select`, `Button`). A question's widgets are kept while the app runs,
## so going to another question and back keeps what was typed; Undo
## rebuilds them from the restored draft.

import std/[strutils, tables, options, sets]
from std/unicode import runes, `$`, runeLen, runeAt
import ../../renderer, ../../events
import ../../testing/harness
from ../../compositor import nil
import ../../widgets/[input, textarea, checkbox, radio_set, radio_button, select, button, borders]
import ../../text/width
import ../forms, ../layout, ../portable
import ./core, ./question

type
  FieldKind = enum
    fkInput, fkTextArea, fkCheckbox, fkRadios, fkSelect, fkMultiCheck, fkButton, fkComment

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

  ItemKind = enum ikLine, ikLabel, ikField

  Item = object
    kind: ItemKind
    line: Line
    field: int                   ## index into QuestionView.fields
    sub: int                     ## which checkbox of a multi-select
    height: int

  Focusable = object
    node: TerminalNode
    field: int

  QuestionView = ref object
    q: Question
    width: int
    items: seq[Item]
    starts: seq[int]             ## first virtual row of each item
    totalRows: int
    fields: seq[Field]
    focusables: seq[Focusable]
    focus: int                   ## index into focusables, -1 = none
    scrollTop: int
    draftEpoch: int
    shownHeld: bool              ## built from the held values (read-only)

  HitAction = enum haPrev, haNext, haUndo, haCancelSend

  Hit = object
    row, col0, col1: int
    action: HitAction

  BodyRow = object
    row: int
    height: int
    item: int

  AskTui* = ref object
    h*: TerminalTestHarness
    core*: AskCore
    url*: string
    stateDir*: string
    views: Table[string, QuestionView]
    hits: seq[Hit]
    bodyRows: seq[BodyRow]
    bodyTop, bodyHeight: int
    quitRequested*: bool
    paintedVersion: int
    message: string              ## a local, transient message (validation)
    pendingOutput*: string       ## bytes to write before the next paint

const
  HeaderBg = "#2e3440"
  BannerBg = "#5c4a1e"
  Muted = "bright_black"
  MaxFieldWidth = 72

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
    let t = r.createTextNode(s.text)
    styleText(r, t, s.style)
    r.appendChild(result, t)

proc subtreeRows(n: TerminalNode): int =
  ## How many rows the compositor gives `n` (its flatten-to-rows rule: a
  ## text node or an all-text box is one row; any other box stacks its
  ## children).
  if n == nil: return 0
  if n.kind == tnkText: return 1
  if n.children.len == 0: return 0
  var allText = true
  for c in n.children:
    if c.kind != tnkText:
      allText = false
      break
  if allText: return 1
  for c in n.children: result += subtreeRows(c)

proc fieldNode(f: Field): TerminalNode =
  case f.kind
  of fkInput, fkComment: f.input.node
  of fkTextArea: f.area.node
  of fkCheckbox: f.check.node
  of fkRadios: f.radios.node
  of fkSelect: f.select.node
  of fkButton: f.button.node
  of fkMultiCheck: nil

# ----------------------------------------------------------------------------
# Building a question's view
# ----------------------------------------------------------------------------

proc fieldWidth(width: int): int = max(10, min(MaxFieldWidth, width - 4))

proc addField(v: QuestionView; f: Field): int =
  v.fields.add f
  v.fields.high

proc build(t: AskTui; q: Question; width: int; st: FormState;
           comment: string; readOnly: bool): QuestionView =
  let r = t.h.renderer
  let v = QuestionView(q: q, width: width, focus: -1, shownHeld: readOnly)
  let fw = fieldWidth(width)
  proc addLines(lines: seq[Line]) =
    for l in lines: v.items.add Item(kind: ikLine, line: l, height: 1)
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
    v.totalRows = v.items.len
    for i in 0 ..< v.items.len: v.starts.add i
    return v
  let blocks = layoutPage(q.doc, q.form, max(20, width - 1))
  let form = q.form
  proc state(i: int): FieldState = (if i < st.len: st[i] else: FieldState())
  proc labelItem(fi: int) =
    v.items.add Item(kind: ikLabel, field: fi, height: 1)
  proc fieldItem(fi: int) =
    let f = v.fields[fi]
    let n = fieldNode(f)
    if f.kind == fkMultiCheck:
      # one item per checkbox, all the same field
      for k, c in f.checks:
        v.items.add Item(kind: ikField, field: fi, sub: k, height: max(1, subtreeRows(c.node)))
    else:
      v.items.add Item(kind: ikField, field: fi, height: max(1, subtreeRows(n)))
  for b in blocks:
    case b.kind
    of bkLines: addLines(b.lines)
    of bkControl:
      let c = form.controls[b.control]
      let s = state(c.index)
      var f = Field(controls: @[c.index], label: c.label, required: c.required)
      case c.kind
      of fcText, fcNumber, fcRange:
        f.kind = fkInput
        if c.kind == fcRange and (c.min.len > 0 or c.max.len > 0):
          f.label.add " (" & c.min & "–" & c.max & ")"
        f.input = newInput(r, value = s.text, placeholder = c.placeholder, width = fw)
        let fi = v.addField(f)
        labelItem(fi)
        fieldItem(fi)
      of fcTextarea:
        f.kind = fkTextArea
        f.area = newTextArea(r, text = s.text, width = fw, viewportHeight = 4)
        let fi = v.addField(f)
        labelItem(fi)
        fieldItem(fi)
      of fcCheckbox:
        f.kind = fkCheckbox
        f.check = newCheckbox(r, label = c.label & (if c.required: " *" else: ""), value = s.checked)
        fieldItem(v.addField(f))
      of fcSelect:
        if c.multiple:
          f.kind = fkMultiCheck
          for i, o in c.options:
            f.checks.add newCheckbox(r, label = o.label, value = i in s.selected)
          let fi = v.addField(f)
          labelItem(fi)
          fieldItem(fi)
        else:
          f.kind = fkSelect
          var choices: seq[SelectChoice] = @[]
          for o in c.options: choices.add SelectChoice(id: o.value, label: o.label)
          f.select = newSelect(t.h, choices, selectedIndex = (if s.selected.len > 0: s.selected[0] else: -1),
                               width = min(fw, 40))
          let fi = v.addField(f)
          labelItem(fi)
          fieldItem(fi)
      else: discard
    of bkRadioGroup:
      let first = form.controls[b.radios[0]]
      var f = Field(kind: fkRadios, controls: b.radios, label: first.name,
                    required: first.required)
      f.radios = newRadioSet(r)
      for ci in b.radios:
        let c = form.controls[ci]
        f.radios.add newRadioButton(r, label = c.label, value = c.value,
                                    selected = state(ci).checked)
      fieldItem(v.addField(f))
    of bkSubmit:
      let c = form.controls[b.control]
      var f = Field(kind: fkButton, controls: @[c.index],
                    label: (if c.label.len > 0: c.label else: "Send"))
      f.button = newButton(r, f.label & "  ^S")
      fieldItem(v.addField(f))
  # The comment box.
  v.items.add Item(kind: ikLine, line: @[], height: 1)
  var cf = Field(kind: fkComment, label: "Comment (optional, sent with the answer)")
  cf.input = newInput(r, value = comment, placeholder = "a note for the asker", width = fw)
  let ci = v.addField(cf)
  labelItem(ci)
  fieldItem(ci)
  # A page without a submit button still has one, at the end.
  var hasSubmit = false
  for f in v.fields:
    if f.kind == fkButton: hasSubmit = true
  if not hasSubmit:
    let bf = Field(kind: fkButton, controls: @[], label: "Send")
    bf.button = newButton(r, "Send  ^S")
    fieldItem(v.addField(bf))
  # Positions and focus order.
  var row = 0
  for it in v.items:
    v.starts.add row
    row += it.height
  v.totalRows = row
  var seenField = initHashSet[int]()
  for i, it in v.items:
    if it.kind != ikField: continue
    let f = v.fields[it.field]
    case f.kind
    of fkRadios:
      if it.field in seenField: continue
      for b in f.radios.buttons: v.focusables.add Focusable(node: b.node, field: it.field)
    of fkMultiCheck:
      if it.field in seenField: continue
      for c in f.checks: v.focusables.add Focusable(node: c.node, field: it.field)
    else:
      v.focusables.add Focusable(node: fieldNode(f), field: it.field)
    seenField.incl it.field
  if v.focusables.len > 0: v.focus = 0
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
    of fkButton, fkComment: discard

proc comment(v: QuestionView): string =
  for f in v.fields:
    if f.kind == fkComment: return f.input.value

# ----------------------------------------------------------------------------
# The view for the current question
# ----------------------------------------------------------------------------

proc newAskTui*(h: TerminalTestHarness; core: AskCore; url, stateDir: string): AskTui =
  AskTui(h: h, core: core, url: url, stateDir: stateDir, paintedVersion: -1)

proc currentView(t: AskTui): QuestionView =
  ## The view of the current question, (re)built when it is new, when the
  ## width changed, when Undo restored a draft, or when it became or
  ## stopped being held.
  let q = t.core.currentQuestion
  if q == nil: return nil
  let held = t.core.isHeld(q.id)
  let draft = t.core.draftFor(q.id)
  var v = t.views.getOrDefault(q.id)
  let width = t.h.cols
  var rebuild = v == nil or v.width != width or v.shownHeld != held or v.q != q
  if not rebuild and draft.isSome and draft.get.epoch != v.draftEpoch: rebuild = true
  if not rebuild: return v
  var st: FormState
  var comment = ""
  var epoch = 0
  if held:
    let h = t.core.held[q.id]
    st = q.form.stateFromValues(h.values)
    comment = h.comment
  elif draft.isSome and (v == nil or draft.get.epoch != v.draftEpoch):
    st = q.form.stateFromValues(draft.get.values)
    comment = draft.get.comment
    epoch = draft.get.epoch
  elif v != nil and not v.shownHeld:
    st = v.formState
    comment = v.comment
    epoch = v.draftEpoch
  else:
    st = q.form.initialState
  let nv = t.build(q, width, st, comment, held)
  nv.draftEpoch = (if epoch != 0: epoch elif draft.isSome: draft.get.epoch else: 0)
  if v != nil and v.width == width and not held and not v.shownHeld:
    nv.focus = min(v.focus, nv.focusables.high)
    nv.scrollTop = v.scrollTop
  t.views[q.id] = nv
  nv

proc forgetGone(t: AskTui) =
  var gone: seq[string] = @[]
  for id in t.views.keys:
    if t.core.find(id) == nil: gone.add id
  for id in gone: t.views.del id

# ----------------------------------------------------------------------------
# Painting
# ----------------------------------------------------------------------------

proc fmtSecs(s: float): string = $int(s + 0.999)

proc headerLine(t: AskTui): Line =
  let c = t.core
  var l: Line = @[]
  let base = TextStyle(bg: HeaderBg, fg: "white")
  var col = 0
  proc add(text: string; st = base) =
    l.add Seg(text: text, style: st)
    col += displayWidth(text)
  t.hits.setLen(0)
  add(" ")
  add(t.url, TextStyle(bg: HeaderBg, fg: "bright_cyan", bold: true, underline: true))
  add("   ")
  let p0 = col
  add("◀ Prev", TextStyle(bg: HeaderBg, fg: "bright_white", bold: true))
  t.hits.add Hit(row: 0, col0: p0, col1: col, action: haPrev)
  add("  " & $c.position & "/" & $c.questions.len & "  ")
  let n0 = col
  add("Next ▶", TextStyle(bg: HeaderBg, fg: "bright_white", bold: true))
  t.hits.add Hit(row: 0, col0: n0, col1: col, action: haNext)
  add("   " & $c.pendingCount & " pending", TextStyle(bg: HeaderBg, fg: "bright_yellow"))
  if c.held.len > 0: add(" · " & $c.held.len & " sending", TextStyle(bg: HeaderBg, fg: "yellow"))
  add(spaces(max(0, t.h.cols - col)))
  l

proc titleLine(t: AskTui): Line =
  let q = t.core.currentQuestion
  let w = t.h.cols
  if q == nil:
    return plainLine(repeat("─", w), TextStyle(fg: Muted))
  let right = " " & q.qtype & (if q.request.asker.len > 0: " · " & q.request.asker else: "") &
              " · " & q.id & " "
  let titleW = max(4, w - displayWidth(right) - 6)
  var title = q.title
  if displayWidth(title) > titleW:
    var cut = ""
    for ch in title.runes:
      if displayWidth(cut & $ch) > titleW - 1: break
      cut.add $ch
    title = cut & "…"
  let fill = max(1, w - 4 - displayWidth(title) - displayWidth(right) - 1)
  @[Seg(text: "── ", style: TextStyle(fg: Muted)),
    Seg(text: title, style: TextStyle(bold: true, fg: "bright_white")),
    Seg(text: " " & repeat("─", fill), style: TextStyle(fg: Muted)),
    Seg(text: right, style: TextStyle(fg: Muted)),
    Seg(text: "─", style: TextStyle(fg: Muted))]

proc bannerLine(t: AskTui): Line =
  let l = t.core.latestHeld
  if l.isNone: return @[]
  let h = l.get
  let q = t.core.find(h.id)
  let title = if q != nil: q.title else: h.id
  let st = TextStyle(bg: BannerBg, fg: "bright_white")
  var line: Line = @[Seg(text: " ⟲ Sending “", style: st),
                     Seg(text: title, style: TextStyle(bg: BannerBg, fg: "bright_white", bold: true)),
                     Seg(text: "” in " & fmtSecs(t.core.remaining(h.id)) & " s", style: st)]
  if t.core.held.len > 1:
    line.add Seg(text: " (+" & $(t.core.held.len - 1) & " more)", style: st)
  line.add Seg(text: "   ", style: st)
  var col = 0
  for s in line: col += displayWidth(s.text)
  line.add Seg(text: "[ Undo ^Z ]", style: TextStyle(bg: BannerBg, fg: "bright_yellow", bold: true))
  t.hits.add Hit(row: 2, col0: col, col1: col + 11, action: haUndo)
  col += 11
  line.add Seg(text: spaces(max(0, t.h.cols - col)), style: st)
  line

proc helpLine(t: AskTui): Line =
  let msg = if t.message.len > 0: t.message else: t.core.notice
  if msg.len > 0:
    return plainLine(" " & msg, TextStyle(fg: (if t.message.len > 0: "bright_red" else: "bright_yellow")))
  plainLine(" ^P prev  ^N next  ^S send  ^Z undo  Tab field  PgUp/PgDn scroll  ^Q quit",
            TextStyle(fg: Muted))

proc ensureFocusVisible(t: AskTui; v: QuestionView) =
  if v.focus < 0 or v.focus >= v.focusables.len: return
  let fieldIdx = v.focusables[v.focus].field
  var first = -1
  var last = -1
  for i, it in v.items:
    if (it.kind == ikField or it.kind == ikLabel) and it.field == fieldIdx:
      if first < 0: first = i
      last = i
  if first < 0: return
  let top = v.starts[first]
  let bottom = v.starts[last] + v.items[last].height
  if top < v.scrollTop: v.scrollTop = top
  elif bottom > v.scrollTop + t.bodyHeight:
    v.scrollTop = max(0, min(top, bottom - t.bodyHeight))

proc clampScroll(t: AskTui; v: QuestionView) =
  v.scrollTop = max(0, min(v.scrollTop, v.totalRows - t.bodyHeight))

proc paint*(t: AskTui) =
  ## Rebuild the tree for the current state and flush it through the
  ## harness (compositor diff → driver bytes).
  t.forgetGone()
  let r = t.h.renderer
  let w = t.h.cols
  let root = r.createElement("div")
  t.hits.setLen(0)
  r.appendChild(root, rowNode(r, t.headerLine, w))
  r.appendChild(root, rowNode(r, t.titleLine, w))
  var top = 2
  if t.core.held.len > 0:
    r.appendChild(root, rowNode(r, t.bannerLine, w))
    inc top
  t.bodyTop = top
  t.bodyHeight = max(1, t.h.rows - top - 1)
  t.bodyRows.setLen(0)
  let v = t.currentView
  var used = 0
  if v == nil:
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
    if v.shownHeld and used < t.bodyHeight:
      let line = @[Seg(text: " This answer is being sent in " & fmtSecs(t.core.remaining(v.q.id)) &
                             " s — ", style: TextStyle(fg: "bright_yellow", bold: true)),
                   Seg(text: "[ Cancel send: u ]", style: TextStyle(fg: "bright_yellow", bold: true,
                                                                  underline: true))]
      var col = displayWidth(line[0].text)
      t.hits.add Hit(row: top, col0: col, col1: col + 18, action: haCancelSend)
      r.appendChild(root, rowNode(r, line, w))
      inc used
    let avail = t.bodyHeight - used
    let savedHeight = t.bodyHeight
    t.bodyHeight = avail
    t.clampScroll(v)
    t.ensureFocusVisible(v)
    t.bodyHeight = savedHeight
    # Start at the first item that begins at or after scrollTop (an item
    # that straddles it is shown whole).
    var i = 0
    while i < v.items.len and v.starts[i] + v.items[i].height <= v.scrollTop: inc i
    let focusedField = if v.focus >= 0 and v.focus < v.focusables.len: v.focusables[v.focus].field else: -1
    while i < v.items.len and used + v.items[i].height <= t.bodyHeight:
      let it = v.items[i]
      t.bodyRows.add BodyRow(row: top + used, height: it.height, item: i)
      case it.kind
      of ikLine:
        r.appendChild(root, rowNode(r, it.line, w))
      of ikLabel:
        let f = v.fields[it.field]
        let mark = if it.field == focusedField: "▶ " else: "  "
        r.appendChild(root, rowNode(r, @[
          Seg(text: mark, style: TextStyle(fg: "bright_cyan", bold: true)),
          Seg(text: f.label, style: TextStyle(bold: true)),
          Seg(text: (if f.required: " *" else: ""), style: TextStyle(fg: "bright_red"))], w))
      of ikField:
        let f = v.fields[it.field]
        if f.kind == fkMultiCheck:
          r.appendChild(root, f.checks[it.sub].node)
        else:
          r.appendChild(root, fieldNode(f))
      used += it.height
      inc i
    if i < v.items.len and used < t.bodyHeight:
      r.appendChild(root, rowNode(r, plainLine("  ↓ more below (PgDn)", TextStyle(fg: Muted)), w))
      inc used
  while used < t.bodyHeight:
    r.appendChild(root, rowNode(r, @[], w))
    inc used
  r.appendChild(root, rowNode(r, t.helpLine, w))
  t.h.mountTree(root)
  if v != nil and v.focus >= 0 and v.focus < v.focusables.len and not v.shownHeld:
    let node = v.focusables[v.focus].node
    if t.h.focusedId != node.id:
      discard t.h.setFocus(node)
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
  "\x1b[2J"

proc needsPaint*(t: AskTui): bool =
  t.paintedVersion != t.core.version or t.core.held.len > 0

# ----------------------------------------------------------------------------
# Actions
# ----------------------------------------------------------------------------

proc submitCurrent*(t: AskTui; submitter = -1): SubmitResult =
  ## Collect the current question's values and hold them (Undo Send).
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
    let buttons = v.q.form.submitButtons
    var named = 0
    for b in buttons:
      if b.name.len > 0: inc named
    if v.focus >= 0:
      let f = v.fields[v.focusables[v.focus].field]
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
    for i, fo in v.focusables:
      let f = v.fields[fo.field]
      if f.label in result.missing or f.label & " *" in result.missing:
        v.focus = i
        break
  of ssHeld, ssCommitted:
    t.message = ""
    t.views.del v.q.id      # rebuilt read-only while held, fresh after
  else:
    t.message = result.message

proc moveFocus(t: AskTui; delta: int) =
  let v = t.currentView
  if v == nil or v.focusables.len == 0 or v.shownHeld: return
  v.focus = (v.focus + delta + v.focusables.len) mod v.focusables.len

proc scroll(t: AskTui; delta: int) =
  let v = t.currentView
  if v == nil: return
  v.scrollTop = max(0, min(v.scrollTop + delta, v.totalRows - t.bodyHeight))
  # Keep focus on something visible: the first focusable at or after top.
  for i, fo in v.focusables:
    for k, it in v.items:
      if it.kind == ikField and it.field == fo.field:
        if v.starts[k] >= v.scrollTop and v.starts[k] < v.scrollTop + t.bodyHeight:
          if v.focus >= 0 and v.focus < v.focusables.len:
            let cur = v.focusables[v.focus].field
            var curVisible = false
            for k2, it2 in v.items:
              if it2.kind == ikField and it2.field == cur and v.starts[k2] >= v.scrollTop and
                 v.starts[k2] < v.scrollTop + t.bodyHeight: curVisible = true
            if curVisible: return
          v.focus = i
          return

proc undoAction(t: AskTui; current: bool) =
  let q = t.core.currentQuestion
  let target = if current and q != nil and t.core.isHeld(q.id): q.id else: ""
  if current and target.len == 0: return
  let h = t.core.undo(target)
  if h.isSome:
    t.views.del h.get.id
    t.message = ""

proc doHit(t: AskTui; a: HitAction) =
  case a
  of haPrev: t.core.prev()
  of haNext: t.core.next()
  of haUndo: t.undoAction(false)
  of haCancelSend: t.undoAction(true)

proc isKey(ev: TerminalEvent; name: string; mods: set[Modifier] = {}): bool =
  ## `ev` is the key `name` (case-insensitive) with exactly `mods` among
  ## Ctrl/Alt (Shift is ignored for letters).
  if ev.kind != ekKey: return false
  let k = ev.key.key.toLowerAscii
  let want = name.toLowerAscii
  let m = ev.key.modifiers * {modCtrl, modAlt}
  if k == want and m == mods: return true
  # Drivers that spell control chords as "ctrl+x".
  if mods == {modCtrl} and k == "ctrl+" & want: return true
  if mods == {modAlt} and k == "alt+" & want: return true
  false

proc handleEvent*(t: AskTui; ev: TerminalEvent) =
  ## One input event from the driver (or a test).
  t.message = if ev.kind == ekKey: "" else: t.message
  case ev.kind
  of ekKey:
    if ev.isKey("q", {modCtrl}) or ev.isKey("c", {modCtrl}):
      t.quitRequested = true
    elif ev.isKey("p", {modCtrl}) or ev.isKey("left", {modAlt}):
      t.core.prev()
    elif ev.isKey("n", {modCtrl}) or ev.isKey("right", {modAlt}):
      t.core.next()
    elif ev.isKey("s", {modCtrl}):
      discard t.submitCurrent()
    elif ev.isKey("z", {modCtrl}):
      t.undoAction(false)
    elif ev.isKey("tab") and modShift notin ev.key.modifiers:
      t.moveFocus(1)
    elif ev.isKey("tab") or ev.isKey("backtab"):
      t.moveFocus(-1)
    elif ev.isKey("pagedown") or ev.isKey("pgdn"):
      t.scroll(max(1, t.bodyHeight - 2))
    elif ev.isKey("pageup") or ev.isKey("pgup"):
      t.scroll(-max(1, t.bodyHeight - 2))
    else:
      let v = t.currentView
      if v == nil: return
      if v.shownHeld:
        if ev.isKey("u") or ev.isKey("escape"): t.undoAction(true)
        return
      if v.focus < 0 or v.focus >= v.focusables.len: return
      let fo = v.focusables[v.focus]
      let f = v.fields[fo.field]
      if f.kind == fkButton and (ev.isKey("enter") or ev.isKey("return") or ev.isKey("space") or
                                 ev.isKey(" ")):
        discard t.submitCurrent(if f.controls.len > 0: f.controls[0] else: -1)
        return
      if f.kind in {fkInput, fkComment} and (ev.isKey("enter") or ev.isKey("return")):
        t.moveFocus(1)
        return
      if f.kind in {fkCheckbox, fkMultiCheck, fkRadios} and (ev.isKey("down") or ev.isKey("up")):
        t.moveFocus(if ev.isKey("down"): 1 else: -1)
        return
      var e = ev
      e.targetId = fo.node.id
      e.currentTargetId = fo.node.id
      fireEventWith(fo.node, "keydown", e)
  of ekMouseDown:
    if ev.mouse.button != mbLeft: return
    let row = ev.mouse.row
    let col = ev.mouse.col
    for hit in t.hits:
      if hit.row == row and col >= hit.col0 and col < hit.col1:
        t.doHit(hit.action)
        return
    let v = t.currentView
    if v == nil or v.shownHeld: return
    for br in t.bodyRows:
      if row >= br.row and row < br.row + br.height:
        let it = v.items[br.item]
        if it.kind notin {ikField, ikLabel}: return
        let f = v.fields[it.field]
        var target: TerminalNode = nil
        case f.kind
        of fkRadios:
          let k = row - br.row
          if k < f.radios.buttons.len: target = f.radios.buttons[k].node
        of fkMultiCheck:
          target = f.checks[it.sub].node
        else:
          target = fieldNode(f)
        if target == nil: return
        for i, fo in v.focusables:
          if fo.node == target: v.focus = i
        if it.kind == ikField:
          if f.kind == fkButton:
            discard t.submitCurrent(if f.controls.len > 0: f.controls[0] else: -1)
          elif f.kind in {fkCheckbox, fkMultiCheck, fkRadios}:
            fireEvent(target, "click")
        return
  of ekScroll:
    t.scroll(if ev.mouse.button == mbWheelDown: 3 else: -3)
  of ekResize:
    t.pendingOutput.add t.resizeTo(ev.resize.cols, ev.resize.rows)
  else: discard

proc keyEvent*(name: string; mods: set[Modifier] = {}): TerminalEvent =
  ## A key event as the driver produces it (for tests and scripted use).
  let lower = name.toLowerAscii
  var kind = kkChar
  var rune = 0'u32
  if lower in ["enter", "return", "escape", "tab", "backspace", "delete", "space"]:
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
