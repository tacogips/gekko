# Atlas GPU Backend Design Review

## Verdict

**APPROVED (`approved: true`)**

`atlas/design.md` resolves all five blocking findings (R1–R5) and all three minor notes from the prior review without introducing regressions, contradictions, or toolchain mismatches. The specification is complete, fail-closed, and directly implementable across Odin (`atlas/`), Lean (`atlas/Atlas.lean` + `atlas/AtlasDriver.lean`), Quint (`atlas/lifecycle.qnt` + `atlas/replay`), and `atlas/check.py`.

## Scope & Reference Basis

Audited revised `atlas/design.md` against:
- Frozen reference snapshot: `.raven/atlas-reference/odin/rich_paint/{atlas.odin,atlas.metal,encode.odin,plan.odin,types.odin,instancing_test.odin,atlas_test.odin,gpu_test.odin}`.
- Gekko contracts: `gpu/{pass.odin,resources.odin}`, `metal/{renderer.odin,geometry.odin}`, `paths/encode.odin`, `text/interleave.odin`, `ODIN-PACKAGES.md`, `AGENTS.md`, `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py}`, `scripts/odin_paths.py`.
- Toolchain and Raven verification infrastructure: Odin `dev-2026-12` (`MTLTexture.odin`, `MTLResource.odin`, `MTLDevice.odin`, `MTLCommand.odin`, `Metal.odin`), Lean `4.36.0`, Quint `0.35.0`, `vendor/raven/cli/{lean.odin,quint.odin}`, `vendor/raven/lean-odin/{Audit.lean,audit_axioms.py}`, and `vendor/raven/quint-odin/`.

Only `atlas/design-review.md` was written. No git writes or dependency changes were made.

## Verification of Prior Blocking Repairs (R1–R5)

1. **R1 — Error mapping, first-failure precedence, `gpu.encoder_extent`, and aliasing (`design.md:79-99`):**
   - Complete left-to-right, both-axes-per-stage check tables now govern `init`, `Pipeline check`, `create`, `Slot check`, `upload`, `preflight`, `Target check`, `Draw check`, and `emit_prepared`. Multi-fault conflicts (e.g., negative vs `> 16384` edges, misaligned vs `> 65536` stride, pipeline/renderer drift vs slot mismatch, and invalid `(first, count)` vs `count == 0`) resolve deterministically to a single `Error` variant.
   - `Target check` explicitly validates `NS.UInteger` dimensions in `1..16384` and `storageMode() != .Memoryless` before narrowing and calls `gpu.encoder_extent(p.renderer, enc, target)` only after nil and device-identity checks, preventing error-class collapse.
   - The source/target aliasing predicate (`S == T`, `S->parentTexture() == T`, `T->parentTexture() == S`, `R == (^MTL.Resource)(T)`, `Q == (^MTL.Resource)(S)`, `R != nil && R == Q`) matches Odin `vendor:darwin/Metal` selectors (`parentTexture`, `rootResource`) while permitting IOSurface-backed drawable targets.

2. **R2 — Exact arithmetic boundary inequalities (`design.md:72, 76, 97, 131`):**
   - `#assert(size_of(int) == 8)` and `#assert(size_of(uintptr) == 8)` are required.
   - Upper endpoint (`i64(origin) + i64(size) <= i64(max(i32))`) and shader fragment subtraction (`i64(pixels - 1) - i64(origin) <= i64(max(i32))`, failing at `min(i32) + pixels - 1` and passing at `min(i32) + pixels`) are pinned unambiguously, with widened addition used in `emit_prepared` before `metal.ndc_x`/`metal.ndc_y`.
   - Upload tail and exclusive address-wrap guards (`remaining >= row`, `h - 1 <= (remaining - row) / stride`, `uintptr(offset) + uintptr(span) <= max(uintptr) - uintptr(raw_data(src))`, accepting equality and rejecting one byte beyond) are overflow-free on 64-bit targets (`span <= 16384 * 65536 < 2^31`, `offset + span <= len(src) <= max(int) < max(uintptr)`).

3. **R3 — Odin visibility, compile-time test-hook seam, and single-device Quint replay (`design.md:24, 139-147`):**
   - Correctly distinguishes opaque-by-convention public structs (`Pipeline`, `Texture`, `Prepared`) from compiler-enforced `@(private)` internals (`Atlas_Constants`, `ATLAS_BATCH_CAP`, packing/flushing/checked helpers).
   - `when #config(ATLAS_TEST_HOOKS, false)` cleanly isolates fault injection, `+1`/release accounting, inline fixed-capacity encoder event capture, and logical device tags from default production/consumer builds (verified by a negative default-build compile referencing `test_attach`).
   - Single-device replay tagging (`MTL.CopyAllDevices()` physical devices when >= 2, else real pointer equality ANDed with stable per-renderer/pipeline/slot logical tags) handles surviving cross-device slots and renderer device drift without fabricated Metal pointers.
   - `atlas/replay` enforces `NS.scoped_autoreleasepool()`, immediate `endEncoding()` on every opened transient encoder (never committing), nested per-step pool draining, full slot/pipeline teardown, `acquired == released`, and zero Odin leaks.

4. **R4 — Objective-C `+0`/`+1` ownership, autorelease pools, and creation verification (`design.md:51-65`):**
   - Internal `NS.scoped_autoreleasepool()` is required in `init`, `create`, `destroy`, and `release`, with zero pools and zero temporary Obj-C allocations in `upload`, `preflight`, and `emit_prepared`.
   - Explicit `+1` acquisition/release accounting (`init`: 7/5 on success, `k/k` on failure after `k` acquisitions including pre-publication after 7; `create`: 1/0 on success, 0/0 on nil descriptor/texture, 1/1 on verification rejection; `destroy`: 0/2; `release`: 0/1) satisfies the global balance invariant `acquired - released == 2 * live_pipeline + live_slots`.
   - Post-allocation texture verification enumerates all 12 properties (`device`, `textureType`, `pixelFormat`, `width`, `height`, `depth`, `mipmapLevelCount`, `sampleCount`, `arrayLength`, `usage`, `storageMode`, `!isFramebufferOnly()`), all confirmed present in Odin `dev-2026-12` `MTLTexture.odin`.
   - `destroy(p)` releases `p.pipeline` and `p.device` and zeros `p^` without dereferencing `p.renderer`.

5. **R5 — Executable verification in `atlas/check.py` (`design.md:129-133, 145-177`):**
   - `deps.py` checks require exact printed directory closures (`{atlas, gpu, metal}` and `{atlas, atlas/consumer, gpu, metal}`), isolating `paths`/`text` to `atlas/interleave` and `vendor/raven/quint-odin` to `atlas/replay`, plus `otool -L` forbidding `AppKit` and `CoreText` linkage on `atlas/consumer` and four targeted negative external compiles.
   - Lean workflow aligns with `vendor/raven/cli/lean.odin` and `Audit.lean`: `.raven/raven lean prove atlas/Atlas.lean`, `.raven/raven lean olean atlas/Atlas.lean` (`RAVEN_LEAN_SRC=.`, fresh absolute `RAVEN_LEAN_OLEAN`), and `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean -DwarningAsError=true --run atlas/AtlasDriver.lean` reading `ATLAS_CASES` and emitting strict versioned JSON Lines validated before publishing `ATLAS_ORACLE` to Odin.
   - Quint workflow aligns with `vendor/raven/cli/quint.odin` and Quint `0.35.0`: `.raven/raven quint check`, `.raven/raven quint simulate atlas/lifecycle.qnt safe 32 40 42`, and explicit `quint run --backend rust --init init --step S --invariant safe --max-samples 1 --n-traces 1 --max-steps N --seed 42 --out-itf ...` for directed scenarios.
   - Mutation controls run only after a green baseline in an isolated `.raven/atlas.XXXXXXXX/mut/<case>/atlas/` copy with absolute sibling symlinks (`gpu`, `metal`, `paths`, `text`, `vendor`), mapping each of the 11 single-point mutations to a specific safe failing probe without unsafe native dereferences.

## Parity & Implementation Readiness Check

- **API & Emaki boundary:** Zero Emaki types, allocators, shelves, LRU, ledger, or ticket state in `atlas/`; caller-owned contiguous `[]atlas.Texture` and panel-level `preflight` + relative-index `emit_prepared` match `rich_paint/encode.odin` without per-frame conversion or heap allocation.
- **Shader, batching, instancing & stats:** Exact parity with `atlas.metal`, `atlas.odin`, and `encode.odin` (`Atlas_Constants` align 16 / size 48 / offsets 0,16,24,32,40; `ATLAS_BATCH_CAP :: 85` = 4080 bytes; premultiplied `(One, OneMinusSourceAlpha)` Add blend; TL/TR/BL/BR vertices; `(vid >> 2) + iid`; uniform `(0, 4, n, 0)` / singleton `(4*i, 4, 1, 0)` / mixed run `(0, 4, k, i)`; exact stat expectations verified on the 200-record, 4A/4B/4A, and 20/30/1/34 cases).
- **Gekko coordination:** `text.validate_pass_descriptor`, `text.validate_draws`, `text.emit_draws`, `paths.validate_draws`, `paths.emit_paths`, `gpu.restore_full`, and `gpu.emit_quads` handoffs are respected without importing `window`, `paths`, or `text` in production `atlas/`.

## Required Repairs

None. Ready to proceed to implementation and executable verification.
