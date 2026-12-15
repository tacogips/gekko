# Design Review: `quad_store/design.md`

## Verdict

**Approved.**

All seven findings from the prior review have been resolved cleanly and completely. `quad_store/design.md` is internally consistent, feasible on macOS Metal with Odin `dev-2026-12` and the pinned Raven toolchain, faithful to Emaki's `chart_view` and Gekko's `gpu`/`metal` contracts, and provides concrete, checkable invariants ready for implementation.

---

## Resolution of Prior Review Findings

1. **Canonical guard ordering for `validate_range` and `encode`:** Resolved. Both operations run storage -> owner -> existing allocation -> (encoder check in `encode`) -> shared range plan. When `live == 0`, every range deterministically returns `Invalid_Range` regardless of whether a buffer was previously allocated (after `init`, failed initial allocation, empty upload, or failed growth), and no encoder setters or draws run on any failure.
2. **Exact public API, types, ordinals, and error precedence:** Resolved. `STRIDE`, `RUN_ALIGNMENT`, `MAX_RECORDS`, `Error` (fixed ordinals `0..12`), `Delta` (`u64` fields matching `chart_view.Painter_Stats`), `Record` (`#align(16)`, 32 bytes), `Store`, and all six procedures (`init`, `prepare`, `upload`, `validate_range`, `encode`, `destroy`) are explicitly declared with per-operation guard tables and deterministic precedence (including `Already_Initialized` over invalid renderer, `gpu.ready` before device/pipeline comparison, pointer identity before messaging, `Invalid_Encoder` vs `Wrong_Device`, and `Invalid_Data` before allocation/copy on nil `raw_data` with positive length).
3. **Invariant 4 (`pipeline->device()`), `capacity` vs `length()`, and reuse/empty checks:** Resolved. `init` and owner checks verify `pipeline->device() == device` (`Wrong_Device`); `Store.capacity` explicitly records `want` after validating `actual_length >= NS.UInteger(want)`; common allocation guards validate device, `.Shared` mode, capacity bounds, actual length, and cached mapping across reuse, growth, empty replacement, and reads; empty `upload` queries `L` and retains capacity with zero `Delta`.
4. **Signed `i64` arithmetic and `satDouble` underflow:** Resolved. `satDouble` explicitly handles `c <= 0 -> 0`, `c > M/2 -> M`, and `2*c` only otherwise; pure helpers reject negative `capacity` or `limit` with `Overflow` before arithmetic; `Bounds.lean` models `[I64_MIN, I64_MAX]` plus unsigned device limits up to `2^64 - 1` and proves every evaluated intermediate on every taken branch plus `u32` shader indices and per-instance byte containment.
5. **Verification architecture feasibility:** Resolved. Uses `#config(QUAD_STORE_TEST_HOOKS, false)` enabled via `-define:` for `odin test quad_store` and direct `odin build quad_store/replay`; separates `quad_store/consumer` (pure `gpu` + `quad_store` + non-native `core:*`) from `quad_store/consumer_runner` (Metal fixtures/readback); keeps `quad_store/Bounds.lean` pure for `.raven/raven lean prove`/`olean` with a separate `quad_store/BoundsDriver.lean` IO oracle; specifies deterministic single-device encoder-device override hooks and isolated `.raven/` replica staging with read-only sibling symlinks (`gpu`, `metal`, `vendor`).
6. **Coordinator migration map and autorelease-pool rules:** Resolved. Covers `gpu.color_target(pass)`, `gpu.check_overlay`, `gpu.begin_clear`, `gpu.ready(p.renderer)`, `gpu.encoder_extent`, `gpu.restore_full`, `gpu.end_overlay`, `MAX_INSTANCES_LIMIT`, `frame_init`/`quad_store.init` ordering, quiescent `frame_reset` prefix invalidation via `upload(&f.store, nil)`, scoped autorelease pools on `init`/growth/`destroy`, zero-allocation/zero-autorelease warm paths, and single `mem.copy`.
7. **Readbacks, Quint coverage, and wide-coordinate parity:** Resolved. Requires exact 0-step BGRA equality vs `gpu.emit_quads` at 1x and 2x (reserving `<= 1` UNorm step strictly for CPU blend rounding), translucent draws over clear alpha `0.5`, conspicuous non-zero sentinel records in padding/tail around `first = 0` and `first = 8`, contiguous counts across the 127-record batch boundary (`1, 127, 128, 129, 255, 256, 257`), failed initial creation and nil-contents paths in Quint, and wide-coordinate (`> 2^53`) scalar bit-parity tests at `-o:none` and `-o:speed`.

---

## Audit Summary

- **Parity:** Matches Emaki `chart_view/{build,prepare,encode,painter}.odin` and Gekko `gpu/`, `metal/{renderer,pack,geometry,shaders.metal}`. All cited `gpu.*` helpers (`ready`, `color_target`, `check_overlay`, `begin_clear`, `encoder_extent`, `restore_full`, `end_overlay`, `quad_pixel_box`, `color_valid`, `ndc_x`, `ndc_y`, `emit_quads`) and `vendor:darwin/Metal` selectors (`RenderPipelineState.device`, `Resource.device`, `Resource.storageMode`, `Buffer.length`, `Buffer.contents`, `Device.maxBufferLength`, `Device.newBufferWithLength`, `CommandEncoder.device`) exist in the pinned Odin `dev-2026-12` toolchain and current Gekko checkout.
- **Bounds and Arithmetic:** No unchecked sums, multiplications, or signed/unsigned narrowing on any accepted or rejected path. Pure `plan_range` satisfies `32*first <= 32*live <= capacity` and `32*count <= capacity - 32*first` whenever `live` and `(first, count)` pass, so checking `s.buffer != nil && s.mapped != nil` immediately after `plan_range` produces identical statuses while sharing the exact Lean-verified pure helper.
- **Ownership and Concurrency:** Single-owner serialization and quiescence-before-mutation boundaries are clear; `destroy` never dereferences the renderer and safely ignores uninitialized non-zero pointers; failed `upload` always clears `live` to zero while preserving existing capacity for retry and releasing rejected candidate buffers once.
- **Package Boundary and Tooling:** Single Darwin package `quad_store`, zero consumer edits, no `window`/`ui`/`paths`/`text`/`shapes`/`vendor/raven` dependencies in `quad_store` (including `*_test.odin`), and full compatibility with `deps.py`, `.raven/raven lean prove`/`olean`, `quint run --backend rust`, `.raven/raven quint simulate`, and `scripts/odin_paths.py`.

---

## Required Repairs

None. Design is approved for implementation.

*(Non-blocking implementation note: if any semantic control in `quad_store/check.py` ever invokes `.raven/raven lean` inside a replica root, also symlink `lean-odin` alongside `gpu`, `metal`, and `vendor`.)*
