## test_dictionary_reactive
##
## The dictionary example's list follows its ViewModel's query: typing into
## the search field filters the painted list as each character arrives, a
## query that matches nothing paints the "(no matches)" row, and a query set
## by the ViewModel's own action shows in the search field too. The word
## list is injected, so a test chooses the entries.
##
## MOCK POLICY (workspace rule: every mock justified in the header). The
## word list is replaced by a short list the test chooses (the ViewModel's
## `words` parameter, the seam it is written against). Keys are synthetic
## input at the harness boundary (`Pilot.focus` / `Pilot.typeText`), the
## one permitted fake; the renderer, compositor and cell grid are the real
## headless stack, and nothing here sleeps (every update is synchronous on
## the key).

import std/[strutils, tables, unittest]

import isonim_tui
import isonim_tui/testing/snapshot/plaintext as snapPlain
import ../examples/dictionary/dictionary

proc screenText(h: TerminalTestHarness): string =
  snapPlain.encodePlaintext(h.screenBuffer())

proc searchField(h: TerminalTestHarness): TerminalNode =
  ## The search `Input` (the only input widget on the screen).
  let found = findAll(h.root, proc(n: TerminalNode): bool =
    n.kind != tnkText and n.attributes.getOrDefault("data-widget") == "input")
  doAssert found.len == 1, "expected one input, found " & $found.len
  found[0]

const Words = @[
  ("harbour", "sheltered body of water"),
  ("lantern", "portable light"),
  ("quasar", "luminous active galactic nucleus")]

suite "dictionary: the list follows the query":

  test "typing filters the painted list":
    let h = newTerminalTestHarness(60, 20)
    discard mountDictionary(h, Words)
    h.flush()
    check "harbour" in screenText(h)
    check "lantern" in screenText(h)
    check "quasar" in screenText(h)
    let p = newPilot(h)
    p.focus(searchField(h))
    p.typeText("l")
    # "l": lantern, and the glosses "sheltered" and "luminous".
    check "harbour" in screenText(h)
    check "lantern" in screenText(h)
    check "quasar" in screenText(h)
    p.typeText("an")
    check "lantern" in screenText(h)
    check "harbour" notin screenText(h)
    check "quasar" notin screenText(h)
    h.dispose()

  test "a query that matches nothing paints (no matches)":
    let h = newTerminalTestHarness(60, 20)
    discard mountDictionary(h, Words)
    let p = newPilot(h)
    p.focus(searchField(h))
    p.typeText("zz")
    check "(no matches)" in screenText(h)
    check "lantern" notin screenText(h)
    h.dispose()

  test "a query set by the ViewModel shows in the field and the list":
    let h = newTerminalTestHarness(60, 20)
    let vm = mountDictionary(h, Words)
    vm.setQuery("quas")
    h.flush()
    let rows = screenText(h).splitLines()
    # The field's body row holds the query instead of the placeholder.
    check rows[1].startsWith("│quas ")
    check "quasar" in screenText(h)
    check "lantern" notin screenText(h)
    h.dispose()
