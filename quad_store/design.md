# Persistent ordered quads on macOS

## Invariants for review

These are the acceptance conditions for extraction. Review them before implementation. They follow from Emaki's `chart_view` builder, staging and emission code, Gekko's `gpu` pass contract and the existing Metal quad shader.

1. One visible rectangle becomes one 32-byte record. The application clips and snaps once. Preparation preserves the four pixel edges, Y direction and straight color. No sorting, regrouping, implicit scissor or second rounding occurs.
2. The application supplies ordered spans. One valid span means one instanced strip draw, even across the immediate renderer's 127-record batch boundary. An invalid or empty span causes **zero setters and zero draws**.
3. Only the initialized prefix of the latest successful replacement is addressable. A failed replacement or empty upload leaves zero drawable records, even if old bytes remain allocated. Capacity never authorizes a draw.
4. Every byte count, offset, length and shader index is checked before the corresponding arithmetic or narrowing. The bound buffer, pipeline, renderer and borrowed encoder belong to one device.
5. One owner serializes access and proves all readers retired before mutation. Encoding neither extends ownership nor retires a reader. Reuse requires no upload. Encoding requires no allocation, staging copy, pass creation or wait.

## Boundary and proposed API

Use one Darwin Odin package, `quad_store`, with private arithmetic and native operations. Client code imports `quad_store` and `gpu`. Production imports Gekko `gpu`, the needed standard library and private Darwin bindings for buffer and encoder operations. Use `metal` internally only if needed for compile-time ABI checks. The existing pipeline comes from the borrowed renderer. No new shader, pipeline, queue, command, scene dependency, text dependency or runtime Raven dependency. The larger shapes record, its base-index constants and its pipeline serve a different shader.

The public declarations and operation signatures are fixed for the macOS 64-bit target. The enum ordinals are also the oracle status codes.

```odin
STRIDE :: 32
RUN_ALIGNMENT :: 8
MAX_RECORDS :: min(int(max(u32)), max(int) / STRIDE)

Error :: enum u8 {
    None = 0,
    Invalid_Store = 1,
    Already_Initialized = 2,
    Not_Ready = 3,
    Wrong_Device = 4,
    Wrong_Pipeline = 5,
    Invalid_Encoder = 6,
    Invalid_Data = 7,
    Invalid_Range = 8,
    Overflow = 9,
    Device_Limit = 10,
    Allocation = 11,
    Mapping = 12,
}
Delta :: struct {
    buffer_creations, buffer_uploads, uploaded_bytes: u64,
}
Record :: struct #align (16) {
    rect, color: [4]f32,
}
Store :: struct {
    renderer:    ^gpu.Renderer,
    device:      ^gpu.Device,
    pipeline:    ^MTL.RenderPipelineState,
    buffer:      ^MTL.Buffer,
    mapped:      rawptr,
    capacity:    int,
    live:        int,
    initialized: bool,
}

init           :: proc(s: ^Store, r: ^gpu.Renderer) -> Error
prepare        :: proc(box: gpu.Pixel_Box, pixels: [2]int, rgba: [4]f32) -> (Record, bool)
upload         :: proc(s: ^Store, records: []Record) -> (Delta, Error)
validate_range :: proc(s: ^Store, first, count: int) -> Error
encode         :: proc(s: ^Store, enc: ^gpu.Encoder, first, count: int) -> Error
destroy        :: proc(s: ^Store)
```

Odin exposes struct fields. They are implementation-owned by contract. Clients zero-initialize stable storage, never copy a live Store, and use only these operations. They may copy prepared records or zero padding. They never construct shader fields, access native members or send selectors. Mark helpers `@(private)`. Assert Record size 32, alignment 16 and rect/color offsets 0/16 against `metal.Quad_Constants` and the two float4 fields of `metal/shaders.metal`. Prepare directly into the caller's contiguous array. Return errors by value without allocating messages.

### Geometry and paint order

Keep host/subview intersection and logical geometry in the caller. Feed `gpu.Quad` to `gpu.quad_pixel_box` with actual logical and attachment sizes. It intersects bounds, clip and viewport, snaps each edge with clamped `ceil((e/L)*N - 0.5)` and rejects invisible results. Preserve Emaki's default full clip and its explicit empty intersections. Skip misses before reserving padding or starting a span.

Require positive dimensions, `0 ≤ left < right ≤ width`, `0 ≤ top < bottom ≤ height`, `gpu.color_valid(rgba)` and positive alpha. Compare edges directly. On any rejection return a zero Record and false. Otherwise return the prepared Record and true. Use `gpu.ndc_x` and `gpu.ndc_y` in left, top, right, bottom order with the corresponding pixel dimension. Preserve scalar int-to-f32 conversion even above 2^53 by routing either dimension above that threshold through a private `@(cold, optimization_mode = "none")` `#force_no_inline` scalar routine as in `metal/pack.odin`. Copy all color bits unchanged, including signed zero in RGB. The BGRA8Unorm pipeline computes RGB as source RGB times source alpha plus destination RGB times one minus source alpha. Alpha uses source factor one and the same destination factor. No premultiplication or gamma conversion.

The caller groups only adjacent compatible items. Start a new run with `pad = (8 - n % 8) % 8` zero records after checking `n ≤ budget` and `pad + 1 ≤ budget - n`. Padding is uploaded and counted, never included in a draw. The store cannot infer gaps or target size from arbitrary record bytes. The owner supplies initialized records for one target and spans excluding padding. A resize invalidates that frame.

### Checked storage and emission

Let M = max(int), U = max(u32) and L = int(min(device->maxBufferLength(), NS.UInteger(M))). Clamp in unsigned arithmetic before narrowing. Capacity counts bytes and live counts records. Each list below runs in order and returns the first error. Success is .None.

| Operation | Guards and effects in order |
| --- | --- |
| init | Nil s → Invalid_Store. Initialized → Already_Initialized even with an invalid renderer. Any other nonzero field → Invalid_Store. Failure of gpu.ready(r) → Not_Ready. r.pipeline->device() != r.device → Wrong_Device. Only then capture renderer, device and pipeline and set initialized. Allocate no buffer at init. Leave storage untouched on failure. |
| upload | Check storage, clear live immediately, then check owner and existing allocation. Run sizing and growth on len(records). Empty succeeds with retained capacity and zero Delta after these checks, including querying L. For positive valid size, nil raw_data(records) → Invalid_Data before any allocation or copy. Then follow replacement below. |
| validate_range | Check storage, owner, existing allocation, then the shared range plan. No encoder needed. |
| encode | Check storage, owner and existing allocation. Nil enc → Invalid_Encoder. Encoder device differing from the captured device → Wrong_Device. Compare enc->device() to s.device after the nil check, equivalent to gpu.owns_encoder for this verified owner. Then run the shared range plan before any setter. |
| destroy | Nil is a no-op. Release only an initialized store's owned non-nil buffer once, then zero all fields. No renderer checks or dereferences. Safe before init, on partial owner unwind and on repeated calls. Reinit is allowed. |

**Common guards**

1. Storage rejects nil with Invalid_Store. For uninitialized storage return Not_Ready if all fields are zero and Invalid_Store otherwise. Never follow pointers in rejected storage.
2. Owner checks `gpu.ready(s.renderer)` first (Not_Ready, including a zeroed renderer). Compare current device to captured device (Wrong_Device), then pipeline pointer to captured pipeline (Wrong_Pipeline), then pipeline->device() to captured device (Wrong_Device). Only then query L. Never message a substituted pointer. Native objects passed at init and non-nil encoders must be genuine and alive.
3. If buffer is present, check its device (Wrong_Device), Shared mode (Mapping), nonnegative capacity (Overflow), capacity ≤ L (Device_Limit), then require positive capacity, actual length ≥ NS.UInteger(capacity) and a non-nil cached mapping (Mapping if any of these three fail). Apply on reuse, growth, empty replacement and reads. A nil buffer with zero capacity and nil mapping is normal. Reject inconsistent nil-buffer storage as Mapping. Never require an allocation just to reject an empty range.

**Sizing and replacement**

The pure sizing, growth and range helpers reject negative capacity or limit with Overflow before arithmetic, then capacity > limit with Device_Limit. Size rejects n < 0 or n > MAX_RECORDS with Overflow before computing bytes = `32*n`. Bytes > limit gives Device_Limit. Growth takes n through sizing and returns want = capacity unchanged if sufficient, otherwise `want = min(limit, max(4096, bytes, satDouble(capacity)))`. For all signed c, satDouble returns 0 for c ≤ 0, M for c > M/2 and evaluates `2*c` only otherwise. Accept small and odd limits. Never round beyond L.

Reuse sufficient storage. For growth, request a Shared buffer of want bytes. In order, nil newBufferWithLength → Allocation, foreign device → Wrong_Device, non-Shared mode → Mapping, length below NS.UInteger(want) → Allocation, nil contents() → Mapping. Release every rejected non-nil candidate exactly once. Any failed initialized replacement returns zero Delta, retains the old allocation and mapping for retry and leaves live zero. All other upload errors also return zero Delta.

Borrow readable contiguous input disjoint from the destination only for this call. Use one `mem.copy(mapped, raw_data(records), bytes)` for nonempty success. Never copy old contents. Publish the selected buffer, mapping, **want** as capacity (even if Metal returned a larger length) and n as live after the copy. Release a replaced buffer once. Return one creation only for a newly installed allocation, one upload and u64(bytes) including padding. Empty never reads the pointer or copies.

**Shared range plan**

1. Apply the pure capacity and limit guards above. Size live with the same checked helper. If live bytes exceed capacity return Invalid_Range.
2. Require 0 ≤ first ≤ live, first % 8 == 0, then 0 < count ≤ live - first. All violations including negative arguments and values above U return Invalid_Range. These guards imply both fit UInt32. With a valid owner and (for encode) encoder, **every** range when live == 0 returns Invalid_Range after init, failed initial allocation, empty upload or failed growth.
3. Now require non-nil buffer and mapping (Mapping). Compute `offset = 32*first` and `spanBytes = 32*count`. Check offset ≤ capacity before spanBytes ≤ capacity - offset (Invalid_Range). Never evaluate unchecked sums. Offset is a multiple of 256. Validation ends here.
4. Encode binds the captured pipeline, sets the shared vertex buffer at offset in slot zero and draws TriangleStrip with vertex start zero, four vertices and count instances. Base instance stays zero. Leave bindings dirty. No vertex bytes, extra draws, viewport or scissor changes. Neither read operation mutates the store.

### Ownership, cancellation and concurrency

The store owns only its shared buffer and borrows its mapping for that buffer's lifetime. The host keeps the renderer and its resources alive and stable through store destruction. The application owns the CPU array, allocator, cache key, spans and retirement evidence. Release those arrays with their original allocator. Use scoped autorelease pools around init pipeline queries, growth including candidate cleanup and old-buffer release, and destroy release. Warm upload reuse, validate_range and encode make no heap allocations and create no autoreleased Objective-C temporaries. The Gekko host keeps one pool around pass use and ends every opened encoder exactly once.

No concurrent or reentrant calls on one store. Pure preparation may run independently on disjoint outputs. From first successful encode until **every** referencing command is irrevocably abandoned unsubmitted or terminal on the GPU, freeze the store, including empty uploads and destroy. Additional serialized reads of the same immutable prefix are permitted. Quiescence is an owner precondition. A borrowed encoder cannot report future submission. For overlapping writable frames use independent stores. A timeout, unknown submission or failed drain leaves resources pinned until proven safe. Terminal GPU error retires the reader but invalidates the frame result. Never infer completion from encode success or a submitted counter alone.

## Coordinator migration map

| Emaki site | Replacement and retained responsibility |
| --- | --- |
| `painter.odin` init/release | Borrow `^gpu.Renderer`, check `gpu.ready`, initialize one store per frame slot and unwind it on later init failure. Keep painter limits, allocator tracking and lifetime tokens. Set `MAX_INSTANCES_LIMIT :: min(quad_store.MAX_RECORDS, max(int) / (2 * quad_store.STRIDE))` to retain the CPU doubling guard. Initialize the store after frame_init zeroes the frame. Destroy after retirement and before renderer teardown. |
| `build.odin` Frame and b_quad | Replace native buffer fields with Store and the constants array with dynamic Record. Use gpu Rect, Quad and pixel-box helper, then prepare. Keep opacity conversion, padding budget, b_note, first-error latch and paths/text interleaving. Use quad_store.RUN_ALIGNMENT. On quiescent frame_reset clear CPU lengths, pins, prepared paths and key validity. For an initialized frame invalidate the prefix via `quad_store.upload(&f.store, nil)`, including on CPU build failures before staging reaches upload. Preserve the first error and keep capacity. |
| `prepare.odin` stage_frame | Preserve scene, measurement, clip, revision and target cache checks. A hit skips upload entirely. Replace upload_instances with one upload of the completed nonempty slice. For zero records use the successful empty reset as the replacement. Abort staging on reset failure. Add deltas to buffer_creations, buffer_uploads and uploaded_bytes. Publish the key and spans only after success. On any failed stage unpublish the entire frame, retire the reservation and retry from a rebuild. Never draw a prior prefix after an earlier CPU failure. |
| `encode.odin` emit_frame and pass wrappers | Preflight all span kinds before setters. In painter_encode_pass obtain the attachment via gpu.color_target(pass), run gpu.check_overlay and all preflights before gpu.begin_clear, then lend the encoder and attachment to painter_encode. Require gpu.ready(p.renderer) and successful gpu.encoder_extent with the actual attachment matching exact staged pixels even on borrowed passes. Call quad_store.validate_range for each quad span before any restore or draw. Use gpu.restore_full at boundaries, call quad_store.encode for each quad span in sequence and increment quad_draws only on success. Keep other emitters and draw_runs accounting. End owned passes with gpu.end_overlay. |
| Retirement | Validation failure before emission allows retry or discard. After partial emission abandon the whole command and retire as aborted once abandonment is certain. Keep sequence reconciliation, dirty state, submission, presentation, completion and drained close in the owner. Map Device_Limit to Limit, Overflow to Overflow, Not_Ready to Not_Ready and native or internal span failures to Metal_Failed. |

No consumer changes belong in this package. The coordinator verifies the port against the existing padding-limit, allocation sweep, held command, timeout, warm-frame and render parity tests.

## Verification gates for implementation

Run `mise exec -- python3 -B quad_store/check.py` from the repository root. These are required checks, with no claimed measurements or passing results in this design.

### Arithmetic and lifecycle correspondence

1. Build the pinned CLI with `mise run build:raven`. Set RAVEN_LEAN_OLEAN to a fresh directory under the run evidence. Run `.raven/raven lean prove quad_store/Bounds.lean` with warning and axiom checks. Keep Bounds.lean pure, without IO, partial definitions or proof holes. Use Int inputs before any Nat conversion. Model `I64_MIN := -(2^63)` and `I64_MAX := 2^63 - 1` plus unsigned device limits through 2^64 - 1. Prove clamping, exact integer pixel containment, error and acceptance conditions, byte sizing, saturation, growth coverage and cap, unchanged sufficient capacity, alignment and containment of each draw.
2. Prove each evaluated intermediate on every taken branch lies in [I64_MIN, I64_MAX], including rejection paths. Cover `32*n`, `32*live`, `capacity*2`, `live - first`, `32*first`, `32*count`, `capacity - offset` and the implied endpoints first + count and offset + spanBytes. For 0 ≤ iid < count prove iid and first + iid in [0,U], first + iid < live, and safe iid + 1, `32*(iid + 1)` and `offset + 32*(iid + 1) ≤ 32*live ≤ capacity`. Prove UInt32 bounds for first and count before narrowing.
3. Run `.raven/raven lean olean quad_store/Bounds.lean` and `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean --run quad_store/BoundsDriver.lean` from root. The separate IO driver imports `quad_store.Bounds` from that compiled tree. Feed identical numbered vectors to these definitions and the private production helpers called by prepare, upload and both read operations via Odin tests. Compare exact row IDs, cardinality, status and all successful outputs in both modes. Include small exhaustive domains, signed extrema in every position, reversed and edge-touching boxes, U and U+1, M/32 and M/2 neighbors, unsigned limits above M, 4096 transitions, odd caps, aligned tails and overflowing pairs. Use integer inputs without giant allocations. Separately test a nil data pointer with positive length before copy. Float conversion, native behavior and quiescence require separate evidence.
4. Gate exported probes, one-shot faults and effect counters under `when` with `#config(QUAD_STORE_TEST_HOOKS, false)`. Pass `-define:QUAD_STORE_TEST_HOOKS=true` to `odin test quad_store` and directly to `odin build quad_store/replay` in check.py. Run that binary on ITF files. Replay builds have ODIN_TEST false and vendor/raven/cli/quint.odin builds its replay runner without forwarding defines. Disable hooks in production and consumer builds. Keep probes observational, count at actual calls and reset between serial cases. Inject query results before the production comparisons, never override verdicts.
5. Typecheck the Quint lifecycle model. Generate directed ITF via `quint run --backend rust --step` for named schedules and random ITF via `.raven/raven quint simulate` with recorded seeds, trace counts and step bounds. Only the independent replay package imports the pinned Raven ITF decoder. Dispatch actions through public production operations. Compare status, live prefix, capacity, Delta, draw effects and acquisition/release balance after every step. Reject malformed, missing, empty, truncated or unconsumed traces and require directed action coverage.
6. Include cold and double init, failed initial allocation at zero capacity, failed growth, nil contents on both initial creation and growth, stale reads after each failure, retry, reuse, shrink, empty, bad device, rejected and repeated valid spans, abandonment, completion, timeout, drain, double destroy and reinit. Model pending readers in the owner harness. Withhold mutations while busy. Retire real command references before harness cleanup even on replay failure.

### Independent acceptance and controls

1. Build `quad_store/consumer` as a library. Every file including tests may import only gpu, quad_store and non-native core packages. Forbid selectors, native field access and private helper use. A separate `quad_store/consumer_runner` owns Metal fixtures, submission, waits, readback and cleanup and passes only public gpu handles and ordinary data to the client. Run the package skill's deps.py on quad_store and consumer where entries exist before and after extraction. Require gpu and transitive metal, plus quad_store for consumer. Check direct imports separately and inspect linked libraries. Odin exports test sources even in normal builds. Keep window, ui, paths, text, shapes, vendor/raven and app imports out of quad_store including *_test.odin. Verify private helper and disabled probe visibility with external compile checks.
2. Run Odin dev-2026-12 with `-vet` at both `-o:none` and `-o:speed`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `MTL_DEBUG_LAYER=1`. Test invalid colors including NaN and infinity, transparent skips, edge rounding, signed zero and byte layout. Compare all record bits to an independent unoptimized scalar NDC reference in both modes with pixels > 2^53 and edges near f32 rounding midpoints. Exercise every error and precedence collision including bad renderer plus double init, zeroed renderer, substituted pointers and invalid encoder plus empty range. Inject each candidate failure and reuse integrity failure. Verify releases, unchanged capacity, zero live count, retry and idempotent cleanup. For deterministic encoder-only rejection on one-device Macs, let validate_range succeed and override only the reported encoder device with a distinct comparison-only identity. Require Wrong_Device and no commands. Also use a second physical device when available.
3. Require completed Metal BGRA8Unorm readbacks at 1x and 2x. Compare every pixel to gpu.emit_quads for identical logical inputs with **zero steps of difference in all four BGRA channels**. Check fractional clipping, half-pixel ties, Y orientation, background, overlapping translucent fills in both orders and translucent paint over clear alpha 0.5. Independently check analytic CPU coverage exactly and allow at most one UNorm step only for CPU blend rounding. Use spans at first 0 and 8 with conspicuous nonzero sentinel records in skipped padding and tail, and an intervening independent draw. Test contiguous counts 1, 127, 128, 129, 255, 256 and 257. No hardware skip counts as success.
4. In instrumented native tests at both scales verify argument order and counts at the actual call sites. Expect one pipeline bind, one slot-zero buffer bind with exact offset and one four-vertex draw per accepted span. Require zero calls for validation and every rejection. Count allocator calls on warmed upload reuse, validation and encode. Require zero, unchanged upload counters on cached re-encode and one copy on nonempty rebuild. Run the external readback client separately with hooks off.
5. Require the complete unmodified baseline to pass before any targeted semantic control. In a unique .raven directory per control copy only quad_store into a replica root. Stage sibling gpu, metal and vendor as read-only inputs via symlinks to the originals. Restrict edits to regular files resolving inside the copied quad_store and put all outputs outside the links. Run the same targeted case first on the pristine copy, then perturb one behavior such as offset, channel order, bounds, stale length, doubling, release or draw count. Require a successful build and the intended assertion or correspondence mismatch. A crash, unrelated failure or missing tool cannot satisfy a control.
6. Run foreground commands to terminal exit. Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes, create `mktemp -d "$root/run.XXXXXXXX"`, set TMPDIR, TMP and TEMP there and clean only that run. Keep binaries, oracle output, ITF and full logs in unique directories under .raven. Record commands, versions, seeds, final exit statuses and complete log paths. Check both output streams for actual Metal diagnostics even on exit zero. Exempt only the known validation-enabled banner. Missing completion evidence fails the gate. Inspect .raven/quad_store-check.log, the referenced evidence logs and design-review.md on retries.
