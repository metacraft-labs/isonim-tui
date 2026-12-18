## fasthtml/ask/record_card.nim — how a terminal shows a question that is
## not pending (FHA-AREQ19): the state's banner across the row ("✓ ALREADY
## ANSWERED · <time> (<surface>)", "⊘ WITHDRAWN …", "IN TRIAGE …") and the
## Recorded Answer card, from the record `GET /api/question/<id>` (or
## `lookup.recordJson`) gives. Shared by `fasthtml-ask client` (`client.nim`)
## and the app's own terminal when its Go to prompt (`Ctrl+K`, FHA-AREQ26)
## opens such a question (`tui.nim`).

import std/[json, sets, strutils, times]
from std/unicode import runes, `$`
import ../../text/width
import ../layout

const
  AnsweredBg* = "#1f6b35"
  WithdrawnBg* = "#7a5a12"
  NotFoundBg* = "#a3283a"
  Muted = "bright_black"

proc localTime*(ts: string): string =
  ## An RFC 3339 time as local `yyyy-MM-dd HH:mm`; the text itself when it
  ## cannot be read.
  if ts.len < 19: return ts
  var s = ts
  let dot = s.find('.', 19)
  if dot == 19:
    var e = dot + 1
    while e < s.len and s[e] in Digits: inc e
    s = s[0 ..< dot] & s[e .. ^1]
  if s.endsWith("Z"): s = s[0 ..< ^1] & "+00:00"
  try:
    let t = parse(s, "yyyy-MM-dd'T'HH:mm:sszzz")
    t.toTime.local.format("yyyy-MM-dd HH:mm")
  except CatchableError:
    ts

proc jstr*(j: JsonNode; k: string): string =
  if j != nil and j.kind == JObject and j.hasKey(k) and j[k].kind == JString: j[k].str else: ""

proc valueText*(v: JsonNode): string =
  ## A recorded value as the card shows it.
  if v == nil: return ""
  case v.kind
  of JString: v.str
  of JNull: ""
  of JBool: (if v.bval: "yes" else: "no")
  of JInt, JFloat: $v
  of JArray:
    var parts: seq[string] = @[]
    for e in v: parts.add valueText(e)
    parts.join(", ")
  of JObject: $v

proc wrapText*(text: string; width: int): seq[string] =
  ## `text` cut into rows of at most `width` cells (paragraphs kept).
  let w = max(8, width)
  for para in text.replace("\t", "    ").splitLines:
    var row = ""
    var used = 0
    for ch in para.runes:
      let s = $ch
      let cw = displayWidth(s)
      if used + cw > w:
        result.add row
        row = ""
        used = 0
      row.add s
      used += cw
    result.add row
  if result.len == 0: result.add ""

proc banner*(text: string; bg: string): Line =
  @[Seg(text: " " & text & " ", style: TextStyle(bg: bg, fg: "bright_white", bold: true))]

proc fullBanner*(text, bg: string; width: int): Line =
  ## A status row across the whole width in `bg`.
  let w = max(10, width)
  var t = " " & text
  if displayWidth(t) < w: t.add spaces(w - displayWidth(t))
  @[Seg(text: t, style: TextStyle(bg: bg, fg: "bright_white", bold: true))]

proc cardLines*(title: string; rows: seq[(string, string)]; width: int): seq[Line] =
  ## A framed card: `┏━ title`, one `┃ label  value` row per value (wrapped),
  ## `┗━`.
  let w = max(30, width - 2)
  let frame = TextStyle(fg: "bright_green", bold: true)
  result.add @[Seg(text: " ┏━ ", style: frame), Seg(text: title, style: TextStyle(fg: "bright_white", bold: true)),
               Seg(text: " " & repeat("━", max(2, w - displayWidth(title) - 5)), style: frame)]
  var labelW = 0
  for (l, _) in rows: labelW = max(labelW, displayWidth(l))
  for (label, value) in rows:
    let shown = if value.strip.len > 0: value else: "—"
    let lines = wrapText(shown, w - labelW - 6)
    for i, l in lines:
      let lab = if i == 0: label & spaces(labelW - displayWidth(label)) else: spaces(labelW)
      result.add @[Seg(text: " ┃ ", style: frame), Seg(text: lab, style: TextStyle(fg: Muted, bold: true)),
                   Seg(text: "  " & l, style: TextStyle(fg: "bright_white"))]
  result.add @[Seg(text: " ┗" & repeat("━", max(2, w - 2)), style: frame)]
  result.add @[]

proc answerRows*(rec: JsonNode): seq[(string, string)] =
  ## The Recorded Answer card's rows: the choice, the other answer, the
  ## comments, any other field, then who, when and the delivery.
  let a = rec{"answer"}
  let resp = if a != nil and a.kind == JObject: a{"response"} else: nil
  var seen = initHashSet[string]()
  if resp != nil and resp.kind == JObject:
    for (key, label) in [("answer", "Choice"), ("selectedOptions", "Choice"), ("text", "Answer"),
                         ("confirmed", "Confirmed"), ("acknowledged", "Acknowledged"),
                         ("answer_other", "Other answer"), ("comment", "Page comment")]:
      if resp.hasKey(key):
        result.add (label, valueText(resp[key]))
        seen.incl key
    for k, v in resp:
      if k notin seen: result.add (k, valueText(v))
  elif resp != nil and resp.kind != JNull:
    result.add ("Answer", valueText(resp))
  let comment = if a != nil and a.kind == JObject: a{"comment"}.getStr else: ""
  if comment.strip.len > 0: result.add ("Comment", comment)
  if result.len == 0: result.add ("Answer", "(no answer recorded)")
  var who = rec.jstr("surface")
  if rec.jstr("answered_by").len > 0: who = rec.jstr("answered_by") & (if who.len > 0: " · " & who else: "")
  result.add ("Answered", localTime(rec.jstr("answered_at")) & (if who.len > 0: "  (" & who & ")" else: ""))
  let d = rec{"delivery"}
  if d != nil and d.kind == JObject:
    let st = d.jstr("status")
    let text = case st
               of "delivered": "✓ delivered " & localTime(d.jstr("at"))
               of "failed": "⚠ FAILED " & localTime(d.jstr("at"))
               else: "not recorded yet"
    result.add ("Delivery", text & (if d.jstr("detail").len > 0: " — " & d.jstr("detail") else: ""))

type RecordView* = object
  ## What a read-only terminal view of a question that is not pending shows.
  banner*: Line                  ## the state's row under the title
  lead*: seq[Line]               ## above the page: the card
  values*: JsonNode              ## the recorded values the page is filled with; nil: its defaults
  why*: string                   ## what a refused Send, message or priority key says

proc recordView*(rec: JsonNode; width: int; mine = false; hasPage = true): RecordView =
  ## The banner, card and refusal of an answered, withdrawn or triage
  ## record (`status`); empty for any other. `mine`: this surface sent the
  ## answer. `hasPage`: the question's page is shown below the card.
  case rec.jstr("status")
  of "answered":
    let surface = rec.jstr("surface")
    let head = (if mine: "✓ ANSWERED from this pane" else: "✓ ALREADY ANSWERED") & " · " &
               localTime(rec.jstr("answered_at")) & (if surface.len > 0: " (" & surface & ")" else: "")
    result.banner = fullBanner(head, AnsweredBg, width)
    result.lead = cardLines("Recorded Answer", answerRows(rec), width)
    let a = rec{"answer"}
    if a != nil and a.kind == JObject:
      result.values = (if a{"values"} != nil and a["values"].kind == JObject: a["values"]
                       elif a{"response"} != nil and a["response"].kind == JObject: a["response"]
                       else: nil)
    result.why = "This question is already answered; the recorded answer is above."
    if hasPage:
      result.lead.add plainLine(" The question, as it was answered:", TextStyle(fg: Muted, bold: true))
      result.lead.add @[]
  of "withdrawn":
    result.banner = fullBanner("⊘ WITHDRAWN" & (if rec.jstr("withdrawn_at").len > 0:
                                 " · " & localTime(rec.jstr("withdrawn_at")) else: "") &
                               " — its asker took it back; nothing can be sent", WithdrawnBg, width)
    var rows = @[("Withdrawn", localTime(rec.jstr("withdrawn_at")))]
    if rec.jstr("withdrawn_note").len > 0: rows.add ("Note", rec.jstr("withdrawn_note"))
    if rec.jstr("asker").len > 0: rows.add ("Asker", rec.jstr("asker"))
    result.lead = cardLines("Withdrawn", rows, width)
    result.why = "This question was withdrawn by its asker; nothing can be sent."
  of "triage":
    result.banner = fullBanner("IN TRIAGE — with its manager, not in the operator's queue", WithdrawnBg, width)
    result.why = "This question is with its manager (triage), not in your queue."
  else: discard
