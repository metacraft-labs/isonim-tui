## fasthtml/ask/priority.nim — a question's priority: its session's level,
## the asker's boost, and the queue order they give.
##
## Four levels, `low < normal < high < urgent`. A question's **session
## priority** is resolved, first match wins, from:
##
## 1. `session-priorities.json` `by_session[ah_session_id]`,
## 2. `session-priorities.json` `by_asker[asker]`,
## 3. its `request.json` `session_priority`,
## 4. `normal`.
##
## The asker may **boost** one question (`priority_boost`): its effective
## priority is one level above its session's, but a boost never reaches
## `urgent` — that level is the operator's alone. A boost on a `high`
## session leaves it `high` (still marked boosted, so it sorts before the
## session's unboosted questions); on an `urgent` one it does nothing.
##
## The queue is ordered by effective priority (highest first), then boosted
## first, then `created_at`, then id.

import std/[tables, options, strutils]
import ./store

type
  PrioritySource* = enum
    psBySession = "by_session", psByAsker = "by_asker", psRequest = "request",
    psDefault = "default"

  PriorityInfo* = object
    session*: Priority     ## the resolved session priority
    source*: PrioritySource
    boostRequested*: bool  ## `priority_boost` of request.json
    boostReason*: string
    effective*: Priority
    boosted*: bool         ## the boost applies (the session is not urgent)
    explanation*: string

proc label*(p: Priority): string =
  ## "Urgent", "High", "Normal", "Low".
  let s = $p
  s[0].toUpperAscii & s[1 .. ^1]

proc boostedLevel*(session: Priority): Priority =
  ## One level up, capped at `high`: a boost never makes a question urgent.
  case session
  of prLow: prNormal
  of prNormal, prHigh: prHigh
  of prUrgent: prUrgent

proc explain*(session, effective: Priority; boosted: bool; reason: string): string =
  ## The one-line explanation shown beside the priority, e.g.
  ## "High priority · boosted from normal: <reason>".
  result = label(effective) & " priority"
  if boosted:
    result.add " · boosted"
    if effective != session: result.add " from " & $session
    if reason.len > 0: result.add ": " & reason

proc resolve*(o: PriorityOverrides; req: Request): PriorityInfo =
  ## The priority of the question `req` under the overrides `o`.
  if req.ahSessionId.len > 0 and o.bySession.hasKey(req.ahSessionId):
    result.session = o.bySession[req.ahSessionId]
    result.source = psBySession
  elif req.asker.len > 0 and o.byAsker.hasKey(req.asker):
    result.session = o.byAsker[req.asker]
    result.source = psByAsker
  elif req.hasSessionPriority:
    result.session = req.sessionPriority
    result.source = psRequest
  else:
    result.session = prNormal
    result.source = psDefault
  result.boostRequested = req.priorityBoost
  result.boostReason = req.boostReason
  result.boosted = req.priorityBoost and result.session != prUrgent
  result.effective = if result.boosted: boostedLevel(result.session) else: result.session
  result.explanation = explain(result.session, result.effective, result.boosted, req.boostReason)

proc tag*(p: PriorityInfo): string =
  ## The terminal's compact tag: `[URGENT]`, `[HIGH+]`, `[HIGH]`, `[NORM+]`,
  ## `[LOW]`; "" for an unboosted normal question.
  case p.effective
  of prUrgent: "[URGENT]"
  of prHigh: (if p.boosted: "[HIGH+]" else: "[HIGH]")
  of prNormal: (if p.boosted: "[NORM+]" else: "")
  of prLow: "[LOW]"

proc rankCmp*(a, b: PriorityInfo; aCreated, bCreated, aId, bId: string): int =
  ## The queue order: effective priority descending, boosted first,
  ## `created_at` ascending, id ascending.
  result = cmp(ord(b.effective), ord(a.effective))
  if result == 0: result = cmp(ord(b.boosted), ord(a.boosted))
  if result == 0: result = cmp(aCreated, bCreated)
  if result == 0: result = cmp(aId, bId)

proc parseLevel*(s: string): Option[Priority] = parsePriority(s)
