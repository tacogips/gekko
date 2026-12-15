# CoreVideo Pixel Buffer Import — Design Review (Round 2)

## Verdict

**APPROVED (`approved: true`)**

All four blocking findings from Round 1 (`B1`–`B4`) and all five non-blocking notes have been cleanly resolved in [design.md](../pixel_buffer/design.md). Independent audit against real Gekko callers, Odin `dev-2026-12-nightly:709b1cf`, macOS SDK 26.5 headers and live CoreVideo/Metal probes, Lean `4.36.0` + pinned Raven axiom audit, and Quint `0.35.0` + strict `quint-odin` found **no remaining blocking defects**.

## Scope & Reference Basis

Independently audited [pixel_buffer/design.md](../pixel_buffer/design.md) against:
- **Gekko packages:** [gpu/resources.odin](../gpu/resources.odin), [gpu/pass.odin](../gpu/pass.odin), [metal/renderer.odin](../metal/renderer.odin), [images/plan.odin](../images/plan.odin), [images/painter.odin](../images/painter.odin), [images/upload.odin](../images/upload.odin), [images/images.metal](../images/images.metal), [gputest/command.odin](../gputest/command.odin), [gputest/fixture.odin](../gputest/fixture.odin), [gputest/replay/main.odin](../gputest/replay/main.odin), [gputest/check.py](../gputest/check.py), [window/session.odin](../window/session.odin), [window/backend.odin](../window/backend.odin), [surface/surface.odin](../surface/surface.odin), [ODIN-PACKAGES.md](../ODIN-PACKAGES.md), [AGENTS.md](../AGENTS.md), [mise.toml](../mise.toml), [scripts/odin_paths.py](../scripts/odin_paths.py), and [.agents/skills/odin-package-design/scripts/deps.py](../.agents/skills/odin-package-design/scripts/deps.py).
- **Pinned toolchain & Raven:** Odin `dev-2026-12-nightly:709b1cf` (`vendor:darwin/CoreVideo`, `vendor:darwin/Metal`, `core:sys/darwin/{Foundation,CoreFoundation,CoreGraphics}`, `core:testing`), Lean `4.36.0`, Quint `0.35.0`, [vendor/raven/cli/lean.odin](../vendor/raven/cli/lean.odin), [vendor/raven/lean-odin/audit_axioms.py](../vendor/raven/lean-odin/audit_axioms.py), [vendor/raven/cli/quint.odin](../vendor/raven/cli/quint.odin), [vendor/raven/quint-odin/itf.odin](../vendor/raven/quint-odin/itf.odin), and [vendor/raven/quint-odin/driver.odin](../vendor/raven/quint-odin/driver.odin).
- **macOS SDK 26.5 headers & live probes:** `CoreVideo.framework/Headers/{CVMetalTextureCache,CVMetalTexture,CVPixelBuffer,CVPixelBufferIOSurface,CVReturn}.h`, `IOSurface.framework/Headers/IOSurfaceRef.h`, plus live probes on Apple M4 / SDK 26.5 confirming `CVPixelBufferGetDataSize`, `CVPixelBufferGetExtendedPixels` (0 on standard padded IOSurface and `WithBytes` buffers), `kCVMetalTextureUsage = MTLTextureUsageShaderRead` yielding `usage == 1`, and `CVMetalTextureCacheFlush(cache, 0)` aging/eviction behavior.

Only [pixel_buffer/design-review.md](../pixel_buffer/design-review.md) was written.

---

## Resolution Verification (Round 1 Findings)

1. **B1 (Benchmark placement & package visibility) — Resolved:**
   - [design.md](../pixel_buffer/design.md#L110-L111) and [design.md](../pixel_buffer/design.md#L159-L168) cleanly separate `consumer/main.odin` (strictly external public-API offscreen acceptance) from same-package Darwin `#+test` `benchmark_test.odin` (private upload override + `gputest`, excluded from production and external closures).
   - Two separate `-build-mode:test` executables (`bench-speed` with `-o:speed`, validation off, `-define:ODIN_TEST_TRACK_MEMORY=false`, instrumentation compiled out; `bench-counts` with `-o:speed`, tracking allocators and operation counters enabled) cleanly separate timing from accounting.
2. **B2 (Cache housekeeping & texture attributes) — Resolved:**
   - [design.md](../pixel_buffer/design.md#L63-L67) pins `CVMetalTextureCacheCreate` with `nil` `cacheAttributes` (default 1-second max age) and `textureAttributes = { kCVMetalTextureUsage: MTLTextureUsageShaderRead }` once at `init`, with `nil` per-frame `textureAttributes`. Verified on SDK 26.5 to produce `MTLTextureUsageShaderRead` (`1`) with zero per-frame dictionary allocations.
   - Schedules non-blocking `CVMetalTextureCacheFlush(cache, 0)` on Direct lease release (`cancel`/terminal `poll`), failed mapping rollback, and cache teardown, without falsely treating flush as a GPU fence or asserting immediate 0-byte eviction within the 1-second window. Verified by live probe that aged entries evict cleanly on flush and all cache-held allocations drop on cache release.
   - [design.md](../pixel_buffer/design.md#L156) adds the 60× `1024×1024` cache-pressure test verifying flush counts, concurrent live-lease pixel integrity, and device allocated bytes.
3. **B3 (`draw` bounds, `IOSurfaceGetID` zero-ID hazard, `owns_encoder` status, autorelease pools) — Resolved:**
   - Target axes are bounded to unsigned `1..16384` strictly before narrowing or calling `gpu.check_overlay` ([design.md](../pixel_buffer/design.md#L55)).
   - Direct acquire requires nonnil `src_surf` and `tex_surf`, nonzero `src_id := IOSurfaceGetID(src_surf)`, and `tex_surf == src_surf || IOSurfaceGetID(tex_surf) == src_id` ([design.md](../pixel_buffer/design.md#L75)); `draw` alias checks guard against nil surfaces and `0 == 0` ([design.md](../pixel_buffer/design.md#L58-L61)); Copy excludes plane/surface identity requirements ([design.md](../pixel_buffer/design.md#L76)).
   - `!gpu.owns_encoder(r, enc)` is pinned to `Device` after installing `defer gpu.end_overlay(enc)` and leaves the slot `Ready` with no command retain ([design.md](../pixel_buffer/design.md#L55), [design.md](../pixel_buffer/design.md#L157)).
   - `NS.scoped_autoreleasepool()` is installed inside the `Pool.busy` reentry guard across all six public procedures (`init`, `acquire`, `draw`, `cancel`, `poll`, `destroy`), ensuring LIFO unwind ends encoders and drains autoreleased temporaries while `busy` remains active ([design.md](../pixel_buffer/design.md#L46)).
4. **B4 (Reducer/Lean/Quint `Init`/`Destroy` epochs, strict `quint-odin`, pinned `quint test`) — Resolved:**
   - `last_epoch` and `active_owner` are cleanly separated across `decisions/`, `Decisions.lean`, and `lifecycle.qnt`, with `Init` (atomic checked CAS reservation + finish, burning the epoch on post-reservation failure and refusing wrap at `max(u64)` with `Exhausted`) and `Destroy` (preserving `last_epoch`) modeled in the shared reducer ([design.md](../pixel_buffer/design.md#L114-L122), [design.md](../pixel_buffer/design.md#L129-L132)).
   - Replay now targets strict `vendor/raven/quint-odin/{itf,driver,json_strict}.odin` (`require_exact_fields`, `expect_int(..., u64)`, fresh state per trace, per-step arena) matching [gputest/replay/main.odin](../gputest/replay/main.odin) ([design.md](../pixel_buffer/design.md#L141)).
   - Both `quint test` (`--backend rust --seed <S> --max-samples 1 --out-itf <directed>/{test}.itf.json`) and `quint run` (`--backend rust --init init --step step --invariant safe --seed <S> --max-samples 100 --n-traces 100 --max-steps 50 --out-itf <random>/{seq}.itf.json`) flags were verified against pinned Quint `0.35.0` ([design.md](../pixel_buffer/design.md#L138-L139)).

---

## Independent Verification Checks

- **Transitive dependency closures ([design.md](../pixel_buffer/design.md#L175)):** Verified local imports of `gpu/`, `metal/`, and `gputest/`. The declared repository directory sets for `decisions`, `probe`, `consumer`, and `replay` are exact, and `deps.py` subtree exclusions avoid forbidding `pixel_buffer` when checking its child packages.
- **Layout & arithmetic invariants ([design.md](../pixel_buffer/design.md#L73-L76)):** Verified that checking `pitch > L` alongside `(h - 1) > (L - row) / pitch` eliminates the `h = 1, pitch > L` edge case before computing `span = (h - 1) * pitch + row <= L`, and that `row = 4w <= 65536` fits cleanly within Copy's `pitch <= 65536` bound.
- **Lean prove + vector execution ([design.md](../pixel_buffer/design.md#L126)):** Verified against [vendor/raven/cli/lean.odin](../vendor/raven/cli/lean.odin) and [vendor/raven/lean-odin/audit_axioms.py](../vendor/raven/lean-odin/audit_axioms.py) that `Decisions.lean` with `def main : IO Unit` works cleanly under both `.raven/raven lean prove` and `mise exec -- lean --run`.

---

## Non-Blocking Implementation Notes

- **Isolating `benchmark_test.odin` from default `odin test pixel_buffer`:** Gate the benchmark `@(test)` procedure behind a compile-time flag (e.g., `when #config(PIXEL_BUFFER_BENCH, false)`) or select it explicitly so routine `odin test pixel_buffer` runs under `MTL_DEBUG_LAYER=1` do not execute the 100+ frame timed benchmark, while `bench-speed` and `bench-counts` select only the benchmark test via `-build-mode:test` and `-define:ODIN_TEST_NAMES=...`.
- **`CVPixelBufferGetExtendedPixels` parameter order:** Follow the C prototype in SDK `CVPixelBuffer.h:618-623` (`extraColumnsOnLeft`, `extraColumnsOnRight`, `extraRowsOnTop`, `extraRowsOnBottom`); Apple's header doc comment swaps right and top.
- **`kCVMetalTextureUsage` `CFNumber` type:** Create the `CFNumber` for `MTLTextureUsageShaderRead` with `kCFNumberNSIntegerType` (or `kCFNumberSInt64Type` on LP64), verified on SDK 26.5 to yield `mtlTex.usage == {.ShaderRead}`.
