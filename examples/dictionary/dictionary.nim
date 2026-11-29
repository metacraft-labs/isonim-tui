## examples/dictionary/dictionary.nim — M27 demo: search-as-you-type
## dictionary with a hardcoded word list.
##
## Demonstrates:
##   * `Input` widget bound to a query signal
##   * Substring filtering against an injected word list (no network),
##     derived with a memo
##   * `ListView` rendering filtered matches, repainted as the query
##     changes
##
## The bundled word list is intentionally small (~30 entries) so the demo
## binary stays self-contained and the snapshot is stable. The ViewModel
## takes the list as a parameter (`WordList` by default), so a test, or
## any other host, can show its own entries.
##
## DM-M2: composition root uses the `ui(r):` DSL — see
## `docs/dsl-pattern.md`. Structural divs use `tdiv(class=...)`,
## widgets compose via the `w*` wrappers in
## `isonim_tui/dsl/widget_blocks`. The view is built once; the list and
## the search field are bound to the ViewModel with `createRenderEffect`.

import std/strutils
import isonim_tui
import isonim_tui/dsl/widget_blocks
import isonim/dsl/ui
import isonim/viewmodel
import isonim/core/[batch, computation, signals]

export viewmodel, signals, computation

# A hardcoded mini dictionary. Each entry is `(headword, gloss)`. The
# gloss is short so it fits inside the ListView label.
const WordList* = [
  ("aardvark",  "burrowing nocturnal mammal"),
  ("balloon",   "inflatable rubber bag"),
  ("cipher",    "encryption scheme"),
  ("delta",     "river mouth"),
  ("entropy",   "thermodynamic disorder"),
  ("forge",     "workshop with a hearth"),
  ("gauntlet",  "armoured glove"),
  ("harbour",   "sheltered body of water"),
  ("indigo",    "deep blue dye"),
  ("juniper",   "evergreen shrub"),
  ("kestrel",   "small falcon"),
  ("lantern",   "portable light"),
  ("meridian",  "great circle of longitude"),
  ("nebula",    "interstellar cloud"),
  ("orchid",    "flowering plant"),
  ("pyramid",   "polyhedral structure"),
  ("quasar",    "luminous active galactic nucleus"),
  ("relic",     "object from the past"),
  ("solstice",  "longest or shortest day"),
  ("tempest",   "violent storm"),
  ("umbra",     "fully shadowed region"),
  ("voyage",    "long journey"),
  ("wasabi",    "japanese horseradish"),
  ("xylem",     "water-conducting plant tissue"),
  ("yarrow",    "perennial herb"),
  ("zenith",    "highest point"),
  ("aurora",    "polar light display"),
  ("basalt",    "volcanic rock"),
  ("citadel",   "fortified place"),
  ("dahlia",    "tuberous flowering plant")]

# ----------------------------------------------------------------------------
# ViewModel
# ----------------------------------------------------------------------------

type
  Entry* = tuple[word, gloss: string]
    ## One dictionary entry: a headword and its short gloss.

  DictionaryVM* = ref object of ViewModel
    ## The dictionary screen's state. `query` is written only by
    ## `setQuery`; `results` is derived from it and the word list.
    words: seq[Entry]
    query*: Signal[string]
      ## The search text, as typed.
    results*: Memo[seq[Entry]]
      ## The entries whose headword or gloss contains the query, ignoring
      ## ASCII case, in word-list order; every entry for an empty query.

proc matches(words: openArray[Entry]; query: string): seq[Entry] =
  ## The entries of `words` that match `query` (see `results`).
  let lower = query.toLowerAscii
  for entry in words:
    if lower.len == 0 or entry.word.toLowerAscii.contains(lower) or
       entry.gloss.toLowerAscii.contains(lower):
      result.add entry

proc newDictionaryVM*(words: openArray[(string, string)] = WordList):
                     DictionaryVM =
  ## A dictionary over `words` (headword, gloss), with an empty query, in
  ## its own reactive root (`withViewModel`).
  var held: seq[Entry]
  for (word, gloss) in words: held.add (word: word, gloss: gloss)
  withViewModel proc(dispose: proc()): DictionaryVM =
    let vm = DictionaryVM(words: held, query: createSignal(""),
                          disposeProc: dispose)
    vm.results = createMemo(proc(): seq[Entry] =
      matches(vm.words, vm.query.val))
    vm

proc setQuery*(vm: DictionaryVM; q: string) =
  ## Search for `q`.
  vm.query.val = q

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

proc resultItems(results: seq[Entry]): seq[ListItem] =
  ## Build the ListView item list from `results`, with a sentinel
  ## "(no matches)" row when the query filters everything out.
  result = @[]
  for i, entry in results:
    result.add ListItem(id: "row" & $i,
                        label: entry.word & " — " & entry.gloss)
  if result.len == 0:
    result.add ListItem(id: "empty", label: "(no matches)")

proc makeQueryHandler(vm: DictionaryVM): proc(s: string) =
  ## Top-level factory so the closure captures `vm` cleanly when the
  ## handler is built inside a DSL block.
  result = proc(s: string) = vm.setQuery(s)

# ----------------------------------------------------------------------------
# Composition
# ----------------------------------------------------------------------------

proc buildDictionaryApp*(h: TerminalTestHarness; vm: DictionaryVM):
                        TerminalNode =
  ## The search field above the result list. The list follows
  ## `vm.results`; the field shows `vm.query` when the query was set by
  ## something other than typing (typing already shows in the field, so
  ## the field is left alone when it holds the query).
  let r = h.renderer
  let inputWidth = h.cols - 2
  let listWidth = h.cols - 2
  let listHeight = max(3, h.rows - 4)
  let field = newInput(r, value = vm.query.value, placeholder = "Search…",
                       width = inputWidth, border = bsRound,
                       onChange = makeQueryHandler(vm))
  let initial = untrack(proc(): seq[ListItem] = resultItems(vm.results.val))
  let list = newListView(r, items = initial, width = listWidth,
                         viewportHeight = listHeight, border = bsRound)
  createRenderEffect proc() =
    list.setItems(resultItems(vm.results.val))
  createRenderEffect proc() =
    let q = vm.query.val
    if field.value != q: field.setValue(q)

  result = ui(r):
    tdiv(class = "dictionary"):
      embedNode(field.node)
      embedNode(list.node)

proc mountDictionary*(h: TerminalTestHarness;
                      words: openArray[(string, string)] = WordList):
                     DictionaryVM =
  let vm = newDictionaryVM(words)
  h.mount(proc(r: TerminalRenderer): TerminalNode =
    discard r
    buildDictionaryApp(h, vm))
  vm

when isMainModule:
  let h = newTerminalTestHarness(60, 20)
  let vm = mountDictionary(h)
  echo "Dictionary mounted with ", vm.results.val.len, " entries."
  echo encodePlaintext(h.driver.buffer)
  h.dispose()
