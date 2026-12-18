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

const
  MaxPageBytes = 4 * 1024 * 1024
  MaxRefFileBytes* = 32 * 1024 * 1024   ## a referenced file larger is not served

type
  RefFileView* = object
    ## A `referenced_files` entry and where it resolved.
    meta*: ReferencedFile
    path*: string            ## absolute path inside `files/`; "" when unavailable
    problem*: string         ## why it is unavailable

  Question* = ref object
    qd*: QuestionDir
    html*: string            ## the composed page
    doc*: FhDocument
    form*: FhForm
    portable*: bool
    scripted*: bool          ## the page runs script of its own (FHA-AREQ24): a browser
                             ## runs it sandboxed, its proposals confirmed outside it
    violations*: seq[Violation]
    loadError*: string       ## non-empty when the page could not be read
    files*: seq[RefFileView] ## the referenced files, in request order
    comments*: seq[JsonNode] ## the message thread (`comments.jsonl`)
    pageStamp*: string       ## what the page was loaded from (`pageStampOf`)
    commentsStamp*: string   ## what `comments` was read from
    reloads*: int            ## times the page was reloaded in place (set by the core)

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

proc hasOptionList(raw: JsonNode): bool =
  ## Whether request.json lists the choices itself (`options` or
  ## `questions`). Without a list the author's page is the form: nothing is
  ## synthesized and the response is the page's values (spec §3.1, §4.3).
  for k in ["options", "questions"]:
    if raw.kind == JObject and raw.hasKey(k) and raw[k].kind == JArray and raw[k].len > 0:
      return true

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
    if not hasOptionList(raw):
      return ""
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
      # Not `data-ah-required`: an empty choice with a comment is a valid
      # answer, and `emptyChoice` refuses one without (spec §4.4).
      body.add choiceGroup("selectedOptions", optionSpecs(raw.getOrDefault("options")),
                           boolField(raw, "multi_select", "multiSelect"), false)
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

proc authorFormValues(values: JsonNode; key: string): bool =
  ## The author's own form answered instead of the synthesized one: values
  ## without the synthesized field `key`, but not empty. They are the
  ## answer as they are; mapping them would drop every one.
  values != nil and values.kind == JObject and values.len > 0 and not values.hasKey(key)

proc mapResponse*(q: Question; values: JsonNode): JsonNode =
  ## The response a question's type defines, from its typed form values.
  let raw = q.request.raw
  case q.qtype
  of "question":
    if authorFormValues(values, "text"): return values.copy
    %*{"text": (if values.hasKey("text") and values["text"].kind == JString: values["text"].str else: "")}
  of "options":
    if not hasOptionList(raw):
      # The page is its own form (the dotfiles' `fleet-ask quick` names its
      # choice `answer`, its free answer `answer_other`, its note `comment`):
      # its values are the answer. Mapping them through `selectedOptions`
      # lost every pick (spec §3.1, FHA-REQ13).
      return values.copy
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
    if authorFormValues(values, "confirmed"): return values.copy
    let v = values.getOrDefault("confirmed")
    %*{"confirmed": v != nil and v.kind == JString and v.str == "approve"}
  of "information":
    %*{"acknowledged": true}
  else:
    values

const EmptyChoiceMessage* =
  "nothing chosen: pick an option, write another answer or add a comment"

proc choiceFields*(q: Question): seq[string] =
  ## The names of the controls the page marks as its choice with
  ## `data-ah-choice` (spec §4.4, the choice marker), in document order.
  for c in q.form.controls:
    if c.choice and c.name.len > 0 and c.kind != fcSubmit and c.name notin result:
      result.add c.name

proc choiceValueEmpty(q: Question; values: JsonNode; name: string): bool =
  ## Whether `name`'s value says nothing. A group whose choice is Other
  ## (`__other__`, spec §4.4) says what its Other text field says.
  let v = values.getOrDefault(name)
  if not picksOther(v): return isEmptyValue(v)
  if v.kind == JArray:
    # A multi-choice group: any real option picked says something.
    for e in v:
      if not (e.kind == JString and e.str == OtherValue) and not isEmptyValue(e): return false
  let of0 = q.form.otherField(name)
  if of0 < 0: return false                      # an `__other__` with no text field is a pick
  isEmptyValue(values.getOrDefault(q.form.controls[of0].name))

proc emptyChoice*(q: Question; values: JsonNode; comment: string): bool =
  ## Whether an answer says nothing (spec §4.4). A page that marks its choice
  ## with `data-ah-choice`, of any type: every marked value empty, and the
  ## comment (the strip and a page field named `comment`) blank. Otherwise an
  ## `options` question: every typed value empty — the page's own `comment`
  ## field included — and the comment strip blank. Other (`__other__`) with
  ## its text field blank is empty. An empty choice with a comment is a
  ## valid answer.
  if comment.strip.len > 0: return false
  let obj = values != nil and values.kind == JObject
  let marked = q.choiceFields
  if marked.len > 0:
    if obj:
      if not isEmptyValue(values.getOrDefault("comment")): return false
      for name in marked:
        if not q.choiceValueEmpty(values, name): return false
    return true
  if q.qtype != "options": return false
  if not obj: return true
  for k, _ in values:
    if not q.choiceValueEmpty(values, k): return false
  true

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

proc pageStampOf*(dir: string; req: Request; requestStamp = ""): string =
  ## A fingerprint of what a question's page is built from: `request.json`,
  ## the `html_entry` and each referenced file. A change to any of them
  ## (an edit in place by the asker) changes it. Only `stat`s, no reads.
  ## `requestStamp` is request.json's stamp from before it was read.
  result = "r:" & (if requestStamp.len > 0: requestStamp else: statStamp(dir / "request.json")) &
           " e:" & statStamp(dir / req.htmlEntry)
  for f in req.referencedFiles:
    result.add " f:" & statStamp(dir / f.src)

proc commentsStampOf*(dir: string): string = statStamp(dir / "comments.jsonl")

proc resolveRefFile*(dir: string; f: ReferencedFile): RefFileView =
  ## Where `f` is on disk: a regular file directly in `<dir>/files/`, with
  ## `files/` itself and the file resolving inside `dir` after every
  ## symlink (a link that leads out of the question's directory is
  ## refused), and not larger than `MaxRefFileBytes`.
  result = RefFileView(meta: f)
  let filesDir = dir / "files"
  let realDir = realPath(dir)
  let realFiles = realPath(filesDir)
  if realDir.len == 0 or realFiles.len == 0 or not realFiles.startsWith(realDir & "/"):
    result.problem = "files/ is missing or leads outside the question's directory"
    return
  let name = f.src["files/".len .. ^1]
  let p = containedFile(filesDir, name)
  if p.isNone:
    result.problem = (if fileExists(filesDir / name): "leads outside files/" else: "missing")
    return
  let realFile = realPath(p.get)
  if not realFile.startsWith(realDir & "/"):
    result.problem = "leads outside the question's directory"
    return
  try:
    if getFileSize(p.get) > MaxRefFileBytes:
      result.problem = "larger than 32 MiB"
      return
  except OSError:
    result.problem = "cannot be read"
    return
  result.path = p.get

proc refFileIndex*(q: Question; name: string): int =
  ## The index of the referenced file served as `files/<name>`, else -1.
  for i, f in q.files:
    if f.meta.src == "files/" & name: return i
  -1

proc loadComments*(q: Question) =
  q.commentsStamp = commentsStampOf(q.qd.dir)   # before the read, as above
  q.comments = readComments(q.qd.dir)

proc loadPage*(qd: QuestionDir): Question =
  ## Read, compose, parse and validate a question's page. Never raises: a
  ## page that cannot be read is recorded in `loadError` and the question
  ## is shown as non-portable.
  result = Question(qd: qd)
  # Stamped before anything is read (see `QuestionDir.requestStamp`).
  result.pageStamp = pageStampOf(qd.dir, qd.request, qd.requestStamp)
  for f in qd.request.referencedFiles:
    result.files.add resolveRefFile(qd.dir, f)
  result.loadComments()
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
      let report = validatePath(qd.dir, skipDirs = ["files"])
      result.violations = report.violations
      result.scripted = report.scripted
    except CatchableError as e:
      result.violations = @[Violation(file: ".", line: 0, kind: "parse", name: e.msg)]
    # The synthesized form is portable by construction; validate it when
    # it is the whole page (no author files to walk).
    if authorHtml.len == 0:
      for v in validateDocument(result.doc, "(synthesized)"):
        result.violations.add v
    result.portable = result.violations.len == 0
  if result.doc.isScripted: result.scripted = true

# ----------------------------------------------------------------------------
# For the surfaces' state
# ----------------------------------------------------------------------------

proc referencedFilesJson*(q: Question): JsonNode =
  ## `referenced_files` as the web shell receives it: each entry as in
  ## `request.json`, plus `available` (and `problem` when it is not) and
  ## `url`, the file's path relative to the shell (`q/<id>/files/<name>`).
  result = newJArray()
  for f in q.files:
    var j = refFileJson(f.meta)
    j["available"] = %(f.path.len > 0)
    if f.problem.len > 0: j["problem"] = %f.problem
    j["url"] = %("q/" & q.id & "/" & f.meta.src)
    result.add j

proc rejectedFilesJson*(q: Question): JsonNode =
  result = newJArray()
  for (name, why) in q.request.refRejected:
    result.add %*{"entry": name, "reason": why}

proc strField(j: JsonNode; k: string): string =
  if j.kind == JObject and j.hasKey(k) and j[k].kind == JString: j[k].str else: ""

proc commentsJson*(q: Question): JsonNode =
  ## The thread, each message reduced to `id ts author surface revision
  ## text` (`author` defaults to `agent`: the operator's own lines always
  ## carry it; `revision` is present when the line has an integer one).
  result = newJArray()
  for c in q.comments:
    let author = c.strField("author")
    var m = %*{"id": c.strField("id"), "ts": c.strField("ts"),
               "author": (if author.len > 0: author else: "agent"),
               "surface": c.strField("surface"), "text": c.strField("text")}
    if c.hasKey("revision") and c["revision"].kind == JInt: m["revision"] = c["revision"]
    result.add m
