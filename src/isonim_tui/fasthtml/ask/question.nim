## fasthtml/ask/question.nim — a loaded question: its page, form and
## portability, and the mapping from form values to its response.
##
## A `custom_form` question's page is its author's `html_entry`. For the
## four structured types (`question`, `options`, `confirmation`,
## `information`; their response shapes are in docs/fasthtml-ask.md) the
## app synthesizes a
## portable form from `request.json` and places it after the author's page
## (when there is one, as context). Both surfaces render the same composed
## page, so a structured question needs no code of its own in either.

import std/[json, os, strutils, xmltree, options]
import ../dom, ../forms, ../portable
import ./store

const MaxPageBytes = 4 * 1024 * 1024

type
  Question* = ref object
    qd*: QuestionDir
    html*: string            ## the composed page
    doc*: FhDocument
    form*: FhForm
    portable*: bool
    violations*: seq[Violation]
    loadError*: string       ## non-empty when the page could not be read

proc id*(q: Question): string {.inline.} = q.qd.id
proc request*(q: Question): Request {.inline.} = q.qd.request
proc title*(q: Question): string {.inline.} = q.qd.request.title
proc qtype*(q: Question): string {.inline.} = q.qd.request.qtype

proc esc(s: string): string = xmltree.escape(s)

type OptionSpec = object
  label, description, value: string

proc optionSpecs(j: JsonNode): seq[OptionSpec] =
  if j == nil or j.kind != JArray: return
  for o in j:
    case o.kind
    of JString: result.add OptionSpec(label: o.str, value: o.str)
    of JObject:
      let label = if o.hasKey("label") and o["label"].kind == JString: o["label"].str else: ""
      let desc = if o.hasKey("description") and o["description"].kind == JString: o["description"].str else: ""
      let value = if o.hasKey("value") and o["value"].kind == JString: o["value"].str else: label
      if label.len > 0: result.add OptionSpec(label: label, description: desc, value: value)
    else: discard

proc boolField(j: JsonNode; keys: varargs[string]): bool =
  for k in keys:
    if j.kind == JObject and j.hasKey(k) and j[k].kind == JBool: return j[k].bval
  false

proc choiceGroup(name: string; opts: seq[OptionSpec]; multi: bool;
                 required: bool): string =
  let t = if multi: "checkbox" else: "radio"
  result = "<fieldset class=\"ah-stack\">\n"
  for i, o in opts:
    result.add "<label><input type=\"" & t & "\" name=\"" & esc(name) &
      "\" value=\"" & esc(o.value) & "\"" &
      (if required and not multi and i == 0: " data-ah-required" else: "") &
      "> " & esc(o.label) & "</label>\n"
    if o.description.len > 0:
      result.add "<p class=\"ah-hint\">" & esc(o.description) & "</p>\n"
  result.add "</fieldset>\n"

proc synthesizedForm*(req: Request): string =
  ## The portable form for a structured question type; "" for
  ## `custom_form`.
  let raw = req.raw
  var body = ""
  if req.prompt.len > 0:
    body.add "<p>" & esc(req.prompt) & "</p>\n"
  case req.qtype
  of "question":
    body.add "<label for=\"ah-text\">Answer</label>\n" &
      "<textarea id=\"ah-text\" name=\"text\" data-ah-required></textarea>\n" &
      "<div class=\"ah-actions\"><button data-ah-submit>Send</button></div>\n"
  of "options":
    if raw.hasKey("questions") and raw["questions"].kind == JArray:
      for q in raw["questions"]:
        if q.kind != JObject: continue
        let header = if q.hasKey("header") and q["header"].kind == JString: q["header"].str else: ""
        let text = if q.hasKey("question") and q["question"].kind == JString: q["question"].str else: header
        if header.len == 0: continue
        body.add "<h3>" & esc(text) & "</h3>\n"
        body.add choiceGroup("q:" & header, optionSpecs(q.getOrDefault("options")),
                             boolField(q, "multiSelect", "multi_select"), false)
    else:
      body.add choiceGroup("selectedOptions", optionSpecs(raw.getOrDefault("options")),
                           boolField(raw, "multi_select", "multiSelect"), true)
    body.add "<div class=\"ah-actions\"><button data-ah-submit>Send</button></div>\n"
  of "confirmation":
    body.add "<div class=\"ah-actions\">" &
      "<button data-ah-submit name=\"confirmed\" value=\"approve\">Approve</button> " &
      "<button data-ah-submit name=\"confirmed\" value=\"reject\">Reject</button></div>\n"
  of "information":
    body.add "<div class=\"ah-actions\"><button data-ah-submit name=\"acknowledged\" " &
      "value=\"yes\">Acknowledge</button></div>\n"
  else:
    return ""
  "<form class=\"ah-stack ah-structured\">\n" & body & "</form>\n"

proc mapResponse*(q: Question; values: JsonNode): JsonNode =
  ## The response a question's type defines, from its typed form values.
  let raw = q.request.raw
  case q.qtype
  of "question":
    %*{"text": (if values.hasKey("text") and values["text"].kind == JString: values["text"].str else: "")}
  of "options":
    proc labelsOf(v: JsonNode; opts: seq[OptionSpec]): JsonNode =
      result = newJArray()
      proc labelFor(value: string): string =
        for o in opts:
          if o.value == value: return o.label
        value
      if v == nil: return
      case v.kind
      of JString: result.add newJString(labelFor(v.str))
      of JArray:
        for e in v:
          if e.kind == JString: result.add newJString(labelFor(e.str))
      of JBool:
        if v.bval and opts.len > 0: result.add newJString(opts[0].label)
      else: discard
    if raw.hasKey("questions") and raw["questions"].kind == JArray:
      var answers = newJObject()
      for qq in raw["questions"]:
        if qq.kind != JObject or not qq.hasKey("header") or qq["header"].kind != JString: continue
        let header = qq["header"].str
        let chosen = labelsOf(values.getOrDefault("q:" & header), optionSpecs(qq.getOrDefault("options")))
        if chosen.len > 0: answers[header] = chosen
      %*{"answers": answers}
    else:
      %*{"selectedOptions": labelsOf(values.getOrDefault("selectedOptions"),
                                     optionSpecs(raw.getOrDefault("options")))}
  of "confirmation":
    let v = values.getOrDefault("confirmed")
    %*{"confirmed": v != nil and v.kind == JString and v.str == "approve"}
  of "information":
    %*{"acknowledged": true}
  else:
    values

proc composePage(authorHtml, form, title: string): string =
  ## The author's page with the synthesized form placed before `</body>`
  ## (or after the page when it has no body); a minimal page when there is
  ## no author page.
  if authorHtml.len == 0:
    return "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>" & esc(title) &
      "</title><link rel=\"stylesheet\" href=\"feedback-kit.css\">" &
      "<script src=\"feedback-client.js\"></script></head>\n<body>\n<h1>" &
      esc(title) & "</h1>\n" & form & "</body></html>\n"
  if form.len == 0: return authorHtml
  let lower = authorHtml.toLowerAscii
  let at = lower.rfind("</body")
  if at >= 0: authorHtml[0 ..< at] & form & authorHtml[at .. ^1]
  else: authorHtml & "\n" & form

proc loadPage*(qd: QuestionDir): Question =
  ## Read, compose, parse and validate a question's page. Never raises: a
  ## page that cannot be read is recorded in `loadError` and the question
  ## is shown as non-portable.
  result = Question(qd: qd)
  let entry = qd.request.htmlEntry
  var authorHtml = ""
  # The entry is read only when it resolves inside the question's
  # directory: a symlink to a file elsewhere would otherwise be served.
  let contained = containedFile(qd.dir, entry)
  let entryPath = if contained.isSome: contained.get else: ""
  if fileExists(qd.dir / entry) and contained.isNone:
    result.loadError = entry & " leads outside the question's directory"
  elif contained.isSome:
    try:
      if getFileSize(entryPath) > MaxPageBytes:
        result.loadError = entry & " is larger than 4 MiB"
      else:
        authorHtml = readFile(entryPath)
    except IOError, OSError:
      result.loadError = "cannot read " & entry & ": " & getCurrentExceptionMsg()
  elif qd.request.qtype == "custom_form":
    result.loadError = "missing " & entry
  let form = synthesizedForm(qd.request)
  result.html = composePage(authorHtml, form, qd.request.title)
  result.doc = parseHtml(result.html)
  result.form = extractForm(result.doc)
  if result.loadError.len > 0:
    result.portable = false
    result.violations = @[Violation(file: entry, line: 0, kind: "parse", name: result.loadError)]
  else:
    try:
      let report = validatePath(qd.dir)
      result.violations = report.violations
    except CatchableError as e:
      result.violations = @[Violation(file: ".", line: 0, kind: "parse", name: e.msg)]
    # The synthesized form is portable by construction; validate it when
    # it is the whole page (no author files to walk).
    if authorHtml.len == 0:
      for v in validateDocument(result.doc, "(synthesized)"):
        result.violations.add v
    result.portable = result.violations.len == 0
