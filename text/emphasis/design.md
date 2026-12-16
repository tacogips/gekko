# Inline emphasis on one shaped line

A terminal or editor supplies display-byte ranges after expansion and wrapping. Gekko owns ink placement. The caller owns ANSI interpretation, document state, selection policy and widgets. Target macOS AppKit and Metal with Odin dev-2026-12.

## Public contract

Add these declarations in package `gekko_text` under `text/`.

```odin
Emphasis :: enum u8 { Oblique, Bold }
Emphasis_Flags :: bit_set[Emphasis; u8]
Emphasis_Run :: struct {
    from, to: int,
    rgba: [4]f32,
    flags: Emphasis_Flags,
}

rasterize_emphasized :: proc(
    bm: ^Bitmap, line: ^Line, rgba: [4]f32, runs: []Emphasis_Run,
    scale: [2]f64, allocator := context.allocator,
) -> Error
```

The default is upright, regular, straight RGBA. Each record replaces all four components and both flags over half-open UTF-8 bytes of the exact `line.text`. One stream expresses gaps, color alone, oblique, bold and both together. Callers combine intersecting intentions into disjoint records first. Adjacent records may agree. A transparent override suppresses its own ink, leaving any neighboring overhang visible.

Keep `Color_Run` exactly as declared. In particular `styled_runs_from_stops` in `styled_test.odin` uses three positional fields. Keep `rasterize`, `rasterize_styled`, their probes and the ordinary sprite API source compatible. The label path in `scene_paint/paint.odin` continues calling `rasterize`. No new shaping, font selection, line mutation, layout metric, texture format or shader.

## Ordered decisions and ownership

Borrow an initialized, stable Line and immutable records for this synchronous call. The caller serializes access and supplies a distinct zero or destroyed Bitmap. Passing a live owner as output violates the precondition. Never shallow-copy the Line. Validate before native work or allocation. The first failure in this order wins.

1. Nil output gives `.Bad_Input`. Zero the destination. Nil line gives `.Bad_Input`, then an unready or destroyed line gives `.Not_Ready`. Nil or empty runs may delegate immediately to `rasterize`, which implements these same checks and validates default and scale.
2. Require finite default and record components in [0,1], record count at most `len(line.table.bytes)-1`, and only raw flag bits 0 and 1 (mask 3). Check the underlying byte, including forged values. In input order require `0 <= from < to <= len(line.text)`, previous end ≤ start and exact membership of both endpoints in the scalar byte prefixes, including the final sentinel. Compare signed values before arithmetic, narrowing or indexing. Require both scales finite in (0,64]. Any violation gives `.Bad_Input`, even in an invisible, collapsed or final record. No valid nonempty stream exists on empty text.
3. Summarize projected nonempty segments and intervening default gaps without allocating. Empty text or no positive effective alpha returns `.None` with only allocator and scale set, no measurement, pixels, scratch or draws. Whitespace with visible style retains ordinary typographic extent. Ignore flags on transparent and collapsed intervals. If no visible segment has flags, execute the identical styled decisions for the same RGBA ranges, including uniform delegation to `rasterize`. Require exact pixels, signed bearings, scale, stride and dimensions. With visible emphasis even a single uniform color needs the emphasized path. Derive padding from the union of flags on visible projected segments. This can conservatively include spaces or a stop without a separate glyph.
4. On the emphasized path require the native line, DeviceRGB space and measurement context. Missing native objects, invalid native measurements or negative native counts give `.Native`. Check geometry below before allocating pixels. Preflight the borrowed run array and each run in order, checking counts and the index scratch cap. Bound failures give `.Too_Large`. Allocate one zeroed destination, then create its context. A failed Odin allocation gives `.Allocation`, a failed native creation gives `.Native`. During traversal request optional copy storage before mapping that run. Impossible source mappings give `.Inconsistent_Ranges` at the first offending glyph. No speculative checks for later failures. Retain legacy error order on delegated paths.
5. Build in a local zero Bitmap. Release the measurement context after measuring, drawing context after flush and before freeing backing bytes, and space after contexts. Balance every Create/Copy on every exit. Get references and index pointers stay borrowed from the live line. Use the supplied allocator for pixels and scratch, defer scratch deletion even after late errors, destroy partial bitmap on failure and move ownership to the output only on success. Earlier private draws never escape. No retained record pointers, cache or asynchronous cleanup.

The allocator lives through `bitmap_destroy`. Input storage and line can die on return. A visible bitmap needs one synchronous `upload`, then may be destroyed. Keep the sprite, painter and device live until command completion and release in that order. Empty sprites remain textureless. Preserve snapped pen, signed offsets, stale-scale rejection, clip and batching with one ordinary Draw through `encode` or `encode_composite`.

## From source units to spans

`make_ct_line` already sets foreground from context. Use its original CTLine, fallback fonts, glyph order, advances, kerning and line-relative positions. Preserve `build_stops`, both caret affinities, hit testing and all selection endpoints. Never reshape a substring, partition ink by caret rectangles, accumulate widths or infer ownership from x.

* For planning, apply `stop_ceil_byte` to both validated endpoints and discard equal endpoints. Update the gap cursor only for surviving intervals. A safe stop belongs to exactly the original range containing its first byte, else the default. For decomposed e plus U+0301 with stops 0 and 3, [1,3) disappears and [0,1) covers both. Byte 2 is invalid.
* For drawing, traverse `CT.LineGetGlyphRuns` and glyph ordinals in returned order. Skip empty runs. Read `CT.RunGetStringIndicesPtr` or copy the positive full range with `CT.RunGetStringIndices` into one lazily allocated buffer sized to the largest run. Check count ≤ `MAX_BITMAP_BYTES / size_of(CF.Index)` before multiplying. As in `style_at_unit`, require a signed unit in [0,total16), exact `scalar_for_unit` success, then floor its scalar byte with `stop_floor_byte`. Reject low surrogates and end sentinels. Binary-search the last record starting at or before that stop and test its upper bound. Repeated, descending and nonmonotone indices are valid. Fallback pieces sharing a stop agree. A ligature takes the style of its reported source index even if it spans several stops.
* Start empty per native run. On the first glyph open a span at its ordinal. Extend on exact component and flag equality, otherwise emit the old half-open interval and open at the current ordinal. Finish emits any pending span up to count and resets. Never merge across runs. Include transparent spans in the partition but skip their draws. Abort discards pending state. Use only positive glyph counts in `CT.RunDraw` because a zero length can mean the remainder.

## Ink and bounds

Choose synthetic oblique shear k = 0.20 and bold displacement d = min(1.0, line.size / 24) logical points to the right. These are design parameters. In baseline-relative y-up coordinates each strike maps (x,y) to (x + k y + offset,y). Use k = 0 for upright, offset 0 for the first strike and offset d for the additional bold strike. The baseline stays fixed under shear, tops lean right, descenders left. Both strikes of combined emphasis share the same shear. Native intrinsic color glyphs receive the same transforms and opacity while retaining their colors.

Use the ordinary DeviceRGB premultiplied little-endian BGRA8 context, grayscale antialiasing and smoothing disabled. Translate by (−left,height + top), then scale by independent device scales. For each strike save graphics state, concatenate `CG.ContextConcatCTM` with `CG.AffineTransform{1,0,k,1,offset,0}` in logical space, set opaque RGB fill and context alpha, explicitly set identity text matrix and pen zero, call the pinned `CT.RunDraw(run, ctx, CF.Range{start,count})` with CF.Index fields and restore. Reset text state even where graphics state omits it. Finish both strikes before advancing to the next span. No transparency layers, CPU image warp, second full surface, additional upload or Metal pass.

Use source-over in native span order. As in `styled_plan`, compare positive alphas only. For common alpha paint all visible strikes opaque, then after flush and release apply the existing rounded byte multiplier once to all four channels if alpha < 1. For varying alpha omit that sweep. Use context alpha a for regular and oblique. For bold use equal strike opacity p = a / (1 + sqrt(1 − a)) in f64. Two fully covered strikes yield 1 − (1 − p)² = a, avoiding doubled opacity in solid stems. A singly covered fringe receives p, so mixed-opacity bold edges can be lighter than common-opacity edges. At coverages u,v expect source alpha 1 − (1 − pu)(1 − pv) before quantization. Distinct spans may overlap and accumulate opacity. Require B,G,R ≤ A. This explicit tradeoff avoids an isolation surface. Test translucent bold in both branches.

Measure with the existing 1×1 identity scratch context. Union non-null `CT.LineGetImageBounds` of positive width or positive height with [0,advance] × [−descent,ascent] as in `raster_geometry`. Reject nonfinite native components, negative sizes and nonfinite sums before min/max. For union [l,r] × [b,t], let H be k if any visible oblique, else 0, and D be d if any visible bold, else 0. Bound all styles together, including upright neighbors and originally negative bearings.

For direct helper calls, check scale first as in step 2. Reject nonfinite or negative advance, ascent, descent, H or D as `.Native` before expansion. Negative ink origins are valid. Use the same precedence for tagged Lean inputs. Include each malformed operand in the vectors alongside valid zero padding and finite inputs whose expansion overflows.

```
L = l + min(0,H*b)             R = r + max(0,H*t) + D
x0 = floor(L*sx) - 1           x1 = ceil(R*sx) + 1
y0 = floor(-t*sy) - 1          y1 = ceil(-b*sy) + 1
```

Check finite expanded and scaled edges and strict absolute value < 10,000,000 on every final padded edge **before** integer conversion. Reject overflow as `.Too_Large`. Signed differences then fit macOS int. Set w = x1−x0 and h = y1−y0. Require each independently in [1, `MAX_BITMAP_DIM`] (16384 inclusive). Only then compute stride = 4w, require h ≤ `MAX_BITMAP_BYTES / stride` (cap 2²⁸), then compute bytes. Store left = x0 and top = y0. Padding changes sprite origin and extent only. Never trim to colored segments.

## Implementation map and cost

* Add `text/emphasis.odin` with Darwin guard, public types and entry, private pure flag, style, grouping and strike decisions. In `styled.odin` specialize common private validation, plan, lookup and traversal over the two concrete slice types with compile-time accessors. A color record always yields empty flags. Keep the field order and semantics of `Style_Map` (table, stops, runs, fallback) and `Styled_Probe`, and the signatures and behavior of `style_at_unit` and `rasterize_styled_impl`. Keep emphasis instrumentation separate. Share the color-only body directly without converting slices, unsafe layout casts or a second validation pass. Keep plain painting unchanged.
* In `raster.odin` share measured union and checked pixel box with zero expansion for existing calls. Keep ordinary operation order for zero padding additions. Leave `line.odin`, `index.odin`, painter, Metal and composition APIs unchanged. Keep helpers `@(private)` inside the owner. Existing runtime, math, CF, CG, CT and Metal imports suffice. No replay or test dependencies in production.
* Put package tests and private test adapters in `text/emphasis_test.odin` and related `text/*_test.odin`. Keep proofs, models, executable `check.py`, consumer and handoff documents under `text/emphasis/`. Use package-visible GPU fixtures from `gpu_test.odin`. Respect file-private helpers in `styled_test.odin`.

For R records, S scalars, K stops, N native runs, G glyphs and P pixels, budget O(R(log(S+2)+log(K+2)) + N + G(log(S+2)+log(K+2)+log(R+2)) + P) plus native painting. Inspect each glyph once after the count prepass. For V visible spans and B bold spans require V+B native calls ≤ 2G. One output plus O(1) mapping storage on direct pointers or one capped copy buffer. No allocation per glyph, span or record. Count actual work separately from timing.

## Proof and replay correspondence

Use independent specifications with test-only adapters invoking the same private production decisions used by rasterization. Keep the external consumer on public API. No Lean runtime in the renderer.

| Model under text/emphasis/ | Claim and executable comparison |
| --- | --- |
| `Emphasis.lean` projection | Instantiate the generic `Gekko.Text.Styled` lookup/project laws from `text/Styled.lean` for complete style values. Prove default gaps, collapse, ownership and agreement of effective visibility and flag union with scanning nonterminal stops. Compare validated ranges, source-unit errors, stop byte, RGBA, flags, plan and dispatch against actual Odin lookup and planning. |
| Grouping | Prove by prefix induction that emitted spans plus pending span expand to the input styles in order, with positive contiguous lengths and unequal neighbors within a run. Finish partitions each run exactly once, including invisible spans. Compare boundaries, full keys, skip and strike counts. |
| Bounds | Prove containment of each allowed strike using nonnegative shear and displacement and ordered extrema. Model outward rounding on exact scaled rationals and guard signed padded integer edges before narrowing. Prove acceptance implies bounded differences, stride, byte product and safe scratch count, and rejection outside the specified limits. Compare error, edges, dimensions, stride and bytes to production helpers. |

### Lean evaluation

Keep `Emphasis.lean` pure, with `import text.Styled`. Put IO and `main` in a separate `Vectors.lean` importing `text.emphasis.Emphasis`. From the checkout root, export `RAVEN_LEAN_OLEAN` to a fresh absolute directory under the current evidence directory in `.raven`. Run these commands in order, requiring exit zero at each step.

```sh
.raven/raven lean prove text/emphasis/Emphasis.lean
.raven/raven lean olean text/emphasis/Emphasis.lean
LEAN_PATH="$RAVEN_LEAN_OLEAN${LEAN_PATH:+:$LEAN_PATH}" lean --run text/emphasis/Vectors.lean
```

Require a clean warning and axiom audit with no admits, new axioms or placeholders. The proof command discards its private imports on exit. The second command publishes both `text/Styled.olean` and `text/emphasis/Emphasis.olean`. Check both files before evaluating the driver. Retain its independent output and send only case IDs and inputs to Odin.

Use exact representable channel IDs and dyadic fixtures for arithmetic comparisons, include cases away from rounding ties for nonbinary constants and test floating boundary neighbors directly in Odin. Include signed min/max, unknown bits, invalid prefixes and units, empty cases, exact caps and ±1 around each guard. Represent nonfinite inputs by explicit tags. Compare every field by unique case ID with exact counts, rejecting duplicates, missing or extra rows. Expected fields never drive production. These handwritten proofs assume valid line tables and native measurement containment. They do not verify binary search code, IEEE rounding, Core Text behavior, allocator internals or Metal.

### Quint transitions and replay

In `Emphasis.qnt` record `op = "init"` initially and the operation and all its inputs in each post-state. Use two independent action families.

* `begin_run`, `push(style)`, `finish` and `abort` each step the real grouping helper once. Independently partition the style history of each run into maximal equal blocks. Compare active state, cursor, pending start and full key, emitted intervals and strike counts after initialization and each step. Abort drops the pending block and resets the cursor. Retain already emitted intervals as observations of private work.
* `rasterize(fixture, index_mode, fault_site)` requires a zero destination and executes one complete synchronous production call through the private implementation used by the public entry. Use a fixed visible emphasized line with multiple glyphs and include forced copy, late mapping failure after a draw and success. `destroy` calls `bitmap_destroy` on the actual destination, including repeated destruction. Retry directly after failure or after destroying a success. Compare error, output state, owner and the complete ordered event list for each action, including the empty initial state.

Clear the event list at each action boundary. Model successful acquisitions of space, measurement context, pixels, draw context and optional index scratch, their releases, the first failure with site, publication and return. Release measurement before allocating pixels. On normal traversal exit or abort, free acquired scratch, flush and release the draw context, then release space. On earlier failures unwind only acquired resources. Free private pixels on failure or transfer them once on success after cleanup and any alpha sweep. Destroy releases published pixels once.

Fold **every prefix** of the event list starting from the preceding ownership state. Require acquisition of an absent resource and release of a live one, both contexts within the space lifetime, draw context within private pixel lifetime, and no acquisition or publication after failure. At return require zero temporaries and exactly one published owner on visible success, none on failure. Require no owner after destruction. Cover prefixes with a live draw context, with scratch and with failure while both are live. For example, releasing pixels before the draw context must fail even if the final counts balance.

Record actual events at production acquisition, cleanup and transfer sites with a per-call probe and observe real frees through the allocator. Pass only decoded operations, fixture inputs and fault controls to production. Never reconstruct events from the expected sequence or simulate resource transitions in the adapter. Compare event kind, resource and site by ordinal, including length, and report the first differing trace, step and field.

Use `.raven/raven quint check` and Rust-backed `quint run --backend rust` with retained ITF under .raven for directed action scripts and seeded runs. Require at least 100 seeded traces of 32 steps plus directed empty, singleton, repeated, alternating, transparent, cross-run, abort, late failure, retry and destroy cases. Record seeds, bounds, transition coverage and actual replay counts. Preserve and minimize failing traces and replay before and after repair. Bounded exploration is evidence for exercised histories only.

### Adapter execution

Keep both adapters in `#+test` files under `text/`. Every bare `odin test text` and `mise run test:text` runs built-in checks through the same adapters. Include a collapsed mark, malformed flags, bounds at and beyond a cap, a style change and finish, abort, late failure, successful retry and double destroy. Assert expected fields and positive case and step counts.

In both full suite builds `check.py` additionally sets `-define:EMPHASIS_REQUIRE_EXTERNAL=true` (test-only `#config`, default false) and supplies `EMPHASIS_VECTOR_INPUT`, `EMPHASIS_VECTOR_OUTPUT` and `EMPHASIS_TRACE_MANIFEST` as runtime paths. Require all three if the define is set or any path is supplied. Run the built-ins plus every generated vector and listed ITF trace. Use fresh per-build outputs. Fail on missing, unreadable, empty, malformed or partial inputs, missing results or count mismatches. Reconcile IDs, trace lengths, initial states and executed step totals against generation logs in the driver. Built-ins alone cannot satisfy this gate.

## Acceptance matrix

| Area | Required observations |
| --- | --- |
| Compatibility | Compare against `rasterize_styled` byte for byte for nil, empty, uniform, fragmented, collapsed and invisible flags, gaps, NUL, spaces and trailing whitespace. Exercise positional Color_Run and all four flag combinations from an importing executable. |
| Validation | Nil and destroyed owners, bad final record after good records, excessive count, duplicate, reversed, overlapping, unordered, empty, negative, past-end and continuation endpoints, forged bits, NaN, infinity, out-of-range channels and scales, 64 and above. Combine errors to check precedence including invisible inputs and oversized geometry. Assert zero output, unchanged inputs and no premature allocation. |
| Shaping | Snapshot native identity, glyph IDs, positions, run fonts, metrics, prefixes, stops, both carets, derived selection endpoints and hit samples before and after success and failure. Use kerning pairs, a confirmed ligature split internally, decomposed accents, Japanese fallback, flags, skin tones, ZWJ, Hebrew/Latin and Arabic. Check actual nonzero run offsets, RTL visual ownership and repeated/descending synthetic indices against a linear oracle. |
| Ink | At 1×, 2× and anisotropic 1.25× by 1.5× align by signed bearings. Use large separated stems and descenders, first and last glyphs and an upright neighbor after each style. Compare top minus bottom row centroids relative to upright with predicted shear times row separation times sx/sy (within 2 pixels on tall stems with predicted change > 4 pixels). Require increased opaque stem width and integrated coverage for bold, both changes for combined, and unchanged isolated neighbors. Check actual overhang on each side against an independently oversized test canvas using original line draws under known transforms, including below-baseline ink. Require clear outer padding and no missing ink. |
| Alpha | Use independent upright and single-strike masks at the specified transforms, source-over equations and common rounded multiplication. Test zero default, hidden runs, common half alpha, varying opacity, mixed bold overlap, saturated colors and intrinsic multicolor emoji. Check nonempty regions, premultiplication, transparent gaps and expected channels within two bytes for quantized composition. |
| Lifetime and work | Force direct and copy paths, fail every allocator request in turn and inject native failures and late bad indices. Track balanced native releases and allocator bytes through repeated reuse and double destruction. Stress thousands of alternating styles, identical touching styles and collapsed marks within caps. Assert bounded searches, scratch, bitmaps, spans, strikes, uploads and draws. |
| Metal | With validation enabled require real private BGRA8 offscreen targets at 1× and 2×, actual target scales, fractional pens, negative bearings, clips through ink, transparent and opaque clears. Release line before upload and bitmap before encoding. Require Completed before aligned blit inspection. Compare every channel to independently placed premultiplied source-over within two bytes and repeat angle, weight, combination, neighbor, overhang and alpha checks on readback. A model fed only the produced bitmap cannot establish correct emphasis. |

Run isolated mutants disabling shear, omitting the extra strike and carrying the previous style into a regular neighbor. First run the identical unmodified suite successfully in the same invocation. Require each mutant to build and reach its named case and fail specifically on its expected field (stem centroid, weight coverage, neighbor pixels respectively). Record expected and actual values, first mismatch and exit. Reject surviving mutants, wrong failures, baseline failures, unrelated diagnostics, crashes and timeouts. Apply the same discipline to proof or replay controls with exact theorem or trace step and field.

## Verification evidence to collect

This is a design handoff. No build, proof, replay, benchmark or test result is claimed. The command node runs `mise run build:raven` and `mise exec -- python -B text/emphasis/check.py` in the foreground and records combined output and final exits in `.raven/text-emphasis-check.log`. Keep binaries, ITF, vectors and complete per-command logs under `.raven`. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME, use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP and remove only that run on exit.

* Run the full `odin test text -vet` suite in debug (`-debug -o:none`) and `-o:speed` with distinct `-out:` paths under `.raven`. Pass compiler flags `-define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and the external adapter define to both builds. Set `MTL_DEBUG_LAYER=1` in the runtime environment. Require evidence of validation, all expected tests and clean memory and GPU diagnostics. Log commands, versions, coverage, final exit codes and full log paths. Fail closed on missing tools, skipped cases, truncation, timeouts or incomplete evidence.
* Before and after implementation run `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py text --require metal --forbid window --forbid paths --forbid-tests-under .`. Require exactly `metal` and `text` in the production source list. The object build excludes `#+test` files. Separately require `odin test tests/imports -vet -out:.raven/emphasis-imports` to pass. Build and run the consumer with `-vet`, inspect production compiler dependency export and `otool -L` against baseline. Exclude tests, paths, Raven, proofs and application imports from production. Verify private helpers are inaccessible with a targeted negative compile. Coordinator owns integration `mise run test`.
* Report hardware, OS, toolchain, font, line lengths, scales and sample counts. Time warmed uninstrumented speed builds on the same shaped lines for normal sparse Latin, dense alternating, Japanese and mixed bidi/emoji. Compare ordinary, styled, flags clear and emphasized. Use at least 10 warmups and 100 timed rasterize/destroy iterations per case, report median and p95 separately from shaping and upload. Collect work counts and allocated bytes in separate instrumented runs. Record measured differences and variance independently of complexity estimates.
