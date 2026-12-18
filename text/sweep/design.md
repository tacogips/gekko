# Linear caret stop intersection

## Contract and ownership

Change only the sequential intersection in `text/index.odin` relative to
`9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9`. Keep the existing
`gekko_text` API and imports. No new package or framework is needed.
`caret_boundaries` and line construction both consume `caret_stop_units`.
Keep CF composed ranges, validation, length checks, glue classification,
`scalar_for_unit`, `rank_in` and random access conversions intact. Keep
font creation, shaping, measurement and visual positions out of
`caret_boundaries`. Logical order is increasing even for RTL text.

Borrow text, native offsets and the table unchanged for this call. Reject a
nil table with Bad_Input. Reject an empty units column, empty native list,
missing initial zero or wrong final total with Inconsistent_Ranges before
allocation. For a populated table trust successful `index_table_init` on
the same immutable text. Both callers construct this table and keep it live.
Strict validation and decoding give n scalars, n+1 entries in each column,
zero origins, exact byte and UTF-16 totals and strictly positive steps
(UTF-16 widths one or two). Counts and totals are bounded by the inclusive
2^24 byte limit, leaving room for the sentinel in Darwin int. Forged nonempty
tables and mismatched text are outside this contract. Never assume native
order, alignment or range at runtime.

Keep the existing allocator and failure precedence. Build `glue_allowed`
after header checks, defer its deletion, reserve the temporary output for
the native length, then scan. Return nil on any error. Release temporary
storage on every exit, including append or final copy allocation failure.
Propagate Allocation even when a later candidate would be invalid. Success
transfers an independent exact-length slice released once with the same
allocator. The caller owns input cleanup. Empty text has table and native
[0], and succeeds with one allocated zero.

## Cursor and proof

Start k at zero and prev at -1. For each u reject u <= prev before seeking.
While k < len(table.units) and table.units[k] < u, increment k. Reject
exhaustion before indexing again. Require table.units[k] == u before
reading allowed[k]. Update prev even on a glue exclusion. Append u only
when allowed[k], leaving k at the matching index. All scan failures due
to invalid offsets return Inconsistent_Ranges and discard partial output.
Use ordinary checked reads and short circuit guards. Compare signed values
directly without subtracting or incrementing an untrusted offset.

Every prefix before k is below the next requested unit. A hit preserves
this invariant by strict native order, and each increment skips only a
smaller prefix. Thus an exact witness cannot be skipped. A larger prefix
exposes a gap, including the interior of a supplementary scalar. A request
past the total can exhaust the column even with correct endpoints, as in
[0,6,5] for total 5. The cursor never retreats. With m requests there are
at most n+1 increments, at most m terminating checks and at most m output
writes. A successful scan ends at n. Intersection costs O(n+m) time and
constant extra cursor storage beyond the existing mask and output buffers.
No per-request rank lookup is needed.

`Gekko.Text.Sweep` imports the existing Caret and Index proofs. The Nat
model starts after signed/order checks, with a valid width list and arbitrary
scalar-indexed Boolean mask. `advances` consumes one remaining table slot
per increment. `scan` returns an optional list and actual increment count.
`linear` bounds the accumulated count even on failure. `reaches` proves
that any remaining witness is reached. `exact_lookup` equates the checked
cursor hit to equality at predecessor rank. `scan_iff` lifts this to a
suffix, and `success_iff` characterizes the complete sweep without assuming
alignment. `rejects_gap` and `rejects_surrogate` apply even to masked gaps.
`matches_rank` gives full list equality on valid native input.
`intersection`, `ordered` and `scalar_alignment` give membership in both
inputs, strict order and an exact UTF-16 to byte to UTF-16 round trip.
`endpoints` proves actual head and last with both endpoints supplied and
allowed. `empty` proves the singleton. Lean does not verify Odin memory,
signed guards, CF, decoding or glue classification.

## Differential checks and replay

Evaluate `Gekko.Text.Sweep.vectors` afresh against actual table construction
and production intersection. In order use empty, a😀b, e + U+0301 + x,
🇯🇵🇺🇸, abc and 😀 + U+0301. Supply all scalar prefixes for the first
four, [0,2,3] for abc and [0,1,3] for the last. Only the last row uses []
to encode nil with Inconsistent_Ranges. Require None on every other row.
Compare row counts, lengths, values and errors. Check all invalid classes
independently, including duplicates of masked offsets, negative and extreme
signed inputs, invalid endpoints and nil/empty tables. Inject allocator
failures at each allocation through success and measure leaks and bad frees.

Use `RAVEN_RUNNER=text/sweep/replay` with the pinned Raven Quint test,
safe, 100 traces, 60 steps, seed 12345. Dispatch only op and fixture arg.
Load builds the specified table and native list, performs header checks
and starts with an empty result. Fixture 0 is empty. Fixtures 1 through 10
use a😀 followed by U+0301 and b, whose prefix at scalar 2 is masked.
Fixtures 11 and 12 use nil and empty tables. A tick performs one production
comparison, advancing either the cursor or the native position, or rejecting.
Exhaustion is observed on the tick after the last increment. Failure clears
output while preserving the offending position and cursor. Done or failed
permits another load. Check every field after init and each action, including
partial units. Release resources on replacement, divergence and trace end.

Share the checked advance/hit/reject decision with production in index.odin
without changing exported ABI, for example via an internal inline procedure
used by the hot loop and a replay build of the same source. Verify terminal
results against the full production call too. Never derive decisions from
expected trace fields. Count actual increments in a test-only build and
assert the bound on dense, sparse and failing scans. Corrupt an observable
and require divergence at the changed step.

## Acceptance and timing

Run the outer verifier's package tests and importing consumer in debug and
speed modes. Compare every logical offset with line_stops for at least 100
independent cases including empty, NUL, Japanese, RTL, flags, ZWJ, modifiers,
combining marks and sparse stops. Require measured clean ownership before
printing SWEEP_EQUIVALENT cases=N leaks=0 bad_frees=0. Preserve the existing
boundary consumer. In an isolated copy require a clean pass, a specific
semantic mismatch after dropping a retained endpoint, then a restored pass.
Reject timeouts, build failures and unrelated diagnostics.

Use isolated original and candidate -o:speed builds with identical pinned
compiler, settings, machine, inputs and allocator. Preflight full equality
before warming both paths. Time intersection with tables and native lists
prepared outside the timer, separately from end-to-end caret_boundaries.
Consume results, check checksums and free consistently. Include long dense
ASCII and Japanese, emoji, combining sequences, short lines and sparse
native lists. Record sizes, batches, order and raw times for at least 15
alternating pairs per corpus and path. Report median and nearest-rank p95,
including regressions. Require lower intersection medians for both long dense
ASCII and Japanese. Draw no whole-editor conclusions. Keep evidence under
Raven home. check.py must handle empty or partial evidence and emit
CARET_SWEEP_OK once only after all its checks pass.
