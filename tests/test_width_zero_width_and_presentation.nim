## test_width_zero_width_and_presentation
##
## The single-rune and single-cluster width rules of
## `isonim_tui/text/width` that the corpus suites do not pin:
##
##   * which runes take no cell on their own: C0 / DEL / C1 controls,
##     format characters (Prepend), combining marks, Hangul trailing jamo;
##   * `isClusterContinuation` -- which runes the compositor attaches to the
##     cell before them (combining marks, ZWJ, spacing marks, trailing
##     jamo) and which it drops (controls);
##   * presentation selectors: VS16 widens only an Extended_Pictographic
##     base, VS15 keeps an emoji base at text width even with a following
##     modifier, and an empty cluster is zero cells wide.
##
## Every assertion is made under both ambiguous-width policies where the
## answer must not depend on it. No mocks: the real width tables.

import unittest
import std/unicode

import isonim_tui/text/width

const Policies = [awNarrow, awWide]

suite "zero-width runes":
  test "test_controls_take_no_cell":
    for policy in Policies:
      for cp in [0x00, 0x01, 0x0A, 0x1B, 0x1F, 0x7F, 0x80, 0x85, 0x9E, 0x9F]:
        check displayWidth(Rune(cp), policy) == 0
      # The first printable runes on either side of the control ranges.
      check displayWidth(Rune(0x20), policy) == 1
      check displayWidth(Rune(0x7E), policy) == 1

  test "test_format_and_combining_runes_take_no_cell":
    for policy in Policies:
      check displayWidth(Rune(0x0600), policy) == 0 ## ARABIC NUMBER SIGN (Prepend, Cf)
      check displayWidth(Rune(0x0301), policy) == 0 ## COMBINING ACUTE (Extend)
      check displayWidth(Rune(0x200D), policy) == 0 ## ZWJ
      check displayWidth(Rune(0x11A8), policy) == 0 ## HANGUL JONGSEONG KIYEOK (T)

  test "test_hangul_syllable_from_jamo_is_one_wide_cluster":
    # L V T: one grapheme, as wide as the precomposed syllable.
    let jamo = "각"
    check graphemeClusterCount(jamo) == 1
    check displayWidth(jamo, awNarrow) == 2
    check displayWidth("각", awNarrow) == 2

suite "cluster continuation":
  test "test_runes_that_attach_to_the_cell_before":
    check isClusterContinuation(Rune(0x0301)) ## combining acute (Extend)
    check isClusterContinuation(Rune(0xFE0F)) ## VS16 (Extend)
    check isClusterContinuation(Rune(0x200D)) ## ZWJ
    check isClusterContinuation(Rune(0x0903)) ## DEVANAGARI SIGN VISARGA (SpacingMark)
    check isClusterContinuation(Rune(0x11A8)) ## Hangul trailing jamo (T)

  test "test_runes_that_start_a_cell_or_are_dropped":
    check not isClusterContinuation(Rune('a'.ord))
    check not isClusterContinuation(Rune(0x4E2D))
    check not isClusterContinuation(Rune(0x1F600))
    check not isClusterContinuation(Rune(0x1100)) ## Hangul leading jamo (L)
    for cp in [0x00, 0x09, 0x0A, 0x0D, 0x1B, 0x7F, 0x85, 0x9F]:
      check not isClusterContinuation(Rune(cp))

suite "rune-index cluster iterator":
  test "test_rune_clusters_are_contiguous_half_open_spans":
    # a, e + combining acute, a ZWJ family (5 runes), the JP flag (2 RIs), z
    let runes = [0x61'i32, 0x65, 0x0301, 0x1F468, 0x200D, 0x1F469, 0x200D,
                 0x1F467, 0x1F1EF, 0x1F1F5, 0x7A]
    var spans: seq[(int, int)] = @[]
    for span in graphemeClusters(runes):
      spans.add((span.start, span.stop))
    check spans == @[(0, 1), (1, 3), (3, 8), (8, 10), (10, 11)]

  test "test_rune_clusters_of_one_and_zero_runes":
    var spans: seq[(int, int)] = @[]
    for span in graphemeClusters([0x4E2D'i32]):
      spans.add((span.start, span.stop))
    check spans == @[(0, 1)]
    var none = 0
    for _ in graphemeClusters(newSeq[int32]()):
      inc none
    check none == 0

suite "presentation selectors":
  test "test_vs16_widens_only_a_pictographic_base":
    for policy in Policies:
      check clusterDisplayWidth("✈️", policy) == 2 ## ✈️
      check clusterDisplayWidth("A️", policy) == 1
      check clusterDisplayWidth("中️", policy) == 2 ## already wide
      check displayWidth("A️", policy) == 1

  test "test_vs15_keeps_a_pictographic_base_at_text_width":
    for policy in Policies:
      check clusterDisplayWidth("✈︎", policy) == 1
      check displayWidth("✈︎", policy) == 1
      check graphemeClusterCount("✈︎") == 1
      # A pictographic base with any other continuation is drawn as emoji.
      check clusterDisplayWidth("✈‍", policy) == 2

  test "test_empty_cluster_and_string_are_zero_wide":
    for policy in Policies:
      check clusterDisplayWidth("", policy) == 0
      check displayWidth("", policy) == 0
    check clusterDisplayWidth("") == 0
    check graphemeClusterCount("") == 0
