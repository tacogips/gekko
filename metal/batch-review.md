# Ordered Quad Instancing Review

## Verdict

**APPROVED (with 3 Low non-blocking notes)** — The ordered instanced Metal pipeline (`metal/renderer.odin`, `metal/shaders.metal`), differential GPU tests (`metal/batch_test.odin`, `metal/gpu_test.odin`), and Lean 4 proof (`metal/Batch.lean`) are correct, preserve all existing contracts and paint-order blending behavior, and pass every independent check cleanly under Odin `dev-2026-12` with `-vet`, real Metal GPU readback, zero Odin allocator leaks, and a clean Lean axiom audit.

No Critical, High, or Medium correctness or safety defects were found. Three Low non-blocking notes are recorded below: one Odin-native stack zero-init performance opportunity (`= ---`), one minor happy-path test coverage gap on the `encode_quads` wrapper, and the pending coordinator update to `metal/batch-tests.md`. No performance/frame-time claim is made here; benchmarking remains owned by the coordinator.

## Scope Reviewed

Reviewed the working-tree changes and new files under `metal/` (excluding `metal/demo/` edits), cross-checked against `.raven/bindings/Metal/MTLCommand.odin`, `.raven/bindings/Metal/Metal_extras.odin`, and downstream `encode_quads` callers:

- `metal/batching.md` — design contract, layout, invariants, and acceptance oracle
- `metal/renderer.odin` — `QUAD_BATCH_CAPACITY`, `Encode_Stats`, `flush_quad_batch`, `encode_quads`, `encode_quads_stats`
- `metal/shaders.metal` — instanced `quad_vertex` (`records[iid]`) and `quad_fragment`
- `metal/Batch.lean` — ordered flattening, batch length, payload size, and draw-count proof
- `metal/batch_test.odin` & `metal/gpu_test.odin` — boundary counts, skipped quads, cross-batch overlaps, CPU differential readback, stats contract
- `metal/batch-tests.md` — test step handoff record

### Scope & Platform Compliance

- **macOS Metal only:** Pass. No cross-platform abstraction or external dependencies introduced; uses Odin `vendor:darwin/Metal` and `core:sys/darwin/Foundation` only.
- **No `metal/demo` edits or app launches:** Pass. `metal/demo/main.odin` is untouched and was type-checked/built only, never launched.
- **Existing `encode_quads` preserved:** Pass. Signature, default `clear`, static error-string contract, and single-pass clear/store behavior are unchanged. `metal/demo`, `bridge`, and `text` all type-check cleanly against `metal`.
- **No unmeasured performance claims:** Pass. Neither `metal/batching.md` nor `metal/batch-tests.md` claims improved frame times without measurements.

## Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs captured under `.raven/`.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Static check (`metal`) | `odin check metal -vet -no-entry-point` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-check.log` | Clean (no warnings/errors) |
| Static check (`metal/demo`) | `odin check metal/demo -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-demo-check.log` | Clean (no warnings/errors) |
| Vetted GPU tests + leak tracking | `odin test metal -vet -out:.raven/batch-review-test -define:ODIN_TEST_LOG_LEVEL=debug` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-test-vet.log` | **19/19 tests passed** in 75.11 ms; zero Odin allocator leaks |
| Lean proof & axiom audit | `.raven/raven lean prove metal/Batch.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-lean.log` | `axiom audit ok: metal/Batch.lean (72 declarations, 34 theorems, only propext/Classical.choice/Quot.sound)` |
| Full metal suite (`mise`) | `mise run test:metal` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/batch-review-mise-test-metal.log` | Rebuilt `.raven/raven`, **19/19 tests passed** in 166.523 ms, built `.raven/metal-demo`, proved `Geometry.lean` (15 theorems) and `Batch.lean` (34 theorems) |
| Downstream callers | `odin check bridge -no-entry-point && odin check text -no-entry-point` | `0` | (stdout/stderr empty) | Clean |

## Detailed Audit

### 1. Renderer & Shader Correctness (`metal/renderer.odin`, `metal/shaders.metal`)

- **ABI & 4 KiB inline bound:** `Quad_Constants` (`renderer.odin:15-21`) uses `#align(16)` with two `[4]f32` fields (`rect` at offset 0, `color` at offset 16, total size 32 bytes, zero padding), matching MSL `QuadConstants` (`shaders.metal:5-8`, two `float4` fields, 16-byte alignment, 32-byte stride). Compile-time `#assert`s (`renderer.odin:19-21,165-167`) lock `QUAD_BATCH_CAPACITY == 127` at `4,064 < 4,096` bytes (`128 * 32 == 4,096`).
- **Metal command bindings:** Verified against `.raven/bindings/Metal/MTLCommand.odin:582-583,822-823,994-999,1049-1055` and `.raven/bindings/Metal/Metal_extras.odin:243-245`:
  - `enc->setVertexBytes(([^]byte)(&batch[0])[:nbytes], 0)` resolves to `RenderCommandEncoder_setVertexBytes_slice` (`setVertexBytes:length:atIndex:`), uploading exactly `n * 32` bytes (`32..4064`). Metal synchronously copies inline bytes during `setVertexBytes`, making immediate stack-buffer reuse safe.
  - `enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))` resolves to `drawPrimitives:vertexStart:vertexCount:instanceCount:` with base instance 0, so `uint iid [[instance_id]]` runs `0 ..< n` per batch and `records[iid]` never reads past `batch[:n]`.
- **Order, blending & pass semantics:** Single render pass per `encode_quads_stats` call; attachment extent snapshotted once; clear/store, pipeline, and viewport set once; empty and all-skipped inputs issue zero draws and still store the clear color. `quad_pixel_box`, `ndc_x`, `ndc_y`, and BGRA8Unorm source-over blend factors (`SourceAlpha`/`OneMinusSourceAlpha` RGB, `One`/`OneMinusSourceAlpha` alpha) are unchanged. Skipped quads consume no slot and trigger no flush. No sorting or occlusion culling.
- **Counters & allocation discipline:** `Encode_Stats` (`renderer.odin:171-175`) uses caller-owned `u64` fields (no global mutable state, no frame heap allocations). `encode_quads_stats` zeroes `stats^` before validation (`renderer.odin:228-230`), leaving all-zero counters on every rejection path, and increments `draws`, `visible`, and `bytes` inside `flush_quad_batch` (`renderer.odin:189-193`) alongside the actual Metal calls. `NS.scoped_autoreleasepool()` remains in place.

### 2. Formal Proof (`metal/Batch.lean`)

- **Model fidelity:** `State α` (`done`, `tail`), `step` (`none` leaves state unchanged; `some x` appends and flushes when `tail.length + 1 = 127`), and `finish` (flushes nonempty `tail` once) correspond 1-to-1 with the loop in `encode_quads_stats` (`renderer.odin:274-298`).
- **Theorems:** `batching_correct` (`Batch.lean:164-177`) proves:
  1. `flat (finish (run State.empty xs)) = vis xs` (exact ordered flattening preserving duplicates).
  2. `∀ b ∈ finish (run State.empty xs), 1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096` (non-empty batches, capacity bound, strictly under 4 KiB).
  3. `(finish (run State.empty xs)).length = ((vis xs).length + 126) / 127` (exact draw count `ceil(V / 127)`, including `0` for `V = 0`).
  `inv_step` also establishes `s.tail.length < 127` at every loop boundary, guaranteeing `batch[count]` writes are always in bounds.
- **Audit:** Cleanly verified by `.raven/raven lean prove metal/Batch.lean` (`exit=0`, no `sorry`, standard axioms only).

### 3. Tests (`metal/batch_test.odin`, `metal/gpu_test.odin`)

- **Coverage:** `batch_counts_and_pixels` tests visible counts `0, 1, 2, 126, 127, 128, 253, 254, 255, 381, 382, 398` at `40x20` (1x) and `128, 255, 398` at `60x30` (1.5x) and `53x27` (odd fractional), both clean and with four rejected-quad kinds (NaN, alpha 0, disjoint clip, subpixel sliver) injected before/after batch indices `0`, `125`, `126` and both ends.
- **Oracle strength:** Every filler occupies a distinct 1-point cell (`2..399`), distinct from cells `0`, `1`, and `MISS_CELL` (`799`). Cross-batch translucent pairs `(126, 127)` on cell `0` and `(253, 254)` on cell `1` yield `(64, 0, 128, 191)` and `(0, 64, 128, 191)` respectively — reversing order yields `(128, 0, 64, 191)` and replaying stale `batch[126]` on a 1-instance trailing batch yields `(160, 0, 64, 223)`, so both bugs are decisively caught. Every pixel is checked against the unbatched CPU reference within 2 code values, and clean vs. miss-injected readbacks are checked for exact pixel equality.
- **Stats contract:** `batch_stats_contract` checks pre-validation zeroing on failure, nil stats acceptance, and empty / all-skipped passes producing zero draws/bytes while storing the clear color.

## Findings (All Low / Non-blocking)

### 1. [Low / Performance] Unnecessary 4 KiB Stack Zero-Initialization on Every Pass

- **Location:** `metal/renderer.odin:274`
- **Detail:** `batch: [QUAD_BATCH_CAPACITY]Quad_Constants` omits `= ---`, so Odin zero-initializes all 4,064 bytes of `batch` on every `encode_quads_stats` call — including empty passes or small UI passes with only a handful of quads. Because `&batch[0]` escapes to a foreign ObjC `msgSend` (`setVertexBytes`) inside a dynamic loop, the optimizer cannot in general elide zeroing the unwritten tail. `Quad_Constants` has zero padding bytes (`#assert(size_of == 32)` with two `[4]f32` fields), every element `batch[0..<count]` is fully assigned before `count` advances, and entries at index `>= count` are never read or uploaded.
- **Suggestion:** Use `batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---` when touching `renderer.odin` next.
- **Additional minor hot-loop notes (optional, benchmark-driven only):**
  - `quad_pixel_box` (`metal/geometry.odin:69`) re-checks pass-invariant `lw, lh, w, h` on every quad in the loop; harmless unless profiling shows CPU encode time dominates.
  - `VertexOut.color` (`metal/shaders.metal:12`) is constant across all 4 vertices of each quad; `float4 color [[flat]];` would skip per-fragment interpolation if desired (behavior is identical for solid fills).

### 2. [Low / Test Coverage] `batch_stats_contract` Does Not Directly Exercise `encode_quads`

- **Location:** `metal/batch_test.odin:219-225`, `metal/gpu_test.odin:72`
- **Detail:** `batch_stats_contract` comments `"Existing entry point still works and ignores counters"`, but calls `render_offscreen(..., stats = nil)`, which `gpu_test.odin:72` updated to call `encode_quads_stats` directly. Consequently, no test in `metal/*_test.odin` executes the happy path of `encode_quads` itself (only rejection paths in `lifecycle_test.odin` call `encode_quads`). `encode_quads` is a single-line forwarder (`renderer.odin:213`), so risk is minimal.
- **Suggestion:** In `gpu_test.odin:72`, dispatch `if stats == nil { enc_ok, err = encode_quads(...) } else { enc_ok, err = encode_quads_stats(...) }` so all existing readback tests automatically exercise `encode_quads` too.

### 3. [Low / Documentation Hygiene] `metal/batch-tests.md` Awaits Coordinator Execution Record

- **Location:** `metal/batch-tests.md:7-24` (and minor comment staleness at `metal/batch_test.odin:60,168`)
- **Detail:** `metal/batch-tests.md` accurately reported `Status: implemented, NOT yet executed` because the test worker lacked shell approval. All three required checks have now been executed cleanly in this review (see Verification Evidence above). Additionally, comments in `metal/batch_test.odin:60` and `:168` mention only `1x` and `1.5x` even though the assertions and `miss_quad(3)` also run (and hold) at `53x27`.
- **Action for Coordinator:** Update `metal/batch-tests.md` with the final exit statuses and complete log paths (from this review or a coordinator rerun) and add any separately collected benchmark measurements.

## Summary of Audited Areas

| Area | Status | Notes |
| --- | --- | --- |
| Instanced Metal encoder & layout (`renderer.odin`) | Pass | 127 x 32 B (`4,064 < 4,096`), `#align(16)`, stack-resident, zero heap/globals, exact `Encode_Stats`; optional `= ---` micro-optimization (Finding 1) |
| Vertex & fragment shaders (`shaders.metal`) | Pass | `constant QuadConstants *records [[buffer(0)]]` indexed by `[[instance_id]]`; blending and corner order preserved |
| Formal proof (`Batch.lean`) | Pass | Faithful loop model; ordered flattening, bounds, `< 4 KiB` payload, and `ceil(V / 127)` draws proved; clean axiom audit (`exit=0`) |
| GPU & CPU differential tests (`batch_test.odin`, `gpu_test.odin`) | Pass | 19/19 tests pass on hardware GPU (`exit=0`, zero Odin leaks); covers `0..398`, `126/127/128`, boundary skips, cross-batch overlaps, fractional scales; minor `encode_quads` wrapper coverage note (Finding 2) |
| Design & test docs (`batching.md`, `batch-tests.md`) | Pass (doc update pending) | `batching.md` matches code; no unmeasured timing claims; coordinator to populate executed check statuses/logs in `batch-tests.md` (Finding 3) |
