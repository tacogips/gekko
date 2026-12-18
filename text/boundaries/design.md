# Native caret boundaries without shaping

## Public contract

Add one Darwin procedure to package `gekko_text` in `text/boundaries.odin`.

```odin
caret_boundaries :: proc(
    text: string,
    allocator := context.allocator,
) -> (units: []int, err: Error)
```

The input is borrowed for the synchronous call. Success transfers one independent
slice of logical UTF-16 offsets to the caller. Keep the allocator alive through
`delete(units, allocator)` and release the original slice exactly once. Another
call cannot invalidate it. Failure returns nil and retains nothing. The slice
contains neither byte indices nor visual positions. RTL text has the same
increasing logical order. Empty input returns an allocated single zero.

For example, a caller importing the text package as `gt` can enumerate candidate
ranges before styling rows in native_segment_begin.

```odin
units, err := gt.caret_boundaries(segment, alloc)
if err != .None {
    return err
}
defer delete(units, alloc)
for i in 1 ..< len(units) {
    start, end := units[i-1], units[i]
    visit_range(start, end-start) // UTF-16 location and length
}
```

For `"a😀b"` the result is `[0,1,3,4]`. For `"e\u0301x"` it is
`[0,2,3]`. Empty input yields no ranges. Any consumer retaining offsets past
the defer must copy them or take over the slice and its release.

## Implementation and equivalence

Keep the existing package so private Darwin helpers remain private. Retain
Core Foundation and the package's existing renderer dependencies. Add no
font, Core Text, GPU or app dependency to this path. Leave line_init,
build_stops, line_stops and all existing helpers and renderers unchanged.

1. Initialize a local Index_Table with index_table_init and the caller allocator.
   It runs validate_line_text first. The byte limit is inclusive at 2^24.
   Reject longer input as Too_Large before decoding. Propagate Invalid_UTF8
   or Hard_Break at the first offending scalar. LF, VT, FF, CR, NEL, LS and PS
   are breaks. Embedded NUL and encoded U+FFFD are valid. Defer index_table_destroy.
   Scalar count and UTF-16 total are bounded by byte length and fit Darwin int.
2. Use cf_string_from_utf8 with the original explicit byte length. Return Native
   on nil, otherwise defer release. Require CF.StringGetLength equal to the
   final table.units entry or return Inconsistent_Ranges.
3. Call native_boundaries with that total and allocator. Defer deletion of the
   successful slice. Its contiguous positive ranges must cover the whole line.
   For zero length it emits only zero without a range query.
4. Return caret_stop_units directly with the same text, table, native slice
   and allocator. This checks endpoints, strict order and exact scalar starts
   before accepting offsets. Even a disallowed misaligned candidate fails
   with Inconsistent_Ranges. Propagate every helper error including Allocation.
   Each helper owns its partial work until success. Defers unwind in reverse
   order even when the final result allocation fails.

For the same validated text and stable native segmentation, successful
nonempty line_init uses these very candidates and this filter. build_stops
writes each retained unit unchanged into one Stop before exposing the slice.
Its additional font, metrics and position work can fail independently.
Its empty branch produces one zero Stop. Thus when both succeed the entire
sequence equals the utf16_offset projection of line_stops. The new path
still pays for validation, prefix tables, CF segmentation, glue and binary
searches. Styled layout still shapes and measures rows separately.

## Proof and differential boundary

Caret.lean imports text.Index. Assume valid scalar widths, exact decoding,
a matching rank implementation and a successful native partition giving a
strict list from zero to the total with each entry a scalar prefix. The glue
mask is indexed by scalar number, true at both ends. Its interior is arbitrary,
so the proof applies to the current extender, post-ZWJ and regional pair rules
without assuming a particular Unicode version. The intersection theorem uses
an existential scalar witness independent of the rank lookup. at_scalar gives
the converse directly for any valid index. ordered, extremes, bounded, empty
and scalar_alignment establish strict order, actual first and last entries,
bounds, the singleton case and exact byte round trips. no_surrogate_split
excludes the middle of every width-two step. These theorems cover the
successful filter. Native behavior, glue classification, error handling,
memory and Odin correspondence require executable checks.

Evaluate `Gekko.Text.Caret.vectors` with Lean in a fresh verification run.
Compare every row and length against real index_table_init and caret_stop_units
on empty, a😀b, decomposed e + U+0301 + x, 🇯🇵🇺🇸 and abc in order. Supply all
scalar prefixes for the first four and [0,2,3] for abc. The synthetic lists
distinguish glue exclusion from native omission. Reject missing or extra rows.
Also compare the public API with real native segmentation independently.

## Replay and regression plan

boundary.qnt models a consumer slot. Dispatch only op, arg and failAlloc.
Use the exact byte fixtures in the model header, including raw 0xff for 4,
U+000A for 5, U+0000 between a and b for 6 and 🇯🇵 for 7. Construct fixture
storage outside the tracked allocator. On load free any owned result, call
caret_boundaries and retain the returned slice. A fault rejects the first
allocation. On read inspect the retained slice. On clear release it if present
and reset the error. Reset fault injection before cleanup. Count actual calls,
successes and result releases. Derive owner from successful input and live
from outstanding tracked blocks. Compare every field including the full units
list after init and each action. Reject bad frees immediately and release the
last result even on divergence. Require zero outstanding blocks at trace end.
Run safe for 100 traces of 60 transitions with seed 12345 through Raven and
the production replay driver. Corrupt an observable in a valid trace and
require rejection at that step for that field.

Exercise the validation matrix above, exact and over-limit lengths, malformed
ranges and allocator failure at every allocation and resize through success.
Include a long input that grows the native list. Check nil on failure, input
mutation after return, concurrent ownership of two results, cleanup and reuse.
Track leaks and bad frees throughout. In an importing consumer compare counts
and every offset with a freshly initialized uniform line for empty, NUL,
kana with combining dakuten, emoji modifiers, ZWJ families, variation selectors,
flags, RTL, mixed scripts, ligatures and at least 100 generated combinations.
Require debug and speed passes. Emit CARET_EQUIVALENT cases=N leaks=0 bad_frees=0
once after successful assertions and cleanup.

Inspect the call path and enforce it with an executable guard against shaping,
font creation and per-stop position queries, including indirect helper calls.
Use a fresh isolated semantic mutation such as dropping the final returned
unit. Require original pass, the specific length mismatch, and restored pass.
Build errors and unrelated failures invalidate the control.

## Measurement

Use one optimized native binary on one machine with fixed inputs, font and
size for the uniform baseline. Preflight complete equality for every corpus.
Warm each path separately. Measure at least 11 pairs per corpus, alternating
which runs first. Use identical batch counts within each pair. Time creation,
all allocations, consumption of every UTF-16 offset into an observable checksum
and destruction on both sides. Compare checksums and keep assertions outside
the timed loops where possible. Include 4096 ASCII characters, long Japanese
and mixed grapheme lines. Report corpus sizes, batches, order, raw times,
medians, nearest-rank p95 and baseline/new median ratios. Require a strictly
lower new median for ASCII and Japanese. These ratios apply only to boundary
collection. Record relative evidence paths and print CARET_BOUNDARIES_OK only
after all check.py gates succeed.
