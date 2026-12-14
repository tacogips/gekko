# AppKit text input verification

Run `mise run test:ime` with the pinned Raven submodule. The 26 tests
include direct selector dispatch on an NSView, reentrant callbacks and
Unicode boundary cases. Raven audited 152 theorems in `Range.lean`.
The replay driver checked the fourth-payload regression and 100 sampled
traces with up to 60 steps at seed 12345. Real input source interaction
remains a separate manual check.

## `boundary_test.odin` (10 tests; the 26 total is 15 session + 10 boundary + 1 native)

| Test | Kind | What it pins |
| --- | --- | --- |
| `test_differential_against_utf16_oracle` | differential | An independent UTF-16 oracle (`[]u16` documents, unit ranges, no byte tables) and the production byte session get the same seeded stream of 400 mark/insert/unmark/cancel steps over 8 seeds. Payloads include empty, kana, emoji, combining mark, NUL and U+FFFD. Ranges mix valid, past-end, unsigned-max, wrapping-length and NSNotFound choices. After every step they must agree on acceptance, text, selection, mark, rollback and notification count. |
| `test_not_found_versus_unsigned_maximum` | boundary | Signed-max NSNotFound ignores its length and means missing. Unsigned max and `NOT_FOUND+1` are out of bounds. Rejections leave text, selection, mark and callback count unchanged. |
| `test_range_limits_and_wrapping` | boundary | End caret `{U,0}` is valid. `{U,1}`, `{U+1,0}` and lengths of `max(uint)`/`max-1` are rejected. Whole-document and empty-document edges. |
| `test_surrogate_interior_is_rejected_everywhere` | boundary | Unit 2 inside `😀` is rejected as start and end for replacement, substring and rect. Payload-relative selections that split a pair are rejected. |
| `test_substring_limits` | boundary | Valid spans, plus empty, end-caret, past-end, wrapping and missing spans all fail with `MISSING`. |
| `test_first_rect_limits` | boundary | Aligned prefix rules (empty prefix of a nonempty request, past the request, emoji interior), hook failure, and non-finite or negative geometry. Zero-size rect is accepted. The guard is released. |
| `test_hit_limits` | boundary | Hit offsets: negative, emoji interior and past-end are rejected. NaN/inf points are rejected. Hook failure is rejected. |
| `test_initial_selection_boundaries` | boundary | Init rejects unaligned, reversed, negative and past-end selections, hard breaks and malformed UTF-8. A failed init leaves the session uninitialized. Double init is `Bound`. Repeated destroy is harmless. |
| `test_utf16_conversion_boundaries` | boundary | Lone/misordered surrogates are rejected in every position. NUL, U+FFFD, U+FFFF and combining marks survive. The `MAX_TEXT_BYTES+1` unit input is refused up front. The byte cap is crossed exactly by a 4-byte scalar. |
| `test_utf16_conversion_matches_core_encoder` | differential | Every BMP scalar except hard breaks and surrogates, and every 251st supplementary scalar plus the extremes, is converted by `utf16_to_utf8` and compared byte for byte with `core:unicode/utf8.encode_rune`. Each result round-trips through `utf8_to_utf16`. |

## Contract tests carried over

`session_test.odin` (Japanese preedit, unmark/cancel, cat/dog, empty mark/commit, retargeting,
same-text reselection, emoji/combining/NUL/U+FFFD, invalid ranges, allocation-failure injection,
re-entrancy, commands, rects, hits, conversion) and `appkit_test.odin` (native selector dispatch
on windowless views with `interpretKeyEvents:` overridden) came from earlier rounds. Round 2
extended both (see `implementation.md`) and both extensions passed.

## Model checking

TLC exhausted the composition model with 6,189 distinct states, an empty
queue and no invariant violations. Review findings on callback re-entry
are separate from the bounded composition model.
