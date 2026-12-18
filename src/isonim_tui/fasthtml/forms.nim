## fasthtml/forms.nim — a FastHTML page's form controls and typed values.
##
## The feedback kit's declarative fields (docs/fasthtml-ask.md, "Writing a
## question page"): every named control of
## the page is collected, and a `<button data-ah-submit>` submits the values
## typed by their control — numbers for `type=number|range`, booleans for a
## checkbox, arrays for a multi-select and for a name used more than once —
## while `data-ah-required` blocks submission until the field is filled.
## This module is the one definition of those rules on the Nim side: the
## terminal collects its answer with it, and the web server re-checks a
## browser's submission with it. The bundled `feedback-client.js`
## implements the same rules in the browser.

import std/[json, strutils, tables, sequtils]
import ./dom

type
  FhControlKind* = enum
    fcText       ## input text/email/url/date (and unknown types)
    fcNumber     ## input number
    fcRange      ## input range
    fcCheckbox
    fcRadio
    fcSelect
    fcTextarea
    fcSubmit     ## button[data-ah-submit]

  FhOption* = object
    value*: string
    label*: string
    selected*: bool

  FhControl* = object
    ## One control, in document order. `index` is its position in
    ## `FhForm.controls`.
    index*: int
    kind*: FhControlKind
    name*: string
    inputType*: string     ## the `type` attribute, lower-case
    value*: string         ## initial value (checkbox/radio: its `value`)
    checked*: bool         ## initial checked state (checkbox/radio)
    multiple*: bool        ## select multiple
    required*: bool        ## `required` or `data-ah-required`
    choice*: bool          ## part of the page's choice: `data-ah-choice` on it or an ancestor
    otherFor*: string      ## `data-ah-other-for`: the radio group whose "Other" this text field is
    placeholder*: string
    min*, max*, step*: string
    options*: seq[FhOption]
    label*: string         ## the text that names it to the user
    node*: FhNode

  FhForm* = object
    controls*: seq[FhControl]
    nameCounts*: Table[string, int]  ## how many controls share each name

  FieldState* = object
    ## The current state of one control. `text` holds the value of text,
    ## number, range and textarea controls; `checked` of checkboxes and
    ## radios; `selected` the indices of a select's selected options.
    text*: string
    checked*: bool
    selected*: seq[int]

  FormState* = seq[FieldState]

proc collapseWs(s: string): string =
  s.splitWhitespace().join(" ")

proc labelIndex(root: FhNode): Table[string, string] =
  ## `for=` targets → label text.
  for n in root.descendants:
    if n.isElement("label") and n.attr("for").len > 0:
      result[n.attr("for")] = n.textContent.collapseWs

proc extractForm*(doc: FhDocument): FhForm =
  ## Every control of the page in document order. Unnamed controls are
  ## kept (a terminal still shows them) but contribute no value.
  let labels = labelIndex(doc.root)
  # A label that wraps a control names it (`labelText` threads it down).
  # `data-ah-choice` on an element marks every control inside it (`inChoice`).
  proc visit(n: FhNode; labelText: string; inChoice: bool; f: var FhForm) =
    if n.kind != fhElement and n.kind != fhDocument: return
    var lt = labelText
    let marked = inChoice or (n.kind == fhElement and n.hasAttr("data-ah-choice"))
    if n.isElement("label"):
      lt = n.textContent.collapseWs
    var c = FhControl(node: n)
    var isControl = true
    case n.tag
    of "input":
      let t = n.attr("type", "text").toLowerAscii
      c.inputType = t
      c.kind = case t
        of "number": fcNumber
        of "range": fcRange
        of "checkbox": fcCheckbox
        of "radio": fcRadio
        of "submit", "button", "hidden", "file", "image", "reset", "password": fcText
        else: fcText
      if t in ["hidden", "file", "image", "reset", "button", "submit", "password"]:
        isControl = false
      c.value = n.attr("value", if c.kind in {fcCheckbox, fcRadio}: "on" else: "")
      c.checked = n.hasAttr("checked")
      c.placeholder = n.attr("placeholder")
      c.min = n.attr("min")
      c.max = n.attr("max")
      c.step = n.attr("step")
    of "textarea":
      c.kind = fcTextarea
      c.value = n.textContent
      c.placeholder = n.attr("placeholder")
    of "select":
      c.kind = fcSelect
      c.multiple = n.hasAttr("multiple")
      for o in n.descendants:
        if o.isElement("option"):
          let text = o.textContent.collapseWs
          c.options.add FhOption(value: o.attr("value", text), label: text,
                                 selected: o.hasAttr("selected"))
    of "button":
      if n.hasAttr("data-ah-submit"):
        c.kind = fcSubmit
        c.value = n.attr("value")
        c.label = n.textContent.collapseWs
      else:
        isControl = false
    else:
      isControl = false
    if isControl:
      c.name = n.attr("name")
      c.required = n.hasAttr("required") or n.hasAttr("data-ah-required")
      c.choice = marked
      if c.kind in {fcText, fcTextarea}: c.otherFor = n.attr("data-ah-other-for")
      if c.kind != fcSubmit:
        let id = n.attr("id")
        c.label =
          if id.len > 0 and labels.hasKey(id): labels[id]
          elif lt.len > 0: lt
          elif c.placeholder.len > 0: c.placeholder
          else: c.name
      c.index = f.controls.len
      f.controls.add c
      if c.name.len > 0 and c.kind != fcSubmit:
        f.nameCounts[c.name] = f.nameCounts.getOrDefault(c.name) + 1
      if n.tag in ["select", "textarea"]: return
    for ch in n.children:
      visit(ch, lt, marked, f)
  visit(doc.root, "", false, result)

const OtherValue* = "__other__"
  ## The value of the radio (or, in a multi-choice group, the checkbox) that
  ## stands for "Other" in a choice group: its text is the field marked
  ## `data-ah-other-for="<group>"` (spec §4.4).

proc otherField*(f: FhForm; group: string): int =
  ## The index of the text field that is `group`'s "Other", or -1.
  for c in f.controls:
    if c.otherFor.len > 0 and c.otherFor == group and c.name.len > 0: return c.index
  -1

proc otherRadio*(f: FhForm; group: string): int =
  ## The index of `group`'s `__other__` radio or checkbox, or -1.
  for c in f.controls:
    if c.kind in {fcRadio, fcCheckbox} and c.name == group and c.value == OtherValue: return c.index
  -1

proc picksOther*(v: JsonNode): bool =
  ## Whether a group's value picks Other: `"__other__"`, or an array (a
  ## multi-choice group) holding it.
  if v == nil: return false
  case v.kind
  of JString: v.str == OtherValue
  of JArray: v.elems.anyIt(it.kind == JString and it.str == OtherValue)
  else: false

proc otherFields*(f: FhForm): seq[(string, string)] =
  ## (group, the name of its Other text field) for every paired group.
  for c in f.controls:
    if c.otherFor.len > 0 and c.name.len > 0 and f.otherRadio(c.otherFor) >= 0:
      result.add (c.otherFor, c.name)

proc initialState*(f: FhForm): FormState =
  ## The state the page declares: values, `checked`, `selected` (a single
  ## select with nothing marked selects its first option, as browsers do).
  for c in f.controls:
    var s = FieldState(text: c.value, checked: c.checked)
    if c.kind == fcSelect:
      for i, o in c.options:
        if o.selected:
          if c.multiple or s.selected.len == 0: s.selected.add i
      if not c.multiple and s.selected.len == 0 and c.options.len > 0:
        s.selected.add 0
    result.add s

proc parseNumber(s: string): JsonNode =
  let t = s.strip
  if t.len == 0: return newJNull()
  try:
    let i = parseBiggestInt(t)
    return newJInt(i)
  except ValueError:
    discard
  try:
    let f = parseFloat(t)
    if f != f: return newJNull()   # NaN
    return newJFloat(f)
  except ValueError:
    newJNull()

proc controlValue(c: FhControl; s: FieldState; repeated: bool): JsonNode =
  ## The typed value one control contributes, or nil when it contributes
  ## nothing (an unchecked repeated checkbox, an unchecked radio).
  case c.kind
  of fcNumber, fcRange: parseNumber(s.text)
  of fcCheckbox:
    if repeated:
      (if s.checked: newJString(c.value) else: nil)
    else:
      newJBool(s.checked)
  of fcRadio:
    (if s.checked: newJString(c.value) else: nil)
  of fcSelect:
    if c.multiple:
      var a = newJArray()
      for i in s.selected:
        if i >= 0 and i < c.options.len: a.add newJString(c.options[i].value)
      a
    else:
      if s.selected.len > 0 and s.selected[0] < c.options.len:
        newJString(c.options[s.selected[0]].value)
      else: newJNull()
  of fcText, fcTextarea: newJString(s.text)
  of fcSubmit: nil

proc collectValues*(f: FhForm; st: FormState; submitter = -1): JsonNode =
  ## The typed values of every named control. A name used by several controls collects an array in
  ## document order; a radio group yields its checked value or `null`.
  ## `submitter` is the index of the `data-ah-submit` button pressed; when
  ## it has a name, its `value` is included.
  result = newJObject()
  for c in f.controls:
    if c.name.len == 0 or c.kind == fcSubmit: continue
    let s = if c.index < st.len: st[c.index] else: FieldState()
    let count = f.nameCounts.getOrDefault(c.name, 1)
    if c.kind == fcRadio:
      # A radio group is one value, whatever its size.
      if not result.hasKey(c.name): result[c.name] = newJNull()
      if s.checked: result[c.name] = newJString(c.value)
      continue
    let repeated = count > 1
    let v = controlValue(c, s, repeated)
    if repeated:
      if not result.hasKey(c.name): result[c.name] = newJArray()
      if v != nil:
        if v.kind == JArray:
          for e in v: result[c.name].add e
        else:
          result[c.name].add v
    elif v != nil:
      result[c.name] = v
  # An "Other" text field counts only while its group's choice is Other:
  # picking another option leaves the typed text in the field, unsent.
  for c in f.controls:
    if c.otherFor.len == 0 or c.name.len == 0 or not result.hasKey(c.name): continue
    if f.otherRadio(c.otherFor) < 0: continue
    if not picksOther(result.getOrDefault(c.otherFor)):
      if result[c.name].kind == JString: result[c.name] = newJString("")
  if submitter >= 0 and submitter < f.controls.len:
    let b = f.controls[submitter]
    if b.kind == fcSubmit and b.name.len > 0:
      result[b.name] = newJString(b.value)

proc isEmptyValue*(v: JsonNode): bool =
  ## Empty as `data-ah-required` counts it: `null`, a blank string, an
  ## unchecked box, an empty array.
  v == nil or v.kind == JNull or (v.kind == JString and v.str.strip.len == 0) or
    (v.kind == JBool and not v.bval) or (v.kind == JArray and v.len == 0)

proc missingRequired*(f: FhForm; values: JsonNode): seq[string] =
  ## The labels of required controls whose value in `values` is empty. A
  ## required radio or a required repeated checkbox is satisfied by any
  ## checked member of its name.
  var seen: seq[string] = @[]
  for c in f.controls:
    if not c.required or c.name.len == 0 or c.kind == fcSubmit: continue
    if c.name in seen: continue
    let v = if values != nil and values.kind == JObject: values.getOrDefault(c.name) else: nil
    if isEmptyValue(v):
      seen.add c.name
      result.add(if c.label.len > 0: c.label else: c.name)

proc stateFromValues*(f: FhForm; values: JsonNode): FormState =
  ## The field states that reproduce `values` (a draft being restored).
  ## Names absent from `values` keep their initial state.
  result = f.initialState
  if values == nil or values.kind != JObject: return
  var consumed = initTable[string, int]()
  for c in f.controls:
    if c.name.len == 0 or c.kind == fcSubmit or not values.hasKey(c.name): continue
    let v = values[c.name]
    var s = result[c.index]
    let repeated = f.nameCounts.getOrDefault(c.name, 1) > 1
    proc scalar(x: JsonNode): string =
      case x.kind
      of JString: x.str
      of JInt: $x.num
      of JFloat: $x.fnum
      of JBool: $x.bval
      else: ""
    case c.kind
    of fcCheckbox:
      if repeated:
        s.checked = false
        if v.kind == JArray:
          for e in v:
            if e.kind == JString and e.str == c.value: s.checked = true
      else:
        s.checked = v.kind == JBool and v.bval
    of fcRadio:
      s.checked = v.kind == JString and v.str == c.value
    of fcSelect:
      s.selected = @[]
      var wanted: seq[string] = @[]
      if v.kind == JArray:
        for e in v: wanted.add scalar(e)
      elif v.kind != JNull:
        wanted.add scalar(v)
      for i, o in c.options:
        if o.value in wanted: s.selected.add i
    else:
      if repeated and v.kind == JArray:
        let k = consumed.getOrDefault(c.name)
        if k < v.len: s.text = scalar(v[k])
        consumed[c.name] = k + 1
      elif v.kind != JNull:
        s.text = scalar(v)
      else:
        s.text = ""
    result[c.index] = s

proc submitButtons*(f: FhForm): seq[FhControl] =
  for c in f.controls:
    if c.kind == fcSubmit: result.add c

proc changedValues*(f: FhForm; values: JsonNode): JsonNode =
  ## The entries of `values` (typed form values of `f`) that differ from
  ## the form's initial values: what the operator changed. Carried over
  ## when a question is edited in place, so a field the operator never
  ## touched takes the edited page's new default instead of the old one.
  result = newJObject()
  if values == nil or values.kind != JObject: return
  let initial = f.collectValues(f.initialState)
  for k, v in values:
    if not initial.hasKey(k) or initial[k] != v: result[k] = v

proc carryDraft*(oldForm: FhForm; oldState: FormState; newForm: FhForm): FormState =
  ## The state of `newForm` that keeps what the operator changed in
  ## `oldForm` (by control name; names the new page no longer has are
  ## dropped) and the new page's initial state everywhere else.
  newForm.stateFromValues(oldForm.changedValues(oldForm.collectValues(oldState)))
