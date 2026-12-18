# Caret positions on a borrowed Core Text line

## Call contract

Keep this API in `gekko_text` in Darwin-only `text/positions*.odin`. It shares
`Stop`, `Error`, the finite check and existing CoreText import with
`text/line.odin`. The directory `text/positions` holds the specification and
external checks. No new renderer, GPU handle, provider or foreign dependency
is needed. Keep lookup, validation and block machinery private. Expose only
the small deterministic accumulator operations also needed by external replay,
with explicit borrowing and no retained global state.

Proposed public operation (Odin signature)

```odin
caret_positions :: proc(line: CT.LineRef, units: []int,
                        allocator := context.allocator) -> ([]Stop, Error)
```

Borrow the already shaped immutable line and input for this call only. Read
`CT.LineGetStringRange` once. For parent range [b,b+n), accept strictly
increasing **line-local** UTF-16 boundaries in [0,n], including sparse subsets
and either endpoint. Thus for [50,54) and requests [0,1,3,4], query parent
50,51,53,54 and return 0,1,3,4. Do not subtract b from point coordinates.
Legal cluster selection is the caller's responsibility. A line alone cannot
recover original UTF-8 offsets. Public results use zero for the unavailable
byte field, explicitly documented, and the caller joins its byte table by
ordinal. Gekko uses the same private fill routine with its own byte mapping.
No extra CFString, font, attributed string, typesetter or CTLine.

* Reject nil line, negative, repeated, descending or out-of-line requests
  with `.Bad_Input`. Reject negative native range components (including
  kCFNotFound) as `.Inconsistent_Ranges`. Check representability before
  casts, n ≤ maxIndex − b before addition, and count ≤ maxInt / element
  size before allocation or byte arithmetic. Representational failure is
  `.Too_Large`. Use the smaller relevant signed limit. Validate before
  allocation. Empty request on a valid line succeeds with nil. For a real
  zero-length CTLine use direct lookup at its sole possible boundary.
* Return a private exact-length slice on success, caller deletes once with
  the same live allocator. Required output allocation failure is
  `.Allocation`. On every error release all owned storage and return nil.
  Never retain or release the borrowed line. Treat scratch as optional,
  using direct lookup on scratch size overflow or allocation failure.
  Preserve the old required allocation count in Gekko. Prefer storing the
  two side values and presence/duplicate flags temporarily in unpublished
  Stop storage when practical, otherwise use at most one array of slots.
* In `build_stops` keep the existing empty path (one allocated zero Stop,
  no CTLine), native boundaries, glue intersection, scalar alignment and
  ownership. Supply origin zero and total16 for the existing whole line.
  Retain `scalar_for_unit` and `table.bytes[k]` for every stop, including
  the terminal sentinel. Preserve `.Inconsistent_Ranges` for a failed
  mapping. Stage all fields privately and assign `line.stops` once after
  final success. Leave deferred cleanup, `ready`, UTF-8 validation, hard
  break rejection and the shaping-free `caret_boundaries` unchanged.
  Borrowed typesetter lines may contain breaks even though line_init
  rejects them. No change to the index sweep.

## One pass over visual events

Start with direct lookup for fewer than 32 requests, tiny lines or unavailable
enumeration. Tune the crossover from paired evidence. For eligible long rows
enumerate exactly once. The SDK's `CoreText/CTLine.h` describes visual
left-to-right callback order and logical leading edges. Use its macOS 10.11+
`CTLineEnumerateCaretOffsets` block ABI. Check the pinned Odin
`core:sys/darwin/Foundation/Foundation_extras_block.odin` and use
`intrinsics.objc_block` with the full signature or the matching stack
literal layout (stack isa, flags, reserved, C invoke, descriptor with literal
size, captured pointer). The zero/one-parameter Foundation helpers do not
match. C invoke takes the hidden block pointer followed by double, signed
CFIndex, C bool and pointer to C bool, returning void. Use a stable stack
capture referencing the preallocated accumulator through synchronous return.
No escaping, copying, asynchronous dispatch, allocation, logging, panic,
Odin context dependency or scalar queries inside invoke. Leave stop false
and consume the entire stream, even after apparent coverage.

1. Begin with two absent sides per request and a clear invalid-stream flag.
   If index i is outside [b,b+n) or x is nonfinite, set the sticky flag,
   ignore that event and continue. Check signed values before subtraction.
   For leading use u = i − b, for trailing u = (i − b) + 1. The last
   UTF-16 unit of a surrogate pair therefore projects to its end. Never
   advance by scalar width or guess an index from callback ordinal.
2. Match **only exact** requested u. For contiguous requests, checked
   subtraction from the first key gives the slot. Otherwise use lower bound
   with overflow-safe midpoint and equality check. Ignore other legal
   events. No array indexed by parent length. Store the first x for its
   logical side. A second event on that side permanently marks duplicate,
   even with identical bits. Maintain both sides independently. The per-side
   state represents zero, exactly one, or at least two hits by induction
   on each append. Never assign primary by arrival order.
3. Only after return, visit requests in input order. Accept exactly when
   the stream is valid, the boundary is strictly interior, both sides are
   singletons with identical finite f64 bits and the line class supports
   the incident-edge assumptions below. Publish that value twice. Otherwise
   issue one `CT.LineGetOffsetForStringIndex(line, b+u, &secondary)`
   with zero-initialized secondary, preserving native order and both values
   unrounded. This includes endpoints, absent or duplicate sides, differing
   signed zeros, conflicts of any magnitude and unsupported cases. A bad
   stream invalidates the entire fast path. No blanket second lookup pass
   on ordinary supported rows. Nonfinite direct result in either field
   aborts with `.Native`. As before a finite zero is valid.
4. Set `has_secondary = abs(s - p) > 1e-6` in both paths. Never use this
   threshold to merge coordinates. At a bidi split the scalar pair may be
   (8.90,28.23) at two distinct indices. Sorting by x or discarding the
   secondary changes hit testing.

For m requests and e callbacks the dense path takes O(e+m) local work,
the sparse path O(e log(m+1)+m), plus at most m native scalar calls.
Scratch is O(m). The callback has bounded search, no retries, and no event
counter that could overflow. Completion assumes the synchronous native
enumerator returns after finitely many events. Finish advances one request
per iteration or exits on error. No output is observable while collecting.

## What the proof establishes

`Positions.lean` uses Nat after signed checks and exact finite bit tokens
for x. `leading_at`, `trailing_at` and `projected_safe` give both inverse
witnesses and the parent equation with a machine limit. `hit_iff` ties
membership to a real event of the right side and key. `coverage` characterizes
acceptance in both directions, counting duplicates. `reordered` allows any
permutation. Lists specify multiplicity, they are never materialized in the
callback. Model an invalid or disabled stream by passing the empty event
list for resolution.

For each covered stop assume the emitted logical leading coordinates belong
to the following character's leading edge and trailing coordinates to the
preceding character's trailing edge. Assume direct lookup returns these two
incident coordinates in either order, repeating a single caret. These are
local hypotheses in `Incident`, with no completeness, monotonicity or primary
ordering premise. The SDK discussion alone does not establish them for all
shaping, truncation, synthetic runs or OS versions. Restrict the fast path to
ordinary horizontal source-backed lines. Use direct lookup for known
unsupported geometry or synthetic mappings, and narrow eligibility on any
native counterexample. Check run ranges against the parent interval and
reject unsupported transforms or mappings conservatively. A lone pair of
agreeing but misindexed events cannot be detected by equality alone.

`accepted` derives the unique ordered answer from both witnesses.
`fallback` needs no native hypothesis and preserves direct failure too.
`correspondence` proves whole-row equality with direct lookup including
errors. `order` and `published_order` retain the exact key list (both byte
and unit), hence every strict ordering it already had. `atomic_failure`
characterizes rejection of the batch. Equal pairs imply the same deterministic
flag. The proof does not verify the compiler, FFI, allocator, finite check,
byte table, eligibility test or Core Text itself.

## Replay and independent gates

`positions.qnt` fixes parent [5,10), local requests [1,3]. Decode input
`eventId` by this table, independently of the expected outputs.

| id | parent | side | x |
|---|---|---|---|
|0|6|leading|10|
|1|5|trailing|10|
|2|8|leading|30|
|3|7|trailing|20|
|4|6|leading|11|
|5|9|leading|40|
|6|6|trailing|12|
|7|10|leading|50|

On init/reset clear the real collector. On push dispatch the decoded event
through the production transition. Finish via the production resolver with
a fixture scalar provider returning (10,10) at 6 and (20,30) at 8, injecting
a nonfinite result at 8 on fault. Record actual queried parent keys and
published rows. Compare every observable after every action, including
empty output on failure and before finish. Encode absent and duplicate
as −1 and −2 only for trace comparison. History is driver input history,
never production storage. The invariant independently counts event IDs
and checks fixed oracle rows. Each push decreases the remaining eight-event
budget, then only finish is enabled, followed by reset. This bound is for
simulation only. Run the three named tests and verify.py's production replay
(100 traces, 60 steps, seed 12345). Keep failing ITF and seed under
`.raven`. Simulation alone does not check Odin.

Follow `.riela/workflows/caret-positions/verify.py` unchanged. In both none
and speed exercise at least 100 independent external cases with tracked
allocations and exact success marker. Compare **every** row against direct
calls on the same line, both f64 values, flag, parent/local conversion and
Gekko byte offsets against independent UTF-8 prefixes. Compare integrated
line_stops as well as public results. Include nonzero origins, sparse and
dense subsets, supplementary tails, styled and fallback runs, Arabic,
Hebrew, mixed directions, digits, ZWJ, flags, combining marks, ligatures,
tabs, hard breaks, CJK, trailing spaces and attachments. Repeat motifs past
the fast threshold. Include empty, tiny, malformed, overflow, allocator
failure at each site, borrowed lifetime, poisoned stream and late failure.
Preserve text and original boundary consumer gates.

Use check.py's private evidence directory. Alternate paired direct/batch
order after warmup on identical pre-shaped lines at 32, 256, 1024 and 4096
UTF-16 units for ASCII, Japanese and mixed direction. Include lookup,
scratch and comparable output work, exclude shaping. Save raw samples,
medians, p95 tails, actual fallback calls and scratch allocations via test
instrumentation only. Require repeatable long plain row wins and report
regressions without extrapolating to frame time. Independently establish
clean passing baselines, targeted assertion failures and restored passes
for wrong parent index, lost secondary and premature publication. Reject
build failures, unrelated diagnostics, timeouts or incomplete logs. Emit
the workflow success marker once only after all controls pass.
