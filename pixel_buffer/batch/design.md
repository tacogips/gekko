# Ordered Video Layers in One Metal Pass — Design Specification

This document specifies the design, invariants, memory ownership, public and private APIs, error precedence, formal proof obligations, hardware acceptance tests, mutation controls, and performance benchmark contract for ordered multi-layer video composition inside Gekko's Darwin `pixel_buffer` package on Odin `dev-2026-12`.

All new models, verification drivers, external programs, and reports live under `pixel_buffer/batch/`. Implementation changes are restricted strictly to `pixel_buffer/`. Generated binaries, traces, and verification evidence live strictly under `.raven/`. This document is a design specification only; no implementation, proof, replay, build, hardware acceptance, or benchmark result is claimed here.

---

## 1. Motivation and Architectural Summary

As documented in `docs/gpui-blade-metal.md`, drawing $N$ visible video layers sequentially with `pixel_buffer.draw_region` on one shared command buffer and one initialized color target currently opens $N$ separate `Load/Store` `MTLRenderCommandEncoder` passes, performing $N$ render-pass descriptor creations, $N$ encoder begin/end cycles, $N$ viewport setups, and $N$ redundant `setRenderPipelineState` calls even when adjacent layers share the same alpha mode.

This design introduces a small, bounded, ordered batching API (`draw_layers`) inside `pixel_buffer`:

1. **Single overlay pass for all visible layers**: For a bounded ordered slice of `1..=capacity` (`<= 16`) layers from one `Pool` targeting one borrowed `gpu.Command` and one initialized `gpu.Target`, `draw_layers` performs all-or-nothing preflight across every layer (including clipped-invisible layers), then opens **at most one** `Load/Store` overlay render pass (`gpu.overlay_pass` + `gpu.begin_overlay`) for all visible layers in input order.
2. **All hidden means zero encoders**: If all layers pass preflight and every layer clips to an empty intersection, zero render-pass descriptor and zero `MTLRenderCommandEncoder` are opened; every ticket remains `.Ready`, per-layer visibility is returned as all `false`, and `.Ok` is returned.
3. **Preserved semantics and shared encoding**: Per-layer scissor rect, region transform/orientation (`Region_Uniforms`), source texture binding, alpha blending (`Straight` or `Premultiplied`), and exact input draw order are preserved verbatim. No texture or pipeline sorting is performed because overlapping translucent layers are order-dependent. Single draws (`draw` and `draw_region`) retain their exact signatures and behavior and share the per-layer encoding helper (`encode_layer`) and encoder-open helper (`open_overlay_encoder`) with `draw_layers`.
4. **Consecutive pipeline-bind elision**: Within the single encoder, `setRenderPipelineState` is issued only when a visible layer's alpha pipeline differs from the previously bound pipeline (initially `nil`). Invisible layers emit no binds and do not break a same-alpha streak between surrounding visible layers.
5. **Independent ticket lifetime & zero transient allocations**: Visible tickets transition `.Ready -> .Bound` and each independently retains `cmd->retain()` (`+1` per visible ticket); invisible tickets remain `.Ready` with zero command retain. All preflight and planning storage uses fixed `[MAX_SLOTS]` (`16`) stack arrays with zero Odin heap or temporary-allocator allocations, zero extra Metal submits, zero CPU pixel work, and zero GPU waits.

---

## 2. Explicit Scope, Non-Goals, and Package Boundaries

### 2.1 Permitted Files (Strictly Under `pixel_buffer/`)

| Path | Role |
|---|---|
| `pixel_buffer/decisions/batch.odin` (new) | Pure, platform-free, zero-import fixed-width batch preflight, pipeline-bind accounting, and atomic commit (`Batch_Layer_Input`, `Batch_Request`, `Batch_Result`, `draw_fail_status`, `prepare_batch`, `finish_batch`). Shared verbatim by production, differential vectors, and ITF replay. |
| `pixel_buffer/decisions/batch_test.odin` (new) | Pure unit and seeded property tests for `batch.odin` (`@(test)` on its own line; no build tag). |
| `pixel_buffer/api.odin` (edit) | Add public `MAX_LAYERS`, `Layer`, `Batch_Result`; append `pipeline_binds: u64` to `Counters` (compiled out under `PIXEL_BUFFER_COUNTERS=false`); add `@(private)` fault field `layer_source_device: int` to `Fault_Plan`. Zero changes to existing public signatures or enum discriminants. |
| `pixel_buffer/pool.odin` (edit) | Add public `draw_layers`; factor shared `@(private)` helpers `source_aliases_target`, `open_overlay_encoder`, `encode_layer`; add `@(private)` `observe_frame`, `observe_layer_source`, `encode_batch`. Preserve `draw`, `draw_region`, `draw_impl`, `draw_preflight`, `observe_draw`, and all existing mutation anchors verbatim. |
| `pixel_buffer/batch_test.odin` (new) | Same-package `#+test` + `#+build darwin` tests for private fault seams (`pass`, `encoder`, `encoder_foreign`, `device_mixup`, `layer_source_device`, source-target aliasing including Linear Copy `staging_buf`), pool/owner/reentry/thread guards, skipped-layer validation, zero transient Odin allocations, and balanced counters. |
| `pixel_buffer/benchmark_test.odin` (edit) | Preserve `test_benchmark_direct_vs_copy` and `test_benchmark_region` untouched; add `@(test) test_benchmark_batch` gated by `#config(PIXEL_BUFFER_BATCH_BENCH, false)`. |
| `pixel_buffer/batch/design.md` | This design document (`design-review.md`, `implementation.md`, `tests.md`, `review.md` added by later workflow stages). |
| `pixel_buffer/batch/Batch.lean` | Independent mathematical model, 12 audited Lean 4 theorems, and canonical TSV vector emitter. |
| `pixel_buffer/batch/batch.qnt` | Independent Quint model (4 slots, 2 command slots, directed runs, seeded random simulation). |
| `pixel_buffer/batch/vectors/main.odin` | Headless Odin differential vector producer (debug and speed). |
| `pixel_buffer/batch/replay/main.odin` | Headless strict ITF replay driver using pinned `vendor/raven/quint-odin`. |
| `pixel_buffer/batch/probe/main.odin` | Minimal production-only external link probe exercising `draw_layers` and the full public lifecycle without `gputest` or Metal imports. |
| `pixel_buffer/batch/consumer/{main,fixture,oracle}.odin` | External public-API Metal readback consumer verifying byte-exact sequential parity and independent CPU pixel oracle under `MTL_DEBUG_LAYER=1` (debug and speed). |
| `pixel_buffer/batch/check.py` (+ `check_*.py`, `test_*.py`) | Foreground verification runner, nested `pixel_buffer/region/check.py` invocation with fresh evidence, pristine/failing/restored mutations, benchmark statistical analysis, verdict-parser self-tests, and atomic `manifest.json` publisher. |

### 2.2 Explicit Non-Goals and Forbidden Edits

- Do **not** modify `pixel_buffer/decisions/decisions.odin`, `pixel_buffer/decisions/region.odin`, `pixel_buffer/decisions/staging.odin`, `pixel_buffer/decisions/staging_test.odin`, `pixel_buffer/optimization_test.odin`, `pixel_buffer/optimization/`, `pixel_buffer/draw.metal`, `pixel_buffer/draw.odin`, `pixel_buffer/cv.odin`, `pixel_buffer/Decisions.lean`, `pixel_buffer/lifecycle.qnt`, `pixel_buffer/probe/main.odin`, `pixel_buffer/check.py`, or any file under `pixel_buffer/region/`.
- Do **not** modify any file outside `pixel_buffer/` (no edits to `gpu/`, `metal/`, `window/`, `ui/`, `gputest/`, `vendor/`, `mise.toml`, `.riela/`, git state, installed tools, or system settings).
- No Metal types (`MTL.*`), CoreVideo types, encoders, textures, or completion hooks in public additions.
- No cross-pool batching (every ticket in a batch must belong to the same `Pool`), no implicit eviction, no extra command submission or GPU wait, no CPU pixel access/conversion, no dynamic heap allocations or unbounded buffers, no new linked frameworks (strict 8-library `otool -L` allowlist preserved).

### 2.3 Preserved Parent Anchors and Test Discovery

- `pixel_buffer/decisions/decisions.odin` (11 anchors in `pixel_buffer/check.py`): untouched.
- `pixel_buffer/decisions/region.odin` (4 anchors in `pixel_buffer/region/check_{mutations,native}.py`): untouched.
- `pixel_buffer/draw.metal` (`return tex.sample(s, uv);`): untouched.
- `pixel_buffer/pool.odin`:
  - `CFRelease(lease.input)\n\t\tbump(&totals.input_released)` in `retire_slot`: untouched.
  - `NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)` (required to occur **exactly once** by `pixel_buffer/region/check_native.py`): lives **once** inside the shared `@(private) encode_layer` helper called by both `encode_draw` and `encode_batch`.
- Every new `@(test)` in `pixel_buffer/decisions/batch_test.odin`, `pixel_buffer/batch_test.odin`, and `pixel_buffer/benchmark_test.odin` places `@(test)` on its own line to satisfy `pixel_buffer/check.py:declared_tests`, and uses `#+build darwin` only on Darwin files (never `//+build` with non-darwin tags).

### 2.4 Exact Dependency Closures

Checked via `.agents/skills/odin-package-design/scripts/deps.py --collection gekko=. --forbid-tests-under .`:

- All 6 parent closures (`decisions`, `pixel_buffer`, `probe`, `consumer`, `vectors`, `replay`) remain **identically unchanged**:
  - `pixel_buffer/decisions`: `{pixel_buffer/decisions}`, forbidding `{gpu, metal, gputest, window, ui}`.
  - `pixel_buffer`: `{gpu, metal, pixel_buffer, pixel_buffer/decisions}`, forbidding `{gputest, window, ui, pixel_buffer/replay, pixel_buffer/vectors, pixel_buffer/consumer, pixel_buffer/probe, pixel_buffer/batch}`.
- New `pixel_buffer/batch/` closures:
  - `pixel_buffer/batch/vectors`: `{pixel_buffer/decisions, pixel_buffer/batch/vectors}`, forbidding `{gpu, metal, gputest, window, ui}`; `otool -L` strictly `["/usr/lib/libSystem.B.dylib"]`.
  - `pixel_buffer/batch/replay`: `{pixel_buffer/decisions, pixel_buffer/batch/replay, vendor/raven/quint-odin}`, forbidding `{gpu, metal, gputest, window, ui}`; `otool -L` strictly `["/usr/lib/libSystem.B.dylib"]`.
  - `pixel_buffer/batch/probe`: `{gpu, metal, pixel_buffer, pixel_buffer/decisions, pixel_buffer/batch/probe}`, forbidding `{gputest, window, ui, pixel_buffer/replay, pixel_buffer/batch/replay}`; `otool -L` strictly within the 8 allowed libraries (`Metal`, `Foundation`, `CoreGraphics`, `CoreFoundation`, `CoreVideo`, `IOSurface`, `libSystem.B.dylib`, `libobjc.A.dylib`).
  - `pixel_buffer/batch/consumer`: `{gpu, gputest, gputest/lifecycle, metal, pixel_buffer, pixel_buffer/decisions, pixel_buffer/batch/consumer}`, forbidding `{window, ui, pixel_buffer/replay, pixel_buffer/batch/replay}`; `otool -L` strictly within the 8 allowed libraries; `consumer/main.odin` and `consumer/oracle.odin` statically forbidden from importing `Metal`, `darwin`, `ObjectiveC`, or `foreign` blocks (fixture CV calls isolated to `consumer/fixture.odin`).

---

## 3. Public and Pure Decision APIs

### 3.1 Public Additions (`pixel_buffer/api.odin` and `pixel_buffer/pool.odin`)

No existing public type, enum discriminant, or procedure signature changes. New declarations:

```odin
// Maximum layers in one ordered batch, matching the pool's maximum slot capacity (16).
MAX_LAYERS :: dec.MAX_SLOTS

// One ordered region draw entry in a batch.
Layer :: struct {
	ticket: Ticket,
	alpha:  Alpha,
	region: Region,
}

// Per-layer visibility returned by draw_layers without heap allocation.
// On any error or when all layers are clipped empty, encoded == 0 and all visible[i] == false.
// On success, encoded equals the number of true entries in visible[:len(layers)],
// visible[i] is true iff layer i was encoded and transitioned Ready -> Bound,
// and visible[i] is always false for i >= len(layers).
Batch_Result :: struct {
	encoded: int,
	visible: [MAX_LAYERS]bool,
}

// Encode an ordered bounded slice of region draws (1..=pool.capacity) from one pool
// onto one borrowed NotEnqueued command and initialized color target in at most one
// overlay render pass. All-or-nothing preflight validates every layer including skipped
// layers. Returns (Ok, {}) with zero encoders opened when all layers clip empty.
draw_layers :: proc(
	p: ^Pool,
	r: ^gpu.Renderer,
	cmd: ^gpu.Command,
	target: ^gpu.Target,
	layers: []Layer,
) -> (status: Status, result: Batch_Result)
```

**Counters addition (`pixel_buffer/api.odin`)**:
- Append `pipeline_binds: u64` to `Counters` (preserving `#assert(size_of(Counters) == COUNTER_FIELDS * size_of(u64))`).
- Incremented once per `enc->setRenderPipelineState(pipeline)` call inside `encode_layer` (shared by `draw`, `draw_region`, and `draw_layers`).
- Compiled out completely when `PIXEL_BUFFER_COUNTERS == false` (verified by `-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors` builds in the `deps` stage).

**Private fault seam addition (`pixel_buffer/api.odin`)**:
- Append `layer_source_device: int` to `@(private) Fault_Plan`. Used exclusively inside `@(private) observe_layer_source` via `should_fail(&faults.layer_source_device)` so single-GPU machines can deterministically inject per-layer foreign source-texture device failure at any layer index.
- All legacy fault seams (`pass`, `encoder`, `encoder_foreign`, `device_mixup`, etc.) remain unchanged and apply uniformly to both single and batched draws.

### 3.2 Pure Decision Module (`pixel_buffer/decisions/batch.odin`)

Zero imports, `"contextless"`, fixed `[MAX_SLOTS]` inline arrays, total on all inputs:

```odin
package gekko_pixel_buffer_decisions

Batch_Layer_Input :: struct {
	ticket:      Ticket,
	alpha:       u8,        // 0 Straight, 1 Premultiplied
	destination: Pixel_Rect,
	clip:        Pixel_Rect,
	orientation: u8,
	source_fail: Draw_Fail, // .None, .Device (unowned source), or .Target (source-target alias)
}

Batch_Request :: struct {
	status:         Status,
	count:          u32, // 0 on error; len(layers) in 1..=capacity on Ok
	visible_count:  u32, // 0..=count
	pipeline_binds: u32, // exact consecutive-deduplicated pipeline bind count (0 iff visible_count == 0)
	slots:          [MAX_SLOTS]u32,
	alphas:         [MAX_SLOTS]u8,
	plans:          [MAX_SLOTS]Region_Plan,
}

Batch_Result :: struct {
	status:  Status,
	encoded: u32,
	visible: [MAX_SLOTS]bool,
	fx:      Effects,
}

draw_fail_status :: proc "contextless" (f: Draw_Fail) -> Status

prepare_batch :: proc "contextless" (
	s: ^State,
	frame_fail: Draw_Fail,
	tw, th: u64,
	layers: []Batch_Layer_Input,
) -> Batch_Request

finish_batch :: proc "contextless" (
	s: ^State,
	req: Batch_Request,
	enc_fail: Draw_Fail,
) -> Batch_Result
```

**Exact `draw_fail_status` mapping** (matching `apply_draw` in `decisions.odin`):
`.None -> .Ok`, `.Input -> .Input`, `.Device -> .Device`, `.Target -> .Target`, `.Encoding -> .Encoding`, `.Phase -> .Phase`, any other raw value -> `.Input`.

**Exact `prepare_batch` behavior** (read-only; never mutates `s`; returns zeroed `Batch_Request{status = err}` on any rejection):
1. If `s.active_owner == 0`: return `{status = .Closed}`.
2. If `s.capacity < 1 || s.capacity > MAX_SLOTS || len(layers) == 0 || len(layers) > s.capacity || len(layers) > MAX_SLOTS`: return `{status = .Input}`.
3. If `frame_fail != .None`: return `{status = draw_fail_status(frame_fail)}`.
3b. If `tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS`: return `{status = .Target}`. *(Enforces §4.1 Priority 8 > Priority 9 identically in pure calls even when `frame_fail == .None` and layer 0 is invalid.)*
4. Maintain `seen_mask: u32`, `has_last_alpha := false`, `last_alpha: u8`. For `layer, i in layers`:
   - `idx, gate := ticket_gate(s, layer.ticket)`; if `gate != .Ok` return `{status = gate}`.
   - If `s.slots[idx].phase != .Ready`: return `{status = .Phase}`.
   - `bit := u32(1) << u32(idx)`; if `(seen_mask & bit) != 0`: return `{status = .Duplicate}`.
   - If `layer.alpha > 1`: return `{status = .Input}`.
   - If `layer.source_fail != .None`: return `{status = draw_fail_status(layer.source_fail)}`.
   - `plan := plan_region(tw, th, layer.destination, layer.clip, layer.orientation)`; if `plan.status != .Ok`: return `{status = plan.status}`.
   - Record `seen_mask |= bit`, `req.slots[i] = u32(idx)`, `req.alphas[i] = layer.alpha`, `req.plans[i] = plan`.
   - If `plan.visible`:
     - `req.visible_count += 1`
     - If `!has_last_alpha || last_alpha != layer.alpha`: `req.pipeline_binds += 1; last_alpha = layer.alpha; has_last_alpha = true`.
5. Set `req.status = .Ok`, `req.count = u32(len(layers))`, return `req`.

**Exact `finish_batch` behavior** (total and atomic):
1. If `req.status != .Ok`: return `{status = req.status}` (state unchanged, `fx = {}`).
2. If `req.visible_count == 0`: return `{status = .Ok}` (all-hidden no-op; state unchanged, `encoded = 0`, `visible = {}`, `fx = {}`, even if `enc_fail != .None`).
3. If `enc_fail != .None`: return `{status = draw_fail_status(enc_fail)}` (encoder setup rollback; state unchanged, `encoded = 0`, `visible = {}`, `fx = {}`).
4. Defensive total validation before any state mutation:
   - Require `s.active_owner != 0` (else `.Closed`).
   - Require `s.capacity >= 1 && s.capacity <= MAX_SLOTS` (else `.Input`) **before** any unsigned conversion of `s.capacity` (preventing negative `s.capacity` wrap on arbitrary pure inputs), then require `req.count >= 1 && u64(req.count) <= u64(s.capacity)` (else `.Input`).
   - Scan `i in 0 ..< req.count` for visible entries (`req.plans[i].visible`): verify `u64(req.slots[i]) < u64(s.capacity)` (else `.Stale`), slot not repeated in `seen_mask` (else `.Duplicate`), `s.slots[slot].phase == .Ready` (else `.Phase`), and total visible entries equals `req.visible_count` (else `.Input`).
5. Infallible atomic commit loop: for every `i in 0 ..< req.count` with `req.plans[i].visible`, set `s.slots[req.slots[i]].phase = .Bound`, `res.visible[i] = true`, `res.encoded += 1`. Set `res.status = .Ok`, `res.fx.cmd_acq = u64(res.encoded)`, return `res`.

---

## 4. Concrete Invariants, Error Ordering, Ownership, and Shared Encoding

### 4.1 Explicit Error Precedence for `draw_layers`

First matching failure wins deterministically. Every rejection returns `(err, {})` with zero encoder opens, zero primitive draws, zero command retains, and zero ledger or target mutations:

| Priority | Guard | Status |
|---|---|---|
| 1 | `p == nil` or moved (`p.self != p`) or wrong thread (`p.thread != thread_id()`) | `.Owner` |
| 2 | Reentry while `p.busy == true` | `.Busy` |
| 3 | Uninitialized / closed pool (`p.self == nil \|\| p.state == nil`) | `.Closed` |
| 4 | Invalid layer count (`len(layers) == 0 \|\| len(layers) > n.ledger.capacity`) | `.Input` |
| 5 | Nil shared frame handle (`r == nil \|\| cmd == nil \|\| target == nil`) | `.Input` |
| 6 | Unready renderer, `faults.device_mixup`, `borrow_device(r) != n.device`, `!owns_command(r, cmd)`, or `!owns_texture(r, target)` | `.Device` |
| 7 | Command status `!= .NotEnqueued` | `.Phase` |
| 8 | Target extent outside `1..16384`, `gpu.check_overlay != .None`, `target->arrayLength() != 1`, `target->parentTexture() != nil`, or `target->buffer() != nil` | `.Target` |
| 9 (per layer `i = 0 ..< len(layers)` in strict index order) | **9a.** `ticket.owner != active_owner` | `.Owner` |
| | **9b.** `ticket.slot >= capacity \|\| ticket.generation == 0 \|\| ticket.generation != sl.gen` | `.Stale` |
| | **9c.** `sl.phase == .Vacant` (matching generation) | `.Duplicate` |
| | **9d.** `sl.phase != .Ready` (`Bound` or `In_Flight`) | `.Phase` |
| | **9e.** Ticket slot already seen in `layers[0..<i]` (including hidden earlier layers) | `.Duplicate` |
| | **9f.** `u8(layer.alpha) > u8(Alpha.Premultiplied)` | `.Input` |
| | **9g.** `!gpu.owns_texture(r, lease.texture)` or `should_fail(&faults.layer_source_device)` | `.Device` |
| | **9h.** Source aliases target (`target == tex`, `target->rootResource() == tex`, `lease.staging_buf != nil && target->rootResource() == lease.staging_buf`, or both IOSurfaces non-nil with `target_surf == src_surf \|\| (src_id != 0 && IOSurfaceGetID(target_surf) == src_id)`) | `.Target` |
| | **9i.** `u8(layer.region.orientation) > 7` | `.Input` |
| | **9j.** `d.width <= 0 \|\| d.height <= 0 \|\| c.width < 0 \|\| c.height < 0` | `.Dimensions` |
| | **9k.** Unrepresentable `i64` upper endpoint (`a > max(i64) - len` on any axis of `destination` or `clip`) | `.Overflow` |
| | *(If 9a–9k pass and `hx <= lx \|\| hy <= ly`, layer `i` is valid and skipped: `visible = false`.)* | *(continue)* |
| 10 | All layers invisible (`visible_count == 0`): return `(.Ok, {})`, **no pass/encoder opened** | `.Ok` |
| 11 | `gpu.overlay_pass(target) == nil` or `gpu.begin_overlay(cmd, pass) == nil` (including `faults.pass`/`faults.encoder`) | `.Encoding` |
| 12 | `!gpu.owns_encoder(r, enc)` (including `faults.encoder_foreign`); opened encoder is ended once via `gpu.end_overlay` before returning | `.Device` |
| 13 | Infallible draw loop + atomic ledger commit + per-visible `cmd->retain()` | `.Ok` |

**Exact `draw_layers` native preflight and observation sequence** (preventing any unchecked lease indexing, any out-of-bounds `inputs` indexing, any misreported error from zeroed `inputs[i]`, or any fault consumption past an earlier failure):
1. **Priorities 1–3 (Pool guard)**: `st, n := enter(p)`; if `st != .Ok` return `(st, {})`; `defer leave(p)`; `NS.scoped_autoreleasepool()`.
2. **Priority 4 (Count short-circuit before frame observation and before indexing `inputs`)**: If `len(layers) == 0 || len(layers) > n.ledger.capacity || len(layers) > dec.MAX_SLOTS`, return `(.Input, {})` immediately without calling `observe_frame`, without touching `faults.device_mixup` or `faults.layer_source_device`, and without indexing `inputs`.
3. **Priorities 5–8 (Shared frame observation)**: Call `frame_fail := observe_frame(n, r, cmd, target, &size)` (initializing `size = {0, 0}` on failure; validating non-nil handles, renderer/device/command/target ownership, `cmd->status() == .NotEnqueued`, target width/height in `1..MAX_AXIS`, `gpu.check_overlay`, `arrayLength == 1`, `parentTexture == nil`, `buffer == nil`).
4. **Priority 9 (Per-layer native observation loop — skipped completely when `frame_fail != .None`)**: Declare stack `inputs: [dec.MAX_SLOTS]dec.Batch_Layer_Input`. Only if `frame_fail == .None`, initialize `seen_mask: u32` and iterate `layer, i in layers`:
   - **Populate `inputs[i]` first** with all raw fields (`ticket = to_dec_ticket(layer.ticket)`, `alpha = u8(layer.alpha)`, `destination = layer.region.destination`, `clip = layer.region.clip`, `orientation = u8(layer.region.orientation)`, `source_fail = .None`) **before** any early `break` (so `dec.prepare_batch` sees layer `i`'s actual raw fields rather than zeroed `ticket.owner == 0`).
   - **9a–9c**: `idx, gate := dec.ticket_gate(&n.ledger, inputs[i].ticket)`; if `gate != .Ok { break }`.
   - **9d**: if `n.ledger.slots[idx].phase != .Ready { break }`.
   - **9e**: `bit := u32(1) << u32(idx)`; if `(seen_mask & bit) != 0 { break }`.
   - **9f**: if `inputs[i].alpha > u8(Alpha.Premultiplied) { break }`.
   - **9g–9h (safe lease indexing)**: `inputs[i].source_fail = observe_layer_source(n, &n.leases[idx], r, target)`; if `inputs[i].source_fail != .None { break }`.
   - **9i–9k (geometry validation)**: if `dec.plan_region(size[0], size[1], inputs[i].destination, inputs[i].clip, inputs[i].orientation).status != .Ok { break }`.
   - Record `seen_mask |= bit`.
5. **Single authoritative pure preflight**: Call `req := dec.prepare_batch(&n.ledger, frame_fail, size[0], size[1], inputs[:len(layers)])` (with `size == {0, 0}` whenever `frame_fail != .None`).
6. **Priorities 10–13 (Encode & atomic commit)**: If `req.status == .Ok && req.visible_count > 0`, bump `totals.draw_requests` by `u64(req.visible_count)` and run `enc_fail = encode_batch(n, r, cmd, target, &req)`. Commit via `res := dec.finish_batch(&n.ledger, req, enc_fail)`. If `res.status != .Ok`, return `(status_of(res.status), {})`. Otherwise retain `cmd->retain()` once per visible slot (`res.visible[i] == true`), set `n.leases[req.slots[i]].command = cmd`, bump `totals.command_retained` per visible slot, copy `res.visible[:req.count]` into `out.visible` with `out.encoded = int(res.encoded)`, and return `(.Ok, out)`.

Thus no invalid ticket can ever index `n.leases`, no frame failure or earlier-layer failure (including 9i–9k geometry failures) can consume `faults.layer_source_device`, and `dec.prepare_batch` remains the single authoritative decision reducer for every outcome.

### 4.2 Shared Encoding Architecture (`pixel_buffer/pool.odin`)

Both `encode_draw` (single `draw`/`draw_region`) and `encode_batch` (`draw_layers`) share two `@(private)` helpers:

1. **`open_overlay_encoder(r, cmd, target) -> (enc: ^gpu.Encoder, fail: dec.Draw_Fail)`**:
   - Creates `gpu.overlay_pass(target)` (honoring `faults.pass`), nil -> `nil, .Encoding` (`0` encoder begins/ends).
   - Opens `gpu.begin_overlay(cmd, pass)` (honoring `faults.encoder`), nil -> `nil, .Encoding` (`0` encoder begins/ends).
   - `bump(&totals.encoder_begins)`.
   - Checks `gpu.owns_encoder(r, enc)` (honoring `faults.encoder_foreign`). On failure: calls `gpu.end_overlay(enc)`, `bump(&totals.encoder_ends)`, and returns `nil, .Device` (`1` begin, `1` end, `0` binds, `0` draws).
   - Otherwise returns `enc, .None`. Callers immediately install `defer { gpu.end_overlay(enc); bump(&totals.encoder_ends) }`.
   - **Invariant (No fallible operation after first primitive)**: Once `open_overlay_encoder` returns `.None`, neither `encode_draw` nor `encode_batch` contains any fallible operation, allocation, or early return before closing the encoder and committing the ledger.

2. **`encode_layer(n, enc, lease, alpha, plan, last_pipeline)`**:
   - Selects `pipeline := n.straight if alpha == .Straight else n.premultiplied`.
   - Calls `enc->setScissorRect({NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width), NS.UInteger(plan.height)})` — preserving the exact unique mutation anchor expected by `pixel_buffer/region/check_native.py`.
   - Packs stack `Region_Uniforms` (32 bytes, offsets `0, 8, 16, 24`, compile-time `#assert`ed).
   - If `last_pipeline^ != pipeline`: calls `enc->setRenderPipelineState(pipeline)`, sets `last_pipeline^ = pipeline`, and `bump(&totals.pipeline_binds)`.
   - Calls `enc->setFragmentTexture(lease.texture, 0)`, `enc->setFragmentBytes(([^]byte)(&params)[:size_of(params)], 0)`, and `enc->drawPrimitives(.Triangle, 0, 3)`, and `bump(&totals.draw_calls)`.

3. **Shared `encode_draw` and `encode_batch`**:
   - `encode_draw` calls `open_overlay_encoder`, installs deferred `end_overlay`, sets `last: ^MTL.RenderPipelineState = nil`, and calls `encode_layer`.
   - `encode_batch` calls `open_overlay_encoder`, installs deferred `end_overlay`, sets `last: ^MTL.RenderPipelineState = nil`, and iterates `i in 0 ..< req.count`, calling `encode_layer` for every layer with `req.plans[i].visible`.

4. **Shared `source_aliases_target(lease, target) -> bool`**:
   - Factored from `observe_draw` and called by both `observe_draw` and `observe_layer_source`, covering `target == tex`, `target->rootResource() == (^MTL.Resource)(tex)`, `lease.staging_buf != nil && target->rootResource() == (^MTL.Resource)(lease.staging_buf)`, and non-nil IOSurface equality / nonzero ID match. Never queries a nil surface and never equates two zero IDs.

### 4.3 Memory Ownership, Lifetime, and Retirement Invariants

All existing `pixel_buffer/design.md`, `pixel_buffer/region/design.md`, and `pixel_buffer/optimization/design.md` ownership rules hold unchanged, extended to batches:

- **I1 (Pool guard & autorelease)**: `draw_layers` enters `enter(p)` (`p.busy = true`), defers `leave(p)`, and opens `NS.scoped_autoreleasepool()` inside the busy guard. The single overlay encoder is ended and Objective-C temporaries are drained before clearing `p.busy`.
- **I2 (Zero transient Odin allocation)**: `inputs: [MAX_SLOTS]dec.Batch_Layer_Input`, `req: dec.Batch_Request`, `res: dec.Batch_Result`, `out: Batch_Result`, and `params: Region_Uniforms` are strictly fixed-size stack values. Zero calls to `context.allocator` or `context.temp_allocator` occur in `draw_layers`.
- **I3 (All-or-nothing atomicity)**: Either every visible layer in `layers` is encoded in order and transitions `.Ready -> .Bound` together, or zero primitives are emitted and zero slots change phase.
- **I4 (Independent per-visible command retain)**: On `(.Ok, result)` with `result.encoded == V > 0`, `cmd->retain()` executes exactly `V` times — once per visible slot — storing `n.leases[slot].command = cmd` and bumping `totals.command_retained` by `V`. Invisible slots retain zero references (`lease.command == nil`) and remain `.Ready`.
- **I5 (Independent retirement & ordering freedom)**: Tickets bound by the same `draw_layers` call retire completely independently via `cancel` (after definitive precommit discard of the entire `NotEnqueued` command) or `poll` (after commit, observing `.Submitted`, `.Completed`, or `.Error`), in any order including reverse order. Each retirement releases exactly its own `cmd->release()`, its path-specific image (Direct `CVMetalTexture` wrapper + `CVMetalTextureCacheFlush`, or Copy staging retirement via `dec.staging_retire`), and its `CFRelease(lease.input)`.
- **I6 (No premature destroy)**: `destroy(p)` returns `.Busy` as long as any slot is live — including any visible ticket bound by `draw_layers` or any invisible ticket left `.Ready`.
- **I7 (Exact counter conservation)**: At every external boundary:
  - `encoder_begins == encoder_ends`
  - `draw_requests >= draw_calls` (`draw_requests - draw_calls == failed_requested_visible_layers`)
  - On a successful `draw_layers` with `V > 0` visible layers and `R` consecutive alpha runs: `Δencoder_begins = Δencoder_ends = 1`, `Δdraw_requests = Δdraw_calls = Δcommand_retained = V`, `Δpipeline_binds = R` (`1 <= R <= V`).
  - On all-hidden `draw_layers` (`V == 0`) or preflight rejection: `Δencoder_begins = Δencoder_ends = Δpipeline_binds = Δdraw_requests = Δdraw_calls = Δcommand_retained = 0`.
  - After all tickets retire and pool destroys: every `*_made/*_retained/*_alloc` equals its matching `*_released/*_release`.
- **I8 (Staging isolation)**: Direct leases and Copy staging entries (`decisions/staging.odin`) are completely unaffected by batching; Copy staging entries remain `.In_Use` until their owning ticket retires via `retire_slot` after terminal `poll` or authorized `cancel`.

---

## 5. Formal Verification Plan

### 5.1 Audited Raven Lean Proofs (`pixel_buffer/batch/Batch.lean`)

Verified via `.raven/raven lean prove pixel_buffer/batch/Batch.lean` (warnings fatal + pinned `vendor/raven/lean-odin/audit_axioms.py` permitting only standard Lean axioms; zero `sorry`, `axiom`, `native_decide`, or `unsafe`), followed by positional `mise exec -- lean --run pixel_buffer/batch/Batch.lean <keys.tsv>` (matching `pixel_buffer/Decisions.lean` and `pixel_buffer/region/Oracle.lean`) on identical SHA-256-verified source.

**Independent mathematical model**: Defines `PoolState`, `WellFormed`, `liveInput`, `liveImage`, `liveCmd`, `planRegion` (over unbounded `Int` with explicit `maxI = 2^63 - 1`), declarative `BatchEligible` (including `activeOwner ≠ 0`, `1 ≤ capacity ≤ 16`, `1 ≤ layers.length ≤ capacity`, `frameFail = 0`, `1 ≤ tw ≤ 16384`, `1 ≤ th ≤ 16384`, and per-layer validity/uniqueness), `alphaRuns` (mathematical run count over the visible subsequence), `prepareBatch` (mirroring Step 3b target extent check `tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384 → Target (19)` immediately after `frameFail ≠ 0`, then structural list recursion with `seen` set), and `finishBatch`.

**Required universally-quantified theorem inventory (12 theorems)**:

1. `batch_closed_rejected`: Closed pool (`activeOwner = 0`) rejects with `Closed (2)`, leaving state unchanged and `cmdAcq = 0`.
2. `batch_count_bounds`: Live pool with `capacity ∉ 1..16`, `layers = []`, `layers.length > capacity`, or `layers.length > 16` rejects with `Input (4)`, leaving state unchanged and `cmdAcq = 0`.
3. `batch_frame_precedence`: Live pool with valid count and `frameFail ≠ 0` rejects with `drawFailStatus frameFail` regardless of target extents `(tw, th)` or layer validity/visibility.
4. `batch_target_extent_precedence`: Live pool with valid count, `frameFail = 0`, and out-of-range target extent (`tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384`) rejects with `Target (19)` regardless of layer validity or visibility (locking §4.1 Priority 8 > Priority 9).
5. `batch_prepare_ok_iff_eligible`: `prepareBatch` succeeds (`status = Ok`) **iff** `BatchEligible` holds for the frame and all layers (proving all-or-nothing preflight across valid target extents and unique `Ready` tickets, alphas, sources, and geometries including skipped layers).
6. `batch_first_failure_precedence`: On a live pool with valid count, `frameFail = 0`, valid `tw, th ∈ 1..16384`, and `prefix ++ bad :: tail` where `prefix` is valid with distinct slots and `bad` fails with `e ≠ 0`, `prepareBatch` returns `e` regardless of `tail` (proving deterministic index-order precedence and invalid-later-layer rejection).
7. `batch_duplicate_slot_rejected`: Any batch containing two distinct indices resolving to the same valid `Ready` slot is rejected (`Duplicate (17)` or an earlier error), even when either or both layers clip empty (`visible = false`).
8. `batch_all_hidden_noop`: When `BatchEligible` holds and every layer clips empty, `visibleCount = 0`, `pipelineBinds = 0`, encoder is never requested, and `finishBatch` returns `Ok`, `encoded = 0`, all `visible = false`, `cmdAcq = 0`, and `nextState = s` regardless of `encFail`.
9. `batch_encoder_rollback`: When `prepareBatch` succeeds with `visibleCount > 0` and `encFail ≠ 0`, `finishBatch` returns `drawFailStatus encFail`, `encoded = 0`, all `visible = false`, `cmdAcq = 0`, and `nextState = s`.
10. `batch_commit_transition_and_conservation`: When `BatchEligible` holds, `visibleCount > 0`, and `encFail = 0`, `finishBatch` returns `Ok` with `encoded = visibleCount`, exact per-layer `visible`, every visible slot transitioning `Ready -> Bound` (preserving `gen` and `path`), every hidden and unreferenced slot unchanged, `WellFormed nextState`, `cmdAcq = encoded`, `liveCmd nextState = liveCmd s + cmdAcq`, and `liveInput`/`liveImage` unchanged.
11. `batch_pipeline_binds_exact`: On any valid batch, `pipelineBinds = alphaRuns (visibleAlphas)`; `visibleCount = 0 -> pipelineBinds = 0`; `visibleCount > 0 -> 1 <= pipelineBinds <= visibleCount`; uniform visible alpha yields `pipelineBinds = 1` even with interspersed hidden layers of different alpha.
12. `batch_rejection_preserves_state`: For every input where `finishBatch` returns `status ≠ Ok`, `nextState = s`, `encoded = 0`, all `visible = false`, and `cmdAcq = 0`.

### 5.2 Keyed Differential Vectors (`pixel_buffer/batch/vectors/main.odin`)

A deterministic Python generator creates a unique input-only TSV (`keys.tsv`, no result columns passed to Odin) and feeds it identically to:
- `mise exec -- lean --run pixel_buffer/batch/Batch.lean <keys.tsv>` (positional path argument, avoiding Lean CLI flag interference)
- `batch/vectors` built in `-debug`
- `batch/vectors` built in `-o:speed`
- an independent Python reference oracle.

**Required coverage**:
- Closed pool; capacities `1, 2, 4, 8, 16`; counts `0, 1, 2, 3, 4, 8, 16, capacity + 1, 17`.
- Every `frame_fail` (`None, Input, Device, Phase, Target`) × valid/invalid target extents × valid/invalid layers.
- Target extent precedence (Priority 8 > Priority 9): `(frame_fail = .None, tw/th ∈ {0, 16385, u64_max})` paired with invalid layer 0 (foreign owner, stale generation, vacant duplicate, non-Ready phase, invalid alpha `2`, `source_fail ∈ {Device, Target}`, invalid orientation `8`, invalid dimensions, overflow) — every such vector must return `Target (19)`.
- Multi-layer alpha patterns: all `Straight`, all `Premultiplied`, alternating `S,P,S,P`, grouped `S,S,P,P,S`, hidden-interleaved `S(vis), P(hid), S(vis)` (`pipeline_binds = 1`) and `S(vis), S(hid), P(vis)` (`pipeline_binds = 2`).
- All-hidden batches with `enc_fail ∈ {None, Encoding, Device}`.
- Duplicates (adjacent, non-adjacent, visible+visible, hidden+visible, visible+hidden, hidden+hidden).
- Every per-layer rejection at first, middle, and last index: `Owner`, `Stale` (out-of-range slot, `gen = 0`, `gen - 1`, `gen + 1`, `max(u64)`), `Duplicate` (vacant matching gen), `Phase` (`Bound`, `In_Flight`), invalid alpha (`2, 255`), `source_fail` (`Device`, `Target`), invalid orientation (`8, 255`), invalid dimensions (`d.w <= 0`, `d.h <= 0`, `c.w < 0`, `c.h < 0`), `Overflow` (`max(i64)` endpoint overflow), paired with simultaneous faults to lock precedence.
- All 8 orientations, touching half-open edges, negative origins, `1×1` and `16384×16384` targets, encoder failure rollback (`Encoding`, `Device`), plus fixed-seed randomized multi-layer vectors (seed recorded).

Every output column (`status`, `visible_count`, `pipeline_binds`, `encoded`, per-layer `visible`, per-layer `Region_Plan`, `fx.cmd_acq`, and full post-state slot array) must match identically across Lean, Odin debug, Odin speed, and Python.

### 5.3 Raven Quint Model (`pixel_buffer/batch/batch.qnt`) and Strict ITF Replay (`pixel_buffer/batch/replay/main.odin`)

Verified via `.raven/raven quint check pixel_buffer/batch/batch.qnt`, pinned `quint test --backend rust --seed <S> --max-samples 1` for directed tests, and pinned `quint run --backend rust --init init --step step --invariant safe --seed <S> --max-samples 100 --n-traces 100 --max-steps 50` for independent seeds `41` and `73` (invoked with `cwd=<trace_dir>` and bare relative `--out-itf` templates).

**Model structure**:
- Starts closed (`op = "init"`), models `capacity = 4` slots, 5 ticket registers (`0..3` live slots + `4` historical/stale ticket register), and 2 independent command slots (`cmd_slot ∈ {0, 1}`) with per-slot monotonic disposition tracking (`disp[c] ∈ {0=NotEnqueued, 1=Submitted, 2=Completed, 3=Error, 4=Discarded}`), matching `region.qnt`'s command disposition rule:
  - Cancelling a `.Bound` ticket bound to command slot `c` while `disp[c] == 0` transitions `disp[c]` `0 -> 4` (`Discarded`).
  - While `disp[c] == 4`, sibling `.Bound` cancels on `c` pass `cmd = 0` (`Not_Enqueued`) to the reducer so they retire cleanly, polls on `c` observe `cmd = 0` (`Pending` with zero submit edge while keeping `disp[c] == 4`), and any new `draw_batch` or `draw_single` targeting `c` observes `frame_fail = .Phase`.
  - Once all slots bound to `c` retire, `disp[c]` resets to `0` (`NotEnqueued`) for reuse.
- Operations: `open`, `destroy`, `acquire` (Direct/Copy + failure rollback), `draw_batch` (count `0..5`, raw tickets, alphas, regions, frame/source/encoder faults), `draw_single`, `cancel`, `poll`.
- Tracks cumulative `tot: Fx`, `encoders_opened`, `encoders_ended`, `draws_emitted`, `pipeline_binds_total`, `batch_encoded`, `batch_visible`.
- Invariant `safe` verifies all-or-nothing semantics, `encoders_opened == encoders_ended`, `draws_emitted == tot.ca`, `tot.sub <= tot.ca`, exact pool/input/image/command conservation, monotone generations, slot-command binding consistency, and zero mutation on rejection/all-hidden/encoder failure.

**5 named directed Quint tests**:
1. `batchHappyAndReverseRetireTest`: 4-layer batch (`S,S,P,P` -> 1 encoder, 2 binds, 4 draws), submit, pending poll, busy destroy & submitted cancel rejections, completion, reverse poll (`3 -> 2 -> 1 -> 0`), destroy `Ok`.
2. `batchMixedHiddenAndCoalesceTest`: 3-layer `[S(vis), P(hid), S(vis)]` (1 encoder, **1** bind, 2 draws, hidden stays `Ready`), all-hidden batch with armed encoder fault (`Ok`, 0 encoders), `Ready` cancel of hidden slot while visible slots are `In_Flight`, completion of visible slots.
3. `batchPrecommitDiscardTest`: 3-layer batch onto command 0 (`NotEnqueued`), definitive discard (`cancel` slot 2 moves `disp[0]` `0 -> 4`), verify poll on sibling slot 1 returns `Pending` with `tot.sub == 0` and `draw_batch`/`draw_single` on command 0 returns `Phase`, then reverse `cancel` siblings (`1 -> 0`) resetting `disp[0] -> 0`, clean destroy.
4. `batchRejectionsAndEncoderRollbackTest`: count `0` and `5`, frame faults (`Input`, `Device`, `Phase`, `Target`), duplicate ticket (including hidden duplicate), invalid later layer (alpha, orientation, dimensions, overflow, source alias, foreign source, stale, foreign owner), pass/encoder failure (`Encoding`, 0/0 encoders), foreign encoder (`Device`, 1/1 encoders, 0 draws), verifying tickets stay `Ready` and subsequent retry succeeds.
5. `batchCompletionErrorAndStaleReuseTest`: 2-layer batch observing `Error` (`GPU_Error` terminal retirement on both, submit edge once each), slot reuse at gen 2, stale gen 1 rejected inside a mixed batch (`Stale`), valid retry, destroy, reopen (epoch 2), old-epoch ticket rejected with `Owner`.

**Strict ITF Replay (`pixel_buffer/batch/replay/main.odin`)**:
- Uses pinned `vendor/raven/quint-odin/{itf,driver,json_strict}.odin` with `require_exact_fields`, checked integer bounds, no duplicate JSON keys, fresh per-trace state and per-step arena, and `mem.Tracking_Allocator` asserting `leaks=0 bad_frees=0` in both `-debug` and `-o:speed` builds (matching `pixel_buffer/region/check_traces.py`).
- Drives production `dec.apply`, `dec.prepare_batch`, `dec.finish_batch`, `dec.prepare_region`, and `dec.finish_region` solely from action inputs and compares every state field, status, `visible`, `encoded`, `pipeline_binds`, native encoder/draw counts, cumulative effects, `dec.invariant`, and `dec.ledger_balanced`.
- Requires strictly nonzero random-trace coverage across multi-layer visible batches, mixed visible/hidden batches, all-hidden batches, pipeline-bind elision, every rejection class, precommit discard (including `disp[c] == 4` sibling cancel/redraw-Phase), pending/completed/error polls, slot reuse, and busy/ok destroy.
- Runs strict negative controls on both debug and speed replay binaries after all valid traces pass: falsified field (`STATE_MISMATCH` naming exact step & field), extra JSON field (`Unexpected_Field`), empty trace (`states: []` -> `BAD_TRACE`), init-only trace (`states: [states[0]]` -> `no transitions`), plus `.raven/raven quint shrink` on a deterministic failing trace verifying minimal failing prefix and identical `STATE_MISMATCH` on the reduced trace.

---

## 6. Hardware Acceptance and Failure Test Matrix

### 6.1 External Public-API Metal Consumer (`pixel_buffer/batch/consumer/`)

Built and run in **both** `-debug` and `-o:speed` with `MTL_DEBUG_LAYER=1`, requiring `VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer`, zero validation diagnostics, and zero leaks/bad frees (`mem.Tracking_Allocator`).

Every pixel case compares completed Metal readback from `draw_layers` against **both**:
1. **Sequential twin-target Metal reference** (`N` calls to `draw_region` on an identical initialized target with identical layers): requires **0 mismatched bytes** across all 4 BGRA channels.
2. **Independent CPU pixel oracle** (`oracle.odin`, direct integer inequalities, original `D` center fractions, inverse rotation then reflection, f64 bilinear sampling by actual source pitch, Straight/Premultiplied source-over blending per layer): requires **0 tolerance** outside visible scissors and on 1:1 opaque pixel-center copies, and `<= 2` levels per channel per filtered/blended layer (capped at `<= 8` for multi-layer stacks).

**Required consumer test cases**:
- Single-layer Direct and Copy parity (Straight & Premultiplied, clipped & oriented).
- Heterogeneous 4-layer batch mixing Direct IOSurface (odd width, padded) + Copy non-IOSurface (poisoned padding) + differing source dimensions (`7×5`, `11×9`, `5×7`, `13×3`).
- All 8 orientations (`Identity .. Mirror_CW270`) composed in one 8-layer batch.
- Overlapping translucent layers (`alpha ∈ {0, 128, 255}`, Straight + Premultiplied) in both forward and reversed order, proving strict draw-order preservation (forward != reversed on overlap pixels).
- Pipeline-bind coalescing & switching: `S,S,S,S` (`pipeline_binds == 1`), `P,P,P,P` (`pipeline_binds == 1`), `S,P,S,P` (`pipeline_binds == 4`), `S,S,P,P` (`pipeline_binds == 2`), `S(vis), P(hid), S(vis)` (`pipeline_binds == 1`).
- Mixed visible + hidden clips (empty clip, out-of-bounds clip, touching half-open edge): exact `result.visible` mask, hidden tickets stay `Ready` and succeed on later retry or independent `cancel`.
- All-hidden batch: `Status.Ok`, `result.encoded == 0`, `Δencoder_begins == 0`, target pixels unchanged.
- Capacity 8 and 16 full batches (8-layer and 16-layer compositions on a 16-slot pool), verifying `Δencoder_begins == 1`, `Δdraw_calls == 8 / 16`, 0-byte diff vs sequential, and reverse retirement.
- Invalid later layer after valid visible layers: bad dimensions, overflow, bad orientation, bad alpha, duplicate ticket (visible and hidden), stale generation, foreign-pool owner, already-Bound ticket, count `0` and `capacity + 1`; verify exact `Status`, `result == {}`, zero encoder opens/draws/retains, target readback strictly unchanged after host submits command, and valid tickets succeed on retry.
- Precommit discard (`gt.discard` + reverse `cancel`), reverse retirement (`poll` `N-1 .. 0`), `destroy == .Busy` until all tickets drain, then `destroy == .Ok` with every counter balanced.

### 6.2 Same-Package Internal Tests (`pixel_buffer/batch_test.odin`)

- Pool guards: nil pool, copied/moved pool, wrong thread (`.Owner`), reentry inside CV release callback (`.Busy`), closed pool (`.Closed`).
- Frame guards: nil `r`/`cmd`/`target` (`.Input`), unready renderer / `faults.device_mixup` (`.Device`), committed/completed command (`.Phase`), target view (`parentTexture != nil`) / buffer-backed target (`.Target`), out-of-range axes (`.Target`).
- Per-layer source guards & fault non-consumption:
  - `faults.layer_source_device = 2` (later layer foreign device -> `.Device`, 0 encoders, ledger unchanged).
  - Source-target alias on first and later layers (identical texture, `rootResource`, Direct IOSurface ID match, Linear Copy `staging_buf` `rootResource` alias -> `.Target`, 0 encoders, ledger unchanged), including alias on a clipped-empty layer.
  - Fault non-consumption verification: arm `faults.layer_source_device = 1` and verify it remains strictly unconsumed (`faults.layer_source_device == 1`) when Priority 4 count fails (`len == 0` or `len > capacity`), when `observe_frame` fails (nil handle, `device_mixup`, submitted command, bad target), when an earlier layer fails ticket/phase/duplicate/alpha checks (9a–9f), or when an earlier layer fails geometry checks (9i–9k: invalid orientation, invalid dimensions, overflow) ahead of a valid later layer.
- Injected encoder failures:
  - `faults.pass = 1` and `faults.encoder = 1` on multi-layer visible batch -> `.Encoding`, `0/0` encoders, `0` binds/draws/retains, all tickets `Ready`, retry succeeds.
  - `faults.encoder_foreign = 1` on multi-layer visible batch -> `.Device`, `1/1` encoders, `0` binds/draws/retains, all tickets `Ready`, retry succeeds.
  - Armed `pass`/`encoder`/`encoder_foreign` faults on all-hidden batch -> `.Ok`, `0/0` encoders, fault counter unconsumed.
- Zero transient Odin allocations: `Bench_Probe` + `mem.Tracking_Allocator` wrapping `context.allocator` and `context.temp_allocator` during `draw_layers` assert `allocations == 0`, `resizes == 0`, `bytes == 0`.
- Legacy single-draw fault seams and `pool_test.odin` preserved 100%.

### 6.3 Production Link Probe (`pixel_buffer/batch/probe/main.odin`)

Minimal external application linking `pixel_buffer` and `gpu` (no `gputest`, no Metal/CV imports) exercising `init`, `acquire`, `draw`, `draw_region`, `draw_layers` (empty count `.Input`, nil handles `.Input`, valid `Layer` / `Batch_Result` / `MAX_LAYERS` types), `cancel`, `poll`, `destroy`, `counters`, and `reset_counters`, executed under `MTL_DEBUG_LAYER=1` verifying `MTLDebug*` and `BATCH_PROBE ok=true`.

---

## 7. Performance Benchmark and Adoption Gate

### 7.1 Benchmark Fixture and Schedule (`test_benchmark_batch` in `pixel_buffer/benchmark_test.odin`)

Gated by `#config(PIXEL_BUFFER_BATCH_BENCH, false)` so parent `odin test`, `pixel_buffer/check.py`, and `pixel_buffer/region/check.py` remain completely unaffected. `test_benchmark_batch` must compile cleanly under `-vet -strict-style -warnings-as-errors` in all three build modes: `PIXEL_BUFFER_BATCH_BENCH=false` (parent tests), `PIXEL_BUFFER_BATCH_BENCH=true` + `PIXEL_BUFFER_COUNTERS=false` (`bench-speed` with `-vet-packages:<LOCAL>`), and `PIXEL_BUFFER_BATCH_BENCH=true` + `PIXEL_BUFFER_COUNTERS=true` (`bench-counts`, full closure `-vet`).

- **Matrix**: `path ∈ {Direct, Copy}` × `N ∈ {1, 2, 4, 8}` layers (pool `capacity = 8`).
- **Target & Sources**: `1920×1080` `.Shared` color target (`gt.make_color`); `N` distinct immutable `1280×720` BGRA IOSurface CVPixelBuffers (`3.69 MB` each, so 8 layers = `28.125 MiB << 64 MiB` `COPY_IDLE_MAX_BYTES`, avoiding idle-budget eviction thrash on Copy). Both `Direct` and `Copy` (`faults.no_surface = true`, `policy = .Allow_Copy`) use the exact same `N` source buffers, overlapping clipped `960×540` destination regions with distinct orientations and `.Straight` alpha on the shared target and command. `regions: [8]Region` are preallocated outside the frame loop.
- **Identical per-frame lifecycle for both arms (`seq` vs `batch`)**:
  1. `t0 := tick_now()`
  2. Acquire `N` layers from the shared pool into stack `imgs: [8]Image`.
  3. `gt.begin(&rig.f, &rig.k, &rig.c, size)` + `gt.open(.Clear, bg)` + `gt.end` (identical clear).
  4. `t_enc0 := tick_now()` → **Encode**:
     - `seq`: loop `i in 0 ..< N` calling `draw_region(pool, imgs[i].ticket, r, cmd, target, .Straight, regions[i])`.
     - `batch`: populate stack `layer_buf: [8]Layer` from `imgs[0..<N]` and `regions[0..<N]` **inside** `t_enc0..t_enc1`, then call `draw_layers(pool, r, cmd, target, layer_buf[:N])` (so `encode_ns` measures full caller API cost with zero hidden pre-assembly advantage).
     → `t_enc1 := tick_now()`.
  5. `t_sub0 := tick_now()` → **Commit to completion**: `gt.commit(&rig.k)` + `gt.wait(&rig.k)` → `t_sub1 := tick_now()`.
  6. Read `gt.gpu_interval(&rig.k)` (recorded separately as hardware `gpu_ns` when valid; never conflated with CPU wall time).
  7. `gt.close(&rig.k)` + terminal observation `poll` on all `N` tickets (`== .Ok`).
  8. `t1 := tick_now()`.
- **Recorded raw per-frame intervals**:
  - `encode_ns = tick_diff(t_enc0, t_enc1)` (CPU wall time)
  - `commit_wait_ns = tick_diff(t_sub0, t_sub1)` (CPU wall time from commit through host wait — **never** claimed as GPU device time)
  - `total_ns = tick_diff(t0, t1)` (full frame acquire through terminal poll)
  - `gpu_ns` / `gpu_valid` (supplementary Metal GPU timestamps when valid).
- **Parity outside timing**: Before timing each `(path, N)` config, run 1 `seq` frame and 1 `batch` frame with full BGRA readback and require **0 mismatched bytes** across all `8,294,400` bytes and exact `img.path == expected_path`.
- **Warmup & Rotating Paired Rounds**: `12` warmup pairs excluded, followed by **6 paired rounds × 60 pairs/round** (`360` measured pairs per `(path, N)` config). Pair `j` in round `r` alternates `(seq, batch)` when `(j + r) % 2 == 0` and `(batch, seq)` when `(j + r) % 2 == 1`.
- **Memory after drain**: Sample `gt.memory(&rig.f)` (requiring `device_valid`, `resident_valid`, `resident_max_valid`) at: `mem_init` (after setup + pool init, before warmup), `mem_after_round[r]` (after draining round `r ∈ 0..5` and autorelease pool drain, with all tickets retired), and `mem_post_destroy` (after `destroy(&pool)` and autorelease pool drain), emitting structured `MEMORY` lines for every `(path, N)` config.

### 7.2 Separate Speed vs Accounting Builds

1. **Uninstrumented Speed Run (`bench-speed`)**:
   - `-o:speed -define:PIXEL_BUFFER_BATCH_BENCH=true -define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_batch -define:PIXEL_BUFFER_COUNTERS=false -define:ODIN_TEST_TRACK_MEMORY=false -vet -strict-style -warnings-as-errors -vet-packages:<LOCAL>`, `MTL_DEBUG_LAYER=0`.
   - Authoritative source for all timing metrics, memory-after-drain metrics, and adoption verdict.
2. **Validated Accounting Run (`bench-counts`)**:
   - `-o:speed -define:PIXEL_BUFFER_BATCH_BENCH=true -define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_batch -define:PIXEL_BUFFER_COUNTERS=true -define:ODIN_TEST_TRACK_MEMORY=true -vet -strict-style -warnings-as-errors`, `MTL_DEBUG_LAYER=1`.
   - Explicitly emits `VALIDATION device_class=<dev_cls> command_class=<cmd_cls>` using `ObjC.class_getName(ObjC.object_getClass(...))` (matching `test_metal_validation_classes`), requiring `device_class=MTLDebugDevice` and `command_class=MTLDebugCommandBuffer` with zero Metal validation diagnostics.
   - Requires zero Odin heap/temp allocations and zero resizes during `acquire`/`draw`/`poll`, zero leaks/bad frees on teardown, strictly balanced importer and staging counters after pool destroy, and exact per-round deltas (for `F = 60` frames of `N` visible layers; `submits = F*N` denotes `totals.submits_observed` — one submission-observation edge per retired ticket — across `F` GPU command commits per round, 1 GPU commit per frame in both arms):
     - `seq`: `encoders = F*N`, `pipeline_binds = F*N`, `draw_requests = F*N`, `draws = F*N`, `commands = F*N`, `submits_observed = F*N`, `gpu_commits = F`.
     - `batch`: `encoders = F`, `pipeline_binds = F`, `draw_requests = F*N`, `draws = F*N`, `commands = F*N`, `submits_observed = F*N`, `gpu_commits = F`.
     - Exact deltas: `Δencoders = -F*(N-1)`, `Δpipeline_binds = -F*(N-1)`, `Δdraw_requests = 0`, `Δdraws = 0`, `Δcommands = 0`, `Δsubmits_observed = 0`, `Δgpu_commits = 0`, `Δupload_calls = 0`, `Δupload_bytes = 0`.

### 7.3 Statistical Analysis and Adoption Verdict (`check_benchmark.py`)

From the raw `bench-speed` per-frame samples, compute and log for every `(path, N)` and interval (`encode_ns`, `commit_wait_ns`, `total_ns`):
- **Pooled** median, p95, IQR (`p75 - p25`), relative variability (`IQR / median`).
- **Paired** per-frame delta `batch_i - seq_i` median and p95, relative change `(batch_med - seq_med) / seq_med`, and per-round median sign consistency (`rounds_improved / 6`).
- **Memory after drain** per-round growth (`mem_after_round[5].device_allocated - mem_after_round[0].device_allocated`) and post-destroy return (`mem_post_destroy.device_allocated - mem_init.device_allocated`), plus resident and resident-max diagnostics.
- **Hardware context**: device name, unified memory, OS, SDK, Odin compiler version, flags, validation state, pitch, warmup, rounds, frames/round.

**Fail-closed adoption criteria (`VERDICT=ADOPT`)**:
1. **Byte-exact parity**: Passes for all 8 `(path, N)` configs (`0` mismatched bytes, exact expected path).
2. **Validated accounting**: `bench-counts` passes with `VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer`, zero validation diagnostics, exact encoder/bind/primitive/commit/upload deltas, zero transient allocations/resizes, zero leaks/bad frees, and strictly balanced importer and staging counters after pool destroy.
3. **Reproducible multi-layer improvement (`N ∈ {2, 4, 8}`, both `Direct` and `Copy`)**:
   - `encode_ns` pooled and paired median improves by at least **`5%` at `N = 2`**, **`15%` at `N = 4`**, and **`25%` at `N = 8`**, with `>= 5/6` rounds showing `batch_median < seq_median`, and variability `IQR / median <= 0.50`.
   - `encode_ns` tail (`p95`) does not regress: pooled `batch_p95 <= seq_p95 * 1.10` and paired delta `p95(batch_i - seq_i) <= 0.10 * seq_p95`.
4. **No single-layer regression (`N = 1`, both `Direct` and `Copy`)**:
   - `encode_ns` pooled and paired median delta `<= max(+5%, +2_000 ns)` (tightened from `+10_000 ns` so a `+30%` regression on ~15–35 µs single-layer encodes can never slip past the floor).
   - `encode_ns` tail (`p95`) does not regress: pooled `batch_p95 <= max(seq_p95 * 1.15, seq_p95 + 10_000 ns)` and paired delta `p95(batch_i - seq_i) <= max(0.15 * seq_p95, 10_000 ns)`.
5. **No `commit_wait_ns` or `total_ns` regression across all 8 `(path, N)` configs (`N ∈ {1, 2, 4, 8}`, both `Direct` and `Copy`)**:
   - `commit_wait_ns` pooled and paired median delta `<= +5%`; pooled `batch_p95 <= seq_p95 * 1.15` and paired delta `p95(batch_i - seq_i) <= 0.15 * seq_p95`.
   - `total_ns` pooled and paired median delta `<= +5%`; pooled `batch_p95 <= seq_p95 * 1.15`, paired delta `p95(batch_i - seq_i) <= 0.15 * seq_p95`, and variability `IQR / median <= 0.50`.
6. **Memory after drain (`N ∈ {1, 2, 4, 8}`, both `Direct` and `Copy`)**:
   - Every `gt.memory()` sample reports `device_valid == true`, `resident_valid == true`, and `resident_max_valid == true`.
   - Post-drain device memory across rounds does not grow unboundedly: `mem_after_round[5].device_allocated - mem_after_round[0].device_allocated <= 4 MiB`.
   - Post-destroy device memory returns within driver/cache tolerance: `mem_post_destroy.device_allocated <= mem_init.device_allocated + 8 MiB`.
7. **Inconclusive / Regression diagnosis**: If host noise/variability (`IQR / median > 0.50`, `p95 / median > 3.0`, or multi-layer `encode_ns` round consistency `< 5/6`) prevents a clean decision, emit `VERDICT=INCONCLUSIVE` with full per-round medians, p95s, IQR/median, memory deltas, and failing clauses and exit nonzero. If any median, `p95`, multi-layer improvement, or memory-after-drain gate fails under stable variability, emit `VERDICT=REGRESSION` with the full diagnostic breakdown and exit nonzero. Never recommend adoption unless every clause 1–6 passes.

---

## 8. Mutation Controls, Nested Region Verification, and Evidence Contract

### 8.1 Pristine / Failing / Restored Mutation Controls (`mutations` stage)

Every mutant runs inside a fresh isolated source view under `.raven` (never mutating the working checkout). Every single control executes three steps with SHA-256 hashes logged:
1. **Pristine**: build & run unmodified copy -> PASS.
2. **Failing**: apply one unique single-anchor edit, verify hash changed, build cleanly (compile/syntax errors fail the control), run -> FAIL with the **exact predicted** divergence.
3. **Restored**: restore exact pristine bytes, verify SHA-256 equals pristine digest, rebuild & run -> PASS.

**Mandatory mutation discriminators (7 controls)**:
1. `batch-dup-hidden` (`decisions/batch.odin`): gate `seen_mask |= bit` behind `if plan.visible` -> `batch/vectors` comparator disagrees with Lean at the exact first hidden-duplicate key (`Duplicate (17)` vs `Ok (0)`).
2. `batch-pipeline-elide` (`decisions/batch.odin`): mutate the branch condition `if !has_last_alpha || last_alpha != layer.alpha {` to `if !has_last_alpha || last_alpha != layer.alpha || true {` (keeping `has_last_alpha` and `last_alpha` referenced so the mutant compiles cleanly under `-vet -strict-style -warnings-as-errors`) -> `batch/vectors` comparator disagrees with Lean at the exact first same-alpha multi-layer key (`1` vs `2`).
3. `batch-commit-cmd-acq` (`decisions/batch.odin`): set `res.fx.cmd_acq = 0` in `finish_batch` -> `batch/replay` fails on `batchHappyAndReverseRetireTest` at the predetermined `draw_batch` step with `STATE_MISMATCH` on `fx.ca` (`expected 4 actual 0`), `tot.ca`, and `balanced`.
4. `batch-itf-falsified` (ITF trace): falsify one `pipeline_binds` field (`STATE_MISMATCH` naming exact step & field) and separately inject an extra JSON field (`DECODE` naming the bogus key), alongside empty-trace (`BAD_TRACE`) and init-only-trace (`no transitions`) controls.
5. `batch-reverse-order` (`pool.odin` `encode_batch`): reverse visible layer loop order -> `batch/consumer overlap_order` fails exit `1` with exact predicted RGB mismatch at the overlapping pixel.
6. `batch-skip-pipeline-switch` (`pool.odin` `encode_layer`): bind pipeline only when `last_pipeline^ == nil` -> `batch/consumer alpha_switch` (using a 1:1 unscaled valid Premultiplied second layer `S = (R=120, G=60, B=100), A = 128` over known background `B = (R=40, G=80, B=120), Dα = 255`, where Premultiplied gives `RGB ≈ (140, 100, 160)` vs Straight `RGB ≈ (80, 70, 110)`, an unambiguous unclamped error of `60` R / `50` B levels) fails exit `1` with exact predicted blended RGB mismatch on the second layer.
7. `batch-redundant-bind` (`pool.odin` `encode_layer`): omit `last_pipeline^ = pipeline` -> `batch/consumer coalesce_binds` fails exit `1` reporting `pipeline_binds actual=4 expected=1`.

Unit self-tests (`pixel_buffer/batch/test_*.py`) verify all verdict parsers reject survivors, compile errors, wrong diagnostics, truncated logs, noisy/inconclusive benchmarks, and single-layer regressions.

### 8.2 Visibility Probes and Telemetry-Off Checks (`deps` stage)

- Run `deps.py` on all 6 parent closures and all 4 new `batch/` entries (`vectors`, `replay`, `probe`, `consumer`) plus `otool -L` allowlist checks in debug and speed.
- Build `pixel_buffer`, `pixel_buffer/batch/probe` (and run under `MTL_DEBUG_LAYER=1`), and `pixel_buffer/batch/consumer` with `-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors`.
- Compile positive public control (`pb.draw_layers`, `pb.Layer`, `pb.Batch_Result`, `pb.MAX_LAYERS`), then negative probes for all existing `PRIVATE_NAMES` plus `observe_frame`, `observe_layer_source`, `source_aliases_target`, `open_overlay_encoder`, `encode_layer`, `encode_batch` (each must fail `odin check` with exit `1` naming the symbol).

### 8.3 Nested Region Verifier and Fail-Closed `RIELA_VIDEO_EVIDENCE` Manifest

- Verification runs foreground-only via `mise run build:raven`, then `mise exec -- python -B pixel_buffer/batch/check.py` (with `RIELA_VIDEO_EVIDENCE` naming an existing, empty, absolute, non-symlink directory under `.raven`), followed by `mise run verify:pixel-buffer`.
- Scratch isolation: resolve `root=$(python3 -B scripts/odin_paths.py)` before any `HOME` change, create `mktemp -d "$root/run.XXXXXXXX"`, set `TMPDIR`, `TMP`, `TEMP` to it, and remove only that run directory on exit.
- **Nested region feature check** (executed inside `batch/check.py`'s `native` stage): create fresh empty `<evidence>/region-evidence`, run `mise exec -- python -B pixel_buffer/region/check.py` with `RIELA_VIDEO_EVIDENCE=<evidence>/region-evidence`, require exit `0`, independently validate `<evidence>/region-evidence/manifest.json` (`complete == True`, `failures == []`, `skipped == []`, exact 10 stage keys, every log file relative, contained, non-symlink, nonempty, unique inode), and archive the complete log and validation summary into `native.log`.
- Every stage produces one distinct, nonempty relative log file inside `RIELA_VIDEO_EVIDENCE` containing full commands, stdout/stderr, versions, seeds, source SHA-256 digests, durations, and exit codes:
  - `lean` -> `lean.log`
  - `vectors` -> `vectors.log`
  - `quint` -> `quint.log`
  - `replay` -> `replay.log`
  - `debug` -> `debug.log`
  - `speed` -> `speed.log`
  - `deps` -> `deps.log`
  - `native` -> `native.log`
  - `mutations` -> `mutations.log`
  - `benchmark` -> `benchmark.log`
- Verify all `pixel_buffer/` source digests are unchanged before and after verification.
- Atomically publish `RIELA_VIDEO_EVIDENCE/manifest.json` (write `manifest.partial` with `O_EXCL`, then rename) **only after every stage succeeds**, with `complete: true`, `failures: []`, `skipped: []`, and `stages` mapping all 10 required stage names to their distinct relative log files.
