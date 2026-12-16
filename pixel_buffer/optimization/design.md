# Bounded Linear Staging Optimization for Copy Pixel-Buffer Import

This is the design specification for reducing synchronous Metal Copy import costs in `pixel_buffer/` on macOS with Odin `dev-2026-12`. All new models, verification drivers, external checks and reports live under `pixel_buffer/optimization/`. Only `pixel_buffer/` may be edited during implementation. Generated binaries, traces and verification evidence live strictly under `.raven/`. This document specifies the design, invariants, ownership, API, proof obligations and test gates; no implementation or final verification pass is claimed here.

---

## 1. Empirical Investigation and Architecture Selection

### 1.1 Baseline Inspection and Fresh Reproduction

Inspection of the pinned baseline logs in `.raven/baseline/` (`copy.log`, `pool.odin.diff`, `benchmark_test.odin.diff`, `memory.log`) shows that the forced Copy path in `pixel_buffer/pool.odin:import_copy` allocates a fresh `.Shared` 2D `MTLTexture` on every `acquire`, uploads with `replaceRegion_mipmapLevel_withBytes_bytesPerRow`, and calls `gpu.release_texture` on every retirement.

At `1920×1080` BGRA8Unorm (`pitch = 7680`, `8,294,400` bytes/frame, 120 frames per arm per round on Apple M4, macOS 26.5.2, SDK 26.5, Odin `dev-2026-12`, `-o:speed`, counters/tracking/validation off):

- **Existing `.raven/baseline/copy.log` breakdown (Rounds 0–1)**:
  - Descriptor setup: median `0.006 ms`
  - `newTextureWithDescriptor`: median `0.142–0.145 ms` (p95 `0.188–0.208 ms`)
  - `CVPixelBufferLockBaseAddress`: median `0.010–0.011 ms`
  - `replaceRegion`: median `2.374–2.404 ms` (p95 `38.84–47.53 ms`, max `128.7 ms`)
  - `CVPixelBufferUnlockBaseAddress`: median `0.009–0.010 ms`
  - Total `import_copy`: median `2.556–2.620 ms` (p95 `39.03–47.73 ms`)
  - End-to-end `acquire` through completed `poll`: median `4.143–4.209 ms` (p95 `49.12–49.85 ms`); GPU interval median `0.539–0.545 ms`.
  - Direct comparison (`clipped_direct`): import median `0.032 ms`, GPU median `0.307–0.315 ms`, total median `1.039 ms`.
- **Fresh controlled baseline reproduction** (`.raven/design-probe/baseline-region.log`, unmodified `test_benchmark_region`, 2 rounds × 120 frames after 12 warmups):
  - `clipped_direct`: import median `0.030–0.032 ms`, encode `0.039–0.040 ms`, GPU `0.304–0.311 ms`, total `1.068–1.071 ms`.
  - `clipped_copy`: import median `2.645–2.705 ms` (p95 `27.39–36.54 ms`), encode `0.042 ms`, GPU `0.581–0.660 ms`, total `4.233–4.429 ms` (p95 `39.38–48.05 ms`).

### 1.2 Controlled Multi-Arm Design Probe on Apple M4

Wall-clock timing of `replaceRegion` and `newTextureWithDescriptor` reflects OS VM allocation, zero-fill page faults, host contention, CPU tile-swizzling, and driver synchronization — not raw memory bandwidth alone. To isolate per-frame allocation/fault costs from tiled-layout swizzling and GPU sampling impact, a disposable read-only probe (`.raven/design-probe/compare.log` and `.raven/design-probe/compare-validated.log`, 5 interleaved rounds × 60 frames = 300 measured frames per arm after warmup, identical `draw.metal` shader and `gputest` offscreen completion) evaluated five designs on Apple M4 (`unified=true`, `minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm)=16`, `maxBufferLength=20,100,448,256`):

| Case & Arm (300 frames, med / p95 ms) | Alloc | Upload | Import | GPU (med) | Total | Pixel Bad |
|---|---:|---:|---:|---:|---:|---:|
| **1080p tight (pitch 7680)** | | | | | | |
| `baseline_fresh_tiled` | 0.140 / 0.225 | 2.820 / 31.843 | 2.965 / 32.107 | 0.706 | 4.792 / 66.023 | 0 |
| `reuse_tiled` | 0.000 / 0.000 | 2.074 / 3.117 | 2.074 / 3.117 | 0.550 | 3.630 / 31.325 | 0 |
| `fresh_linear_shared` | 0.133 / 0.188 | 1.677 / 15.777 | 1.833 / 15.913 | 0.732 | 3.659 / 59.600 | 0 |
| `reuse_linear_shared` (DefaultCache) | 0.000 / 0.000 | 0.826 / 1.247 | 0.826 / 1.247 | 0.554 | 2.262 / 13.879 | 0 |
| `reuse_linear_wc` (WriteCombined) | 0.000 / 0.000 | 0.830 / 1.420 | 0.830 / 1.420 | 0.548 | 2.260 / 26.398 | 0 |
| **1080p padded (src 7744 → dst 7680)** | | | | | | |
| `baseline_fresh_tiled` | 0.140 / 0.422 | 3.071 / 32.257 | 3.236 / 33.004 | 0.780 | 5.286 / 64.717 | 0 |
| `reuse_tiled` | 0.000 / 0.000 | 2.178 / 3.795 | 2.178 / 3.795 | 0.546 | 3.702 / 29.217 | 0 |
| `reuse_linear_shared` (DefaultCache) | 0.000 / 0.000 | 0.980 / 2.390 | 0.980 / 2.390 | 0.545 | 2.462 / 35.726 | 0 |
| `reuse_linear_wc` (WriteCombined) | 0.000 / 0.000 | 0.824 / 1.746 | 0.824 / 1.746 | 0.543 | 2.245 / 22.801 | 0 |
| **1024×1024 tight (pitch 4096)** | | | | | | |
| `baseline_fresh_tiled` | 0.108 / 0.238 | 1.303 / 18.571 | 1.428 / 22.381 | 0.267 | 2.630 / 58.862 | 0 |
| `reuse_tiled` | 0.000 / 0.000 | 0.868 / 1.602 | 0.868 / 1.602 | 0.209 | 1.870 / 17.942 | 0 |
| `reuse_linear_shared` (DefaultCache) | 0.000 / 0.000 | 0.321 / 0.922 | 0.321 / 0.922 | 0.207 | 1.264 / 22.108 | 0 |
| `reuse_linear_wc` (WriteCombined) | 0.000 / 0.000 | 0.324 / 0.696 | 0.324 / 0.696 | 0.207 | 1.279 / 19.398 | 0 |

Edge-geometry validation under `MTL_DEBUG_LAYER=1` verified `1×1`, `3×2`, `7×5`, `1920×1080`, `16384×1`, and `1×16384` linear buffer-backed textures with zero Metal validation diagnostics, `tex->buffer() == buf`, `tex->bufferOffset() == 0`, `tex->bufferBytesPerRow() == aligned_pitch`, `tex->parentTexture() == nil`, `tex->rootResource() == (^MTL.Resource)(buf)`, `tex->iosurface() == nil`, `tex->storageMode() == .Shared`, and `0` mismatched pixels across all cases.

### 1.3 Selected Design

Both mechanisms independently remove large portions of the Copy bottleneck:
1. **Bounded retirement-gated reuse** eliminates per-frame Metal allocation (`~0.14 ms`), OS VM page-fault spikes (reducing upload p95 from `~32 ms` to `~3 ms` on tiled and `~1.4 ms` on linear), and cold-page GPU overhead (`~0.71 ms` → `~0.55 ms`).
2. **Shared write-combined linear `MTLBuffer` backing + aligned linear `MTLTexture` view + pitch-aware row copy** (on unified memory when device alignment and size constraints are satisfied) eliminates CPU tile-swizzling inside `replaceRegion`, cutting 1080p import median a further 2.5× (`2.07 ms` → `0.82–0.83 ms`, a **~72–75% reduction vs baseline**) and 1080p end-to-end median from `4.79–5.29 ms` to `2.25–2.26 ms` (**~53–57% reduction**) with no GPU sampling regression (`0.54–0.55 ms` vs `0.55 ms` tiled reuse) and consistent padded-row throughput (`0.824 ms` WriteCombined vs `0.980 ms` DefaultCache on 1080p padded).

Therefore, the selected design is:
- **Primary unified-memory Copy path**: Bounded per-pool, retirement-gated staging pool of shared write-combined linear `MTLBuffer` backings paired with aligned 2D `BGRA8Unorm` `MTLTexture` views (`offset = 0`, `bytesPerRow = dst_pitch`), uploaded via a pitch-aware row copy (contiguous `mem.copy` only when `src_pitch == row == dst_pitch`, row-by-row `mem.copy` otherwise, never reading final source padding).
- **Safe fallback Copy path**: Bounded per-pool, retirement-gated tiled `MTLTexture` (`.Shared` on unified memory, `.Managed` on discrete GPUs) uploaded via `replaceRegion`, automatically selected whenever unified memory is absent, device linear alignment is invalid/unsupported, aligned buffer size exceeds `maxBufferLength`, or the test seam forces tiled mode.
- **Direct path unchanged**: Real IOSurface inputs follow `import_direct` verbatim. Non-IOSurface inputs under `.Direct_Only` still return `.Not_Shareable` and are never promoted to Direct.
- **Separate `CVMetalTextureCache` hypothesis untouched**: `.raven/baseline/memory.log` recorded 720p direct playback (`Prefer_Native`) device allocations rising to `34.8–38.5 MB` and receding to `5.21 MB` at bridge destruction, while `Software` receded after retirement. This is a separate CoreVideo cache retention behavior outside `import_copy`; `CVMetalTextureCache` creation attributes, age policy, and flush points remain unchanged.

---

## 2. Explicit Scope and Package Boundaries

### 2.1 Permitted Modifications (Strictly Under `pixel_buffer/`)

| File | Responsibility |
|---|---|
| `pixel_buffer/decisions/staging.odin` (new) | Pure fixed-width staging planner (`plan_copy_staging`) and bounded retirement-gated staging state machine (`staging_open`, `staging_prepare`, `staging_evict_for_miss`, `staging_commit`, `staging_abort`, `staging_retire`, `staging_close`, `staging_invariant`). Zero IO, allocator, GPU, CV, or test imports. |
| `pixel_buffer/decisions/staging_test.odin` (new) | Unit and seeded property tests for `staging.odin`. |
| `pixel_buffer/api.odin` (edit) | Append physical staging counters (`u64`) to `Counters` (compiled out under `PIXEL_BUFFER_COUNTERS=false`); add `@(private) bump_max`; add private test-only seams to `@(private) Fault_Plan`; add `@(private) OPT_BENCH` config flag and zero-import callback timing hook (`Opt_Bench_Timing`, `opt_bench`, `opt_bench_mark`, `opt_bench_record`) compiled completely out unless `-define:PIXEL_BUFFER_OPT_BENCH=true`. No change to any public procedure signature, `Status`, `Policy`, `Path`, `Alpha`, `Ticket`, `Image`, `Pool`, `Region`, `Orientation`, or `Pixel_Rect`. |
| `pixel_buffer/pool.odin` (edit) | Cache immutable device linear capabilities at `init`; embed inline staging table in `Native`; use zero-safe `Lease.staging_entry_plus1` and `Lease.staging_buf`; execute `staging.odin` decisions in `import_copy`, `retire_slot`, and `destroy`; add `check_copy_texture`, `copy_rows`, `release_staging_res`, `release_staging_mask`, `apply_staging_counters`; extend `observe_draw` root-resource alias check. Preserve `import_direct`, `draw`/`draw_region`/`encode_draw`, `CVMetalTextureCache` semantics, and all existing parent mutation anchors verbatim. |
| `pixel_buffer/benchmark_test.odin` (edit) | Preserve `test_benchmark_direct_vs_copy` and `test_benchmark_region` untouched; add `test_benchmark_optimization` guarded by `OPT_BENCH` (injecting `opt_bench.now_ns` from `core:time` and running isolated per-arm pools, cold/steady/high-water/teardown capture, paired Direct/Copy arms, depth-3 arms, and deterministic concurrent CPU load workers). |
| `pixel_buffer/optimization_test.odin` (new) | Same-package Darwin `#+test` suite covering private fault seams, cold/warm rollback, linear vs tiled fallback, multi-in-flight reverse retirement, alternating sizes, byte-budget eviction, oversize immediate release, high-water/teardown physical vs logical counters, zero transient Odin allocations, and Direct isolation. |
| `pixel_buffer/optimization/design.md` | This design document. |
| `pixel_buffer/optimization/Staging.lean` | Independent mathematical model, 10 audited Lean 4 theorems, and canonical TSV vector emitter. |
| `pixel_buffer/optimization/staging.qnt` | Independent Quint model of coupled pool + staging cache + content-corruption oracle across all live Copy phases (`Ready`/`Bound`/`In_Flight`), directed tests, and seeded random exploration. |
| `pixel_buffer/optimization/vectors/main.odin` | Headless Odin TSV vector producer (`debug` and `speed`). |
| `pixel_buffer/optimization/replay/main.odin` | Headless strict ITF replay driver using `vendor/raven/quint-odin`. |
| `pixel_buffer/optimization/consumer/main.odin` | External public-API Metal readback and memory accounting consumer (`debug` and `speed`, `MTL_DEBUG_LAYER=1`). |
| `pixel_buffer/optimization/check.py` (+ `check_*.py`, `test_*.py`) | Foreground verification runner, nested `pixel_buffer/region/check.py` invocation, telemetry-off build verification, mutation controls with pristine/mutated/restored passes, verdict-parser self-tests, benchmark verifier, and atomic `manifest.json` publisher. |
| `pixel_buffer/optimization/{design-review,implementation,tests,review}.md` | Workflow stage reports produced by later nodes. |

### 2.2 Explicit Non-Goals and Forbidden Changes

- Do **not** modify `pixel_buffer/decisions/decisions.odin`, `pixel_buffer/decisions/region.odin`, `pixel_buffer/draw.metal`, `pixel_buffer/draw.odin`, `pixel_buffer/cv.odin`, `pixel_buffer/Decisions.lean`, `pixel_buffer/lifecycle.qnt`, `pixel_buffer/check.py`, or any file under `pixel_buffer/region/`.
- Do **not** modify anything outside `pixel_buffer/` (no edits to `gpu/`, `metal/`, `window/`, `ui/`, `gputest/`, `vendor/`, `mise.toml`, `.riela/`, git state, or system settings).
- No `core:time` or `core:thread` imports in non-test `pixel_buffer` files (`api.odin`, `pool.odin`, `cv.odin`, `draw.odin`, `decisions/*.odin`).
- No raw source-pointer caching, no promoting non-IOSurface buffers to Direct, no extra Metal command submissions or blit encoders, no synchronous GPU waits (`waitUntilCompleted`) inside `pixel_buffer`, no exposed native Metal handles or public staging configuration knobs, no unbounded caches or dynamic Odin heap allocations after `init`, and no new linked frameworks (strict 8-library `otool -L` allowlist preserved).

### 2.3 Dependency Closures

All existing closures in `pixel_buffer/check.py` and `pixel_buffer/region/check.py` remain identical. New `optimization/` entry closures checked via `.agents/skills/odin-package-design/scripts/deps.py --collection gekko=. --forbid-tests-under .`:

- `pixel_buffer/decisions`: `{pixel_buffer/decisions}`, forbidding `{gpu, metal, gputest, window, ui}`.
- `pixel_buffer`: `{gpu, metal, pixel_buffer, pixel_buffer/decisions}`, forbidding `{gputest, window, ui, pixel_buffer/replay, pixel_buffer/vectors, pixel_buffer/consumer, pixel_buffer/probe, pixel_buffer/optimization}`.
- `pixel_buffer/optimization/vectors`: `{pixel_buffer/decisions, pixel_buffer/optimization/vectors}`, forbidding `{gpu, metal, gputest, window, ui}`; `otool -L` must list only `/usr/lib/libSystem.B.dylib`.
- `pixel_buffer/optimization/replay`: `{pixel_buffer/decisions, pixel_buffer/optimization/replay, vendor/raven/quint-odin}`, forbidding `{gpu, metal, gputest, window, ui}`; `otool -L` must list only `/usr/lib/libSystem.B.dylib`.
- `pixel_buffer/optimization/consumer`: `{gpu, gputest, gputest/lifecycle, metal, pixel_buffer, pixel_buffer/decisions, pixel_buffer/optimization/consumer}`, forbidding `{window, ui, pixel_buffer/replay, pixel_buffer/optimization/replay}`; `otool -L` strictly within the 8 allowed libraries, and caller draw code must not import `vendor:darwin/Metal` or CoreVideo directly (fixture-only CV helpers live in a separate `fixture.odin`).

---

## 3. API Contract and Instrumentation

### 3.1 Public API Stability

Every existing public procedure and type in `pixel_buffer/api.odin` and `pixel_buffer/pool.odin` retains its exact signature, enum discriminants, status precedence, and semantics:
- `init`, `acquire`, `draw`, `draw_region`, `cancel`, `poll`, `destroy`, `counters`, `reset_counters`.
- `Buffer`, `Policy`, `Path`, `Alpha`, `Status`, `Ticket`, `Image`, `Pool`, `Pixel_Rect`, `Orientation`, `Region`.

### 3.2 Distinct Logical vs Physical Counters (`pixel_buffer/api.odin`)

Existing logical lease counters keep their exact meaning so every existing test and accounting contract (`pool_test.odin`, `consumer/main.odin`, `benchmark_test.odin`, `check.py`, `region/check_benchmark.py`) remains valid:
- `upload_made` / `upload_released`: **logical** Copy image lease acquisitions and releases (`upload_made - upload_released == live_copy_leases` at every boundary).
- `upload_calls`: logical Copy frame uploads (`1` per executed Copy upload, regardless of linear vs tiled implementation).
- `upload_bytes`: logical pixel bytes transferred (`4 * w * h` per executed Copy upload, excluding source and destination row padding).

New `u64` fields appended to `Counters` (preserving `#assert(size_of(Counters) == COUNTER_FIELDS * size_of(u64))` and compiled completely out when `PIXEL_BUFFER_COUNTERS == false`):

```odin
staging_alloc:              u64, // physical Metal staging allocations (linear buf+tex pair or tiled tex)
staging_release:            u64, // physical Metal staging destructions (evict, rollback, invalid discard, oversize retire, destroy)
staging_reuse:              u64, // successful Copy acquires served from a retired Idle staging entry
staging_evict:              u64, // Idle staging entries evicted on miss or idle byte-budget cap
staging_linear_uploads:     u64, // Copy uploads executed via shared linear buffer + aligned texture view
staging_tiled_uploads:      u64, // Copy uploads executed via tiled texture + replaceRegion fallback (staging-managed)
staging_bytes_allocated:    u64, // cumulative physical staging backing bytes allocated
staging_bytes_released:     u64, // cumulative physical staging backing bytes released
staging_high_water_entries: u64, // single-pool-max committed live physical staging entries since reset_counters() (<= max capacity <= 16)
staging_high_water_bytes:   u64, // single-pool-max committed live physical staging backing bytes since reset_counters()
```

**Tracked bytes and high-water scope semantics**:
- **Tracked `backing_bytes` per entry**:
  - `.Linear`: `dst_pitch * h` — the exact byte length passed to `newBufferWithLength` (includes destination alignment row padding).
  - `.Tiled`: `row * h = 4 * w * h` — the logical uncompressed pixel backing size (Metal does not portably report internal driver tile-swizzle overhead; real GPU allocation residency is independently measured via `gt.memory()` in native tests and accounting benchmarks).
  - `upload_bytes` always records `4 * w * h` on both paths.
- **Upload-kind accounting**: `staging_linear_uploads` or `staging_tiled_uploads` increments by `1` immediately alongside `upload_calls` during staging-managed Copy uploads (so `staging_linear_uploads + staging_tiled_uploads == upload_calls` whenever `faults.no_staging_reuse == false`; in the benchmark-only `no_staging_reuse` baseline mode, staging is bypassed so all `staging_*` counters remain `0`).
- **Per-pool vs process-wide high-water scope**:
  - `Staging_State.high_water_entries` and `Staging_State.high_water_bytes` track the exact **per-pool** maximum of committed residency (`in_use_count + idle_count` and `live_bytes`) from `staging_open` until `staging_close`.
  - `Counters.staging_high_water_entries` and `Counters.staging_high_water_bytes` track the **single-pool maximum** across all pools since `reset_counters()`, updated via a `@(private)` relaxed atomic CAS-max helper (`bump_max`) guarded by `when COUNTERS` inside `apply_staging_counters(n, fx)` using `n.staging.in_use_count + n.staging.idle_count` and `n.staging.live_bytes`. They are never summed across independent concurrent pools, keeping `staging_high_water_entries <= max_pool_capacity <= 16` deterministic.
  - **Mid-acquire transient peak**: Because Step 4 (`staging_evict_for_miss`) releases the victim before Step 5 allocates the replacement, a pool never exceeds `capacity` live physical resources even mid-acquire. A transient Step 5 allocation that fails validation or lock/upload in Step 7/8 is immediately released before `staging_commit`; it faithfully increments both `staging_alloc`/`staging_bytes_allocated` and `staging_release`/`staging_bytes_released` (net 0) and does **not** advance `high_water_entries` or `high_water_bytes`.
- When `PIXEL_BUFFER_COUNTERS=false`, `bump`, `bump_max`, and `apply_staging_counters` compile to zero instructions with zero `-vet` unused-variable warnings.

### 3.3 Private Test Seams, Benchmark Timing Hook, and Visibility Probes

1. **Private fault/test seams (`@(private) Fault_Plan` in `pixel_buffer/api.odin`)**:
   - `staging_view: int` — fails `buf->newTextureWithDescriptor` on the Nth linear allocation after `newBufferWithLength` succeeded, verifying immediate `buf->release()` and `.Allocation` rollback.
   - `force_tiled: bool` — forces `plan_copy_staging` to select `.Tiled` even on Apple Silicon unified memory, enabling deterministic testing and benchmarking of the tiled fallback path.
   - `no_staging_reuse: bool` — benchmark-only switch disabling staging reuse and linear backing (reproducing the exact pre-optimization fresh-tiled-per-frame baseline algorithm inside paired benchmarks without modifying production code).

2. **Compile-time gated sub-phase timing hook (`@(private) OPT_BENCH` in `pixel_buffer/api.odin`)**:
   - To measure raw per-frame `alloc_ns` and `upload_ns` inside `import_copy` with `PIXEL_BUFFER_COUNTERS=false`, `ODIN_TEST_TRACK_MEMORY=false`, and `MTL_DEBUG_LAYER=0` **without importing `core:time` or adding clock syscalls to production builds**, `api.odin` defines:
     ```odin
     @(private)
     OPT_BENCH :: #config(PIXEL_BUFFER_OPT_BENCH, false)

     @(private)
     Opt_Bench_Timing :: struct {
         now_ns:    proc() -> i64, // nil except when set by #+test test_benchmark_optimization
         alloc_ns:  i64,
         upload_ns: i64,
     }

     @(private)
     opt_bench: Opt_Bench_Timing

     @(private)
     opt_bench_mark :: #force_inline proc() -> i64 {
         when OPT_BENCH {
             if opt_bench.now_ns != nil {return opt_bench.now_ns()}
         }
         return 0
     }

     @(private)
     opt_bench_record :: #force_inline proc(dst: ^i64, start: i64) {
         when OPT_BENCH {
             if opt_bench.now_ns != nil {dst^ = opt_bench.now_ns() - start}
         } else {
             _ = dst
             _ = start
         }
     }
     ```
   - When `PIXEL_BUFFER_OPT_BENCH=false` (the default for every production build, `probe`, `consumer`, `optimization/consumer`, `test_benchmark_direct_vs_copy`, `test_benchmark_region`, and normal `odin test pixel_buffer`), `opt_bench_mark` and `opt_bench_record` compile away completely (zero clock calls, zero branches, zero `core:time` import in `api.odin` or `pool.odin`, zero `-vet` warnings).
   - Only `test_benchmark_optimization` (in `#+test` `benchmark_test.odin`, which already imports `core:time`) injects `opt_bench.now_ns` (monotonic `time.tick_diff` nanoseconds) and resets `opt_bench = {}` on exit.

3. **Negative visibility probe targets (`deps` stage)**:
   - Package-level negative probes compile `_ = pb.<sym>` from an external `main` package against `gekko:pixel_buffer` after a positive control (`_ = pb.Status.Ok; _ = pb.Policy.Direct_Only`) compiles cleanly.
   - Because `Fault_Plan` and `faults` are `@(private)` top-level declarations, their struct fields (`staging_view`, `force_tiled`, `no_staging_reuse`) are already inaccessible externally; negative probes target **top-level `@(private)` declarations** in `pixel_buffer`: all existing `PRIVATE_NAMES` from `pixel_buffer/check.py` **plus** `Staging_Res`, `check_copy_texture`, `copy_rows`, `release_staging_res`, `release_staging_mask`, `apply_staging_counters`, `bump_max`, `OPT_BENCH`, `Opt_Bench_Timing`, `opt_bench`, `opt_bench_mark`, and `opt_bench_record`. Each probe must fail `odin check` with exit 1 and a diagnostic naming the symbol.

### 3.4 Pure Decision Module API (`pixel_buffer/decisions/staging.odin`)

```odin
COPY_IDLE_MAX_BYTES :: u64(64 * 1024 * 1024) // 64 MiB idle cache cap per pool

Staging_Kind :: enum u8 { None = 0, Linear = 1, Tiled = 2 }
Staging_Phase :: enum u8 { Empty = 0, Idle = 1, In_Use = 2 }
Staging_Prep_Mode :: enum u8 { Unavailable = 0, Hit = 1, Alloc_Empty = 2, Alloc_Evict = 3 }

Staging_Plan :: struct {
	kind:          Staging_Kind,
	width:         u64,
	height:        u64,
	row_bytes:     u64,
	dst_pitch:     u64,
	backing_bytes: u64,
	contiguous:    bool,
}

Staging_Entry :: struct {
	phase:         Staging_Phase,
	kind:          Staging_Kind,
	width:         u64,
	height:        u64,
	dst_pitch:     u64,
	backing_bytes: u64,
	owner_slot:    u32,
	owner_gen:     u64,
	last_used_seq: u64,
}

Staging_State :: struct {
	capacity:           int,
	next_seq:           u64,
	in_use_count:       u64,
	idle_count:         u64,
	idle_bytes:         u64,
	live_bytes:         u64,
	high_water_entries: u64,
	high_water_bytes:   u64,
	entries:            [MAX_SLOTS]Staging_Entry,
}

Staging_Prep :: struct {
	mode:        Staging_Prep_Mode,
	index:       u32,
	evict_bytes: u64,
}

Staging_Effects :: struct {
	allocated:       u64,
	released:        u64,
	reused:          u64,
	evicted:         u64,
	parked:          u64,
	allocated_bytes: u64,
	released_bytes:  u64,
	release_mask:    u32, // bit i set iff staging.entries[i] just became Empty and native must release staging_res[i]
}
```

Pure total procedures (all `"contextless"`):
- `plan_copy_staging(w, h, src_pitch: u64, unified: bool, linear_align, max_buffer_len: u64, force_tiled: bool) -> Staging_Plan`
- `staging_open(st: ^Staging_State, capacity: int)`
- `staging_prepare(st: ^Staging_State, plan: Staging_Plan) -> Staging_Prep` *(pure read-only; no unused `slot`/`gen` parameters)*
- `staging_evict_for_miss(st: ^Staging_State, prep: Staging_Prep) -> Staging_Effects`
- `staging_commit(st: ^Staging_State, prep: Staging_Prep, plan: Staging_Plan, slot: u32, gen: u64) -> Staging_Effects`
- `staging_abort(st: ^Staging_State, prep: Staging_Prep, allocated_fresh: bool, invalid_reused: bool, plan: Staging_Plan) -> Staging_Effects`
- `staging_retire(st: ^Staging_State, entry_idx: u32, slot: u32, gen: u64) -> Staging_Effects`
- `staging_close(st: ^Staging_State) -> Staging_Effects`
- `staging_invariant(pool: ^State, st: ^Staging_State, slot_to_entry_plus1: ^[MAX_SLOTS]u32) -> (bool, string)`

**Strict `release_mask` ownership contract**:
- Bit `i` (`u32(1) << i`, `0 <= i < capacity`) is set in `Staging_Effects.release_mask` **if and only if** `staging.entries[i]` just transitioned from a populated state (`.Idle` or `.In_Use`) to `.Empty`. Native code executes `release_staging_mask(n, fx.release_mask)`, which releases `n.staging_res[i]` (texture first, then buffer if non-nil) and zeroes `n.staging_res[i] = {}`.
- `release_mask` **never** sets a bit for an uncommitted local `(buf, tex)` allocated in Step 5 (`staging_res[prep.index]` is still `nil`). On `allocated_fresh` rollback, `staging_abort` returns `release_mask = 0` and `import_copy` directly releases its local `(tex, buf)`.

**Exact preconditions, postconditions, and total out-of-domain no-op rules** (using `valid_capacity(c) := (1 <= c && c <= MAX_SLOTS)` and `valid_plan(p) := (p.kind == .Linear && 1 <= p.width <= MAX_AXIS && 1 <= p.height <= MAX_AXIS && p.row_bytes == 4*p.width && p.row_bytes <= p.dst_pitch <= COPY_PITCH_LIMIT && p.dst_pitch % 4 == 0 && p.backing_bytes == p.dst_pitch * p.height) || (p.kind == .Tiled && 1 <= p.width <= MAX_AXIS && 1 <= p.height <= MAX_AXIS && p.row_bytes == 4*p.width && p.dst_pitch == p.row_bytes && p.backing_bytes == p.row_bytes * p.height && !p.contiguous)`):

1. **`staging_open(st, capacity)`**:
   - Out-of-domain (`!valid_capacity(capacity)`): resets `st^ = {}` (closed/empty).
   - Valid: resets `st^ = {}` and sets `st.capacity = capacity`.
2. **`staging_prepare(st, plan) -> Staging_Prep`** (read-only; never mutates `st`):
   - Out-of-domain (`!valid_capacity(st.capacity) || !valid_plan(plan)`): returns `Staging_Prep{mode = .Unavailable}`.
   - Priority 1 (`.Hit`): scans `0 ..< st.capacity` for `.Idle` entries matching `(kind, width, height, dst_pitch)`; chooses MRU (strictly largest `last_used_seq`, tie-breaking by lowest index `i`); returns `{mode = .Hit, index = u32(best), evict_bytes = 0}`.
   - Priority 2 (`.Alloc_Empty`): scans `0 ..< st.capacity` for lowest index `i` with `phase == .Empty`; returns `{mode = .Alloc_Empty, index = u32(i), evict_bytes = 0}`.
   - Priority 3 (`.Alloc_Evict`): scans `0 ..< st.capacity` for `.Idle` entries; chooses LRU (strictly smallest `last_used_seq`, tie-breaking by lowest index `i`); returns `{mode = .Alloc_Evict, index = u32(best), evict_bytes = st.entries[best].backing_bytes}`.
   - Otherwise (all `capacity` entries are `.In_Use`): returns `{mode = .Unavailable}`.
3. **`staging_evict_for_miss(st, prep) -> Staging_Effects`**:
   - Domain guard: requires `valid_capacity(st.capacity)`, `prep.mode == .Alloc_Evict`, `u64(prep.index) < u64(st.capacity)`, and `st.entries[prep.index].phase == .Idle`. Otherwise: total no-op leaving `st` unchanged and returning `{}`.
   - Transition: `bytes := st.entries[prep.index].backing_bytes`; zero `st.entries[prep.index] = {}` (`.Idle → .Empty`); `st.idle_count -= 1`; `st.idle_bytes -= bytes`; `st.live_bytes -= bytes`.
   - Returns `{released = 1, evicted = 1, released_bytes = bytes, release_mask = u32(1) << prep.index}`.
4. **`staging_commit(st, prep, plan, slot, gen) -> Staging_Effects`**:
   - Common domain guard: requires `valid_capacity(st.capacity)`, `valid_plan(plan)`, `u64(prep.index) < u64(st.capacity)`, `u64(slot) < u64(st.capacity)`, `gen != 0`, and no existing `.In_Use` entry in `0 ..< st.capacity` has `owner_slot == slot`.
   - Mode `.Hit`: requires `e.phase == .Idle && e.kind == plan.kind && e.width == plan.width && e.height == plan.height && e.dst_pitch == plan.dst_pitch && e.backing_bytes == plan.backing_bytes`.
     - Transition: `e.phase = .In_Use`, `e.owner_slot = slot`, `e.owner_gen = gen`; `st.idle_count -= 1`; `st.in_use_count += 1`; `st.idle_bytes -= e.backing_bytes`.
     - Returns `{reused = 1}` (`release_mask = 0`).
   - Mode `.Alloc_Empty` **or** `.Alloc_Evict`: **both** strictly require `e.phase == .Empty` (guaranteeing Step 4 `staging_evict_for_miss` already emptied an `.Alloc_Evict` victim; calling `staging_commit` with `.Alloc_Evict` while the entry is still `.Idle` is rejected as a total no-op).
     - Transition: `e = Staging_Entry{phase = .In_Use, kind = plan.kind, width = plan.width, height = plan.height, dst_pitch = plan.dst_pitch, backing_bytes = plan.backing_bytes, owner_slot = slot, owner_gen = gen, last_used_seq = 0}`; `st.in_use_count += 1`; `st.live_bytes += plan.backing_bytes`; `st.high_water_entries = max(st.high_water_entries, st.in_use_count + st.idle_count)`; `st.high_water_bytes = max(st.high_water_bytes, st.live_bytes)`.
     - Returns `{allocated = 1, allocated_bytes = plan.backing_bytes}` (`release_mask = 0`).
   - Mode `.Unavailable` or any violated guard: total no-op leaving `st` unchanged and returning `{}`.
5. **`staging_abort(st, prep, allocated_fresh, invalid_reused, plan) -> Staging_Effects`**:
   - Domain guard: if `!valid_capacity(st.capacity) || u64(prep.index) >= u64(st.capacity) || (allocated_fresh && invalid_reused)`: total no-op returning `{}`.
   - Case `allocated_fresh == true` (uncommitted local `(buf, tex)` rolled back in Step 7 or Step 8):
     - Requires `(prep.mode == .Alloc_Empty || prep.mode == .Alloc_Evict)`, `st.entries[prep.index].phase == .Empty`, and `valid_plan(plan)`. Otherwise total no-op returning `{}`.
     - `st` is unchanged (`entries[prep.index]` remains `.Empty`; `high_water_*` unchanged).
     - Returns `{allocated = 1, released = 1, allocated_bytes = plan.backing_bytes, released_bytes = plan.backing_bytes, release_mask = 0}`. Native directly releases local `(tex, buf)` and calls `apply_staging_counters(n, fx)`.
   - Case `invalid_reused == true` (cached `.Idle` entry failed `check_copy_texture` in Step 7):
     - Requires `prep.mode == .Hit` and `st.entries[prep.index].phase == .Idle`. Otherwise total no-op returning `{}`.
     - Transition: `bytes := st.entries[prep.index].backing_bytes`; zero `st.entries[prep.index] = {}` (`.Idle → .Empty`); `st.idle_count -= 1`; `st.idle_bytes -= bytes`; `st.live_bytes -= bytes`.
     - Returns `{released = 1, released_bytes = bytes, release_mask = u32(1) << prep.index}` (`evicted = 0`). Native executes `release_staging_mask` and `apply_staging_counters`.
   - Case `allocated_fresh == false && invalid_reused == false` (failed Step 5 before complete resource creation, or Step 8 `.Access` fault on `.Hit`):
     - Total no-op leaving `st` unchanged and returning `{}` (`release_mask = 0`).
6. **`staging_retire(st, entry_idx, slot, gen) -> Staging_Effects`**:
   - Domain guard: requires `valid_capacity(st.capacity)`, `u64(entry_idx) < u64(st.capacity)`, `u64(slot) < u64(st.capacity)`, `gen != 0`, `st.entries[entry_idx].phase == .In_Use`, `st.entries[entry_idx].owner_slot == slot`, and `st.entries[entry_idx].owner_gen == gen`. Otherwise: total no-op returning `{}`.
   - Let `bytes := st.entries[entry_idx].backing_bytes`.
   - If `bytes > COPY_IDLE_MAX_BYTES` (oversize immediate release):
     - Zero `st.entries[entry_idx] = {}` (`.In_Use → .Empty`); `st.in_use_count -= 1`; `st.live_bytes -= bytes`.
     - Returns `{released = 1, released_bytes = bytes, release_mask = u32(1) << entry_idx}` (`evicted = 0`, `parked = 0`).
   - Else (`bytes <= COPY_IDLE_MAX_BYTES`):
     - While `st.idle_bytes + bytes > COPY_IDLE_MAX_BYTES`: select `.Idle` victim `v` in `0 ..< st.capacity` with strictly smallest `last_used_seq` (tie-breaking by lowest index `v`); let `vb := st.entries[v].backing_bytes`; zero `st.entries[v] = {}`; `st.idle_count -= 1`; `st.idle_bytes -= vb`; `st.live_bytes -= vb`; accumulate `fx.released += 1`, `fx.evicted += 1`, `fx.released_bytes += vb`, `fx.release_mask |= u32(1) << v`.
     - `seq := st.next_seq + 1 if st.next_seq < max(u64) else max(u64)`; `st.next_seq = seq`.
     - Set `entries[entry_idx].phase = .Idle`, `owner_slot = 0`, `owner_gen = 0`, `last_used_seq = seq`; `st.in_use_count -= 1`; `st.idle_count += 1`; `st.idle_bytes += bytes`; `fx.parked = 1`.
     - Returns `fx`.
7. **`staging_close(st) -> Staging_Effects`**:
   - If `!valid_capacity(st.capacity)`: resets `st^ = {}` and returns `{}`.
   - Defensive guard: if `st.in_use_count != 0`, total no-op leaving `st` unchanged and returning `{}`.
   - Otherwise: for every `i in 0 ..< st.capacity` with `st.entries[i].phase == .Idle`, accumulate `fx.released += 1`, `fx.released_bytes += st.entries[i].backing_bytes`, `fx.release_mask |= u32(1) << i`; then reset `st^ = {}` and return `fx`.

Every single transition above unconditionally satisfies the exact conservation equations:
- $\Delta(\text{in\_use\_count} + \text{idle\_count}) = fx.\text{allocated} - fx.\text{released}$
- $\Delta(\text{live\_bytes}) = fx.\text{allocated\_bytes} - fx.\text{released\_bytes}$

---

## 4. Concrete Invariants, Memory Ownership, and Transaction Order

### 4.1 Storage Layout and Zero-Safe `Lease` Representation

`Native` (allocated once in `init` from its saved allocator and freed in `destroy`) embeds:
- Immutable device facts queried once during `init`: `unified := bool(n.device->hasUnifiedMemory())`, `linear_align := u64(n.device->minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm))`, `max_buffer_len := u64(n.device->maxBufferLength())`.
- `staging: dec.Staging_State` (inline `[16]Staging_Entry`, zero heap pointers; initialized via `dec.staging_open(&n.staging, capacity)` right after `dec.apply(&n.ledger, step)` in `init`).
- `staging_res: [dec.MAX_SLOTS]Staging_Res` where `@(private) Staging_Res :: struct { buffer: ^MTL.Buffer, texture: ^MTL.Texture }`.
- **Zero-safe `Lease` fields**:
  ```odin
  @(private)
  Lease :: struct {
      input:               rawptr,       // CVPixelBufferRef +1
      wrapper:             rawptr,       // CVMetalTextureRef +1, Direct only
      texture:             ^MTL.Texture, // borrowed from wrapper (Direct), borrowed from staging_res (Copy), or owned +1 (no_staging_reuse)
      command:             ^gpu.Command, // +1 once drawn
      src_id:              u32,
      staging_entry_plus1: u32,          // 0 = none; 1..=u32(capacity) = staging entry index (staging_entry_plus1 - 1)
      staging_buf:         ^MTL.Buffer,  // borrowed alias of staging_res[entry].buffer (Linear Copy only), nil otherwise
  }
  ```
  Because `staging_entry_plus1 == 0` unambiguously denotes "no attached staging entry", zero-initialization via `new(Native, allocator)`, Direct `Lease{input = ..., wrapper = ..., texture = ..., src_id = ...}` literals in `import_direct`, clearing via `lease^ = {}` in `retire_slot`, `no_staging_reuse` baseline `Lease{input = ..., texture = ...}`, and synthetic `Lease{input = ..., texture = ...}` literals in `pool_test.odin` can **never** alias staging entry `0`.

No `make`, `new`, `append`, `resize`, or `context.temp_allocator` usage occurs anywhere inside `acquire`, `draw`, `draw_region`, `cancel`, `poll`, or `destroy`.

### 4.2 Invalid-Input Contract, Linear Alignment, Pitch-Aware Row Copy, and Metal Validation

1. **Total input validation in `plan_copy_staging`**:
   - If `w < 1 || w > MAX_AXIS || h < 1 || h > MAX_AXIS`: return zero `Staging_Plan{kind = .None}`.
   - Let `row := 4 * w` (guaranteed `4 <= row <= 65536 = COPY_PITCH_LIMIT`).
   - If `src_pitch < row || src_pitch > COPY_PITCH_LIMIT || src_pitch % 4 != 0`: return zero `Staging_Plan{kind = .None}`.
2. **Linear vs Tiled selection (valid inputs)**:
   - `.Linear` is selected iff all of the following hold:
     - `!force_tiled && unified`
     - `linear_align >= 4 && linear_align <= COPY_PITCH_LIMIT && (linear_align & (linear_align - 1)) == 0`
     - `dst_pitch := ((row + linear_align - 1) / linear_align) * linear_align` satisfies `row <= dst_pitch <= COPY_PITCH_LIMIT` and `dst_pitch % linear_align == 0` (guaranteed for every power-of-two `4 <= linear_align <= 65536`)
     - `backing_bytes := dst_pitch * h` satisfies `backing_bytes <= max_buffer_len` (note `dst_pitch * h <= 65536 * 16384 = 1 GiB << 2^63 - 1`, overflow-free).
     - `contiguous := (src_pitch == row && dst_pitch == row)`.
   - Otherwise `.Tiled` is selected with `dst_pitch = row`, `backing_bytes = row * h`, `contiguous = false`.
3. **Row copy safety (`@(private) copy_rows`)**:
   - When `contiguous == true`: one `mem.copy(dst, src, int(row * h))`. Reads `[0, row * h) = [0, span) ⊆ [0, data_size)` and writes `[0, backing_bytes)`.
   - When `contiguous == false` (any source or destination padding): loop `y in 0 ..< h`, `mem.copy(dst[y * dst_pitch:], src[y * src_pitch:], int(row))`.
   - For every `y < h`: read range `[y * src_pitch, y * src_pitch + row)` stays strictly within `[0, (h - 1) * src_pitch + row) = [0, span) ⊆ [0, data_size)`. **Final source row padding is never read.** Write range `[y * dst_pitch, y * dst_pitch + row)` stays strictly within `[0, h * dst_pitch) = [0, backing_bytes)`, and rows are pairwise disjoint.
   - GPU sampling clamps coordinates to `[0, w - 1] × [0, h - 1]` via texture dimensions `(w, h)` and `address::clamp_to_edge`, so destination padding bytes `[row, dst_pitch)` are never sampled.
4. **Metal creation options for Linear**:
   - Buffer: `n.device->newBufferWithLength(NS.UInteger(plan.backing_bytes), {.CPUCacheModeWriteCombined})` (implicit `.StorageModeShared`).
   - Texture descriptor: `texture2DDescriptorWithPixelFormat(.BGRA8Unorm, w, h, false)`, `usage = {.ShaderRead}`, `storageMode = .Shared`, `cpuCacheMode = .WriteCombined`.
   - Texture view: `buf->newTextureWithDescriptor(td, 0, NS.UInteger(plan.dst_pitch))`.
   - If `td == nil` or `buf == nil` or `tex == nil` (or injected `faults.texture` / `faults.staging_view`): immediately release any created `buf` (`buf->release()`) and fail `.Allocation` with zero leaked references.
5. **Complete Metal validation (`@(private) check_copy_texture(n, tex, buf, plan) -> dec.Acquire_Fail`)**:
   - Device check (first, matching `check_texture` and `pool_test.odin:test_acquire_faults_roll_back`):
     - `if tex->device() != n.device || (buf != nil && buf->device() != n.device) || should_fail(&faults.tex_device) { return .Device }`
   - Common layout checks (any mismatch returns `.Layout`):
     - `tex->pixelFormat() == .BGRA8Unorm && tex->textureType() == ._2D`
     - `u64(tex->width()) == plan.width && u64(tex->height()) == plan.height`
     - `tex->sampleCount() == 1 && tex->arrayLength() == 1 && tex->mipmapLevelCount() == 1`
     - `.ShaderRead in tex->usage() && !bool(tex->isFramebufferOnly()) && tex->storageMode() != .Memoryless`
     - `tex->parentTexture() == nil && tex->iosurface() == nil`
   - Linear-specific checks (`plan.kind == .Linear`, any mismatch returns `.Layout`):
     - `buf != nil && tex->buffer() == buf && tex->rootResource() == (^MTL.Resource)(buf)`
     - `tex->bufferOffset() == 0 && u64(tex->bufferBytesPerRow()) == plan.dst_pitch`
     - `tex->storageMode() == .Shared && tex->cpuCacheMode() == .WriteCombined`
     - `buf->contents() != nil && u64(buf->length()) >= plan.backing_bytes`
   - Tiled-specific checks (`plan.kind == .Tiled`, any mismatch returns `.Layout`):
     - `buf == nil && tex->buffer() == nil`

### 4.3 Ownership, Retirement Gate, Bounded Memory, and Exact Transactional Order

1. **Pool-wide structural invariants** (holding at every external boundary):
   - **I1 (Closed emptiness)**: `active_owner == 0` ⟹ `staging.capacity == 0`, all entries `Empty`, `in_use_count == 0`, `idle_count == 0`, `idle_bytes == 0`, `live_bytes == 0`, all `staging_res[i]` pointers `nil`.
   - **I2 (Capacity bound)**: `in_use_count + idle_count <= staging.capacity == pool.capacity <= 16`. Entries at `i >= capacity` are `Empty` with `nil` resources.
   - **I3 (Idle byte budget)**: `idle_bytes <= COPY_IDLE_MAX_BYTES` (`64 MiB`). Active `In_Use` leases are bounded only by `capacity` and device memory, so valid large frames are never falsely rejected while idle hoarding is strictly capped.
   - **I4 (1-to-1 live Copy bijection & data-race freedom)**:
     - Every `In_Use` entry `k` owns valid Metal resource(s) in `staging_res[k]` and names a unique live Copy lease `(s, g)` (`pool.slots[s].phase != Vacant`, `path == Copy`, `gen == g`, `leases[s].staging_entry_plus1 == u32(k) + 1`).
     - Every live Copy lease `(s, g)` (outside `no_staging_reuse`) has `leases[s].staging_entry_plus1 == u32(k) + 1` with `k < capacity`, `entries[k].phase == .In_Use`, `entries[k].owner_slot == s`, `entries[k].owner_gen == g`.
     - Direct and Vacant slots have `staging_entry_plus1 == 0`, `staging_buf == nil`, and never touch staging entries.
     - No `Idle` entry is attached to any live lease; `staging_prepare` hits **only** `.Idle` entries matching `(kind, width, height, dst_pitch)` (MRU tie-break); eviction touches **only** `.Idle` entries (LRU tie-break).
   - **I5 (Strict terminal retirement gate)**:
     - An `In_Use` entry leaves `In_Use` **only** during `retire_slot` after `dec.apply` vacates the owning lease on (a) `Ready` `cancel`, (b) `Bound` `cancel` with observed `NotEnqueued`, or (c) `Bound`/`In_Flight` `poll` with observed `Completed` or `Error`.
     - `Bound`/`In_Flight` commands (and `Ready` Copy leases before `draw`) can never have their staging buffer overwritten, evicted, or freed while live.
     - Because `dec.apply` vacates `sl.phase` and `sl.path` while preserving `sl.gen`, `retire_slot` passes `n.ledger.slots[i].gen` (equal to the retired ticket's `generation`) to `dec.staging_retire(&n.staging, lease.staging_entry_plus1 - 1, u32(i), n.ledger.slots[i].gen)`.
   - **I6 (Physical vs logical conservation)**:
     - Physical: `staging_alloc - staging_release == in_use_count + idle_count` and `staging_bytes_allocated - staging_bytes_released == live_bytes`.
     - Logical: `upload_made - upload_released == live_copy_leases == in_use_count` (when `no_staging_reuse == false`).
   - **I7 (Physical release order)**: `@(private) release_staging_res(res: ^Staging_Res)` always executes `if res.texture != nil { gpu.release_texture(&res.texture) }` first, then `if res.buffer != nil { res.buffer->release(); res.buffer = nil }`. `@(private) release_staging_mask(n, mask)` iterates `i in 0 ..< MAX_SLOTS` and calls `release_staging_res(&n.staging_res[i])` for every set bit `i`.
   - **I8 (Target aliasing)**: `observe_draw` preserves all existing target checks (`target == tex`, `parentTexture != nil`, `buffer != nil`, `rootResource == tex`, IOSurface equality/ID) and additionally rejects `lease.staging_buf != nil && target->rootResource() == (^MTL.Resource)(lease.staging_buf)` with `.Target`.
   - **I9 (Reentry & busy guard)**: `p.busy` remains `true` through all of `acquire`, `retire_slot` (including staging park/evict and `CFRelease(lease.input)`), and `destroy` (including `staging_close` draining all `Idle` entries). Nested callbacks see `.Busy`.

2. **Exact `import_copy` transactional order, rollback, and counter updates**:
   1. Preflight `dec.plan_layout` and `dec.apply` on `scratch := n.ledger` in `acquire` (selects lowest vacant non-exhausted `slot := u32(pre.index)` and `gen := pre.ticket.generation`; no retain, lock, staging mutation, or generation advance on rejection).
   2. Retain `CVPixelBufferRef` (`bump(&totals.input_retained)`).
   3. Compute `plan := dec.plan_copy_staging(w, h, pitch, n.unified, n.linear_align, n.max_buffer_len, faults.force_tiled)` and `prep := dec.staging_prepare(&n.staging, plan)`. (Defensive guard: if `plan.kind == .None` return `.Layout`, `partial = false`; if `prep.mode == .Unavailable` return `.Allocation`, `partial = false`.)
   4. *(Timing mark `alloc_t0 := opt_bench_mark()`)* If `prep.mode == .Alloc_Evict`:
      - `ev_fx := dec.staging_evict_for_miss(&n.staging, prep)`
      - `release_staging_mask(n, ev_fx.release_mask)` *(physically releases victim `staging_res[prep.index]` **before** allocating replacement; `staging_res[prep.index]` is now `nil` and `entries[prep.index].phase == .Empty`)*
      - `apply_staging_counters(n, ev_fx)` *(bumps `staging_evict += 1`, `staging_release += 1`, `staging_bytes_released += ev_fx.released_bytes`, maintaining I6 even if Step 5 fails)*.
   5. Acquire or borrow physical Metal object(s):
      - `.Hit`: `buf = n.staging_res[prep.index].buffer`, `tex = n.staging_res[prep.index].texture`, `allocated_fresh = false`.
      - `.Alloc_Empty` / `.Alloc_Evict`: allocate local Linear `(buf, tex)` or Tiled `(nil, tex)`. On failure (`nil` or `faults.texture` / `faults.staging_view`): release any partial local `buf` immediately (`buf->release()`), call `_ = dec.staging_abort(&n.staging, prep, false, false, plan)` (no-op `{}`), return `{}, .Allocation, false` (outer `acquire` releases `CVPixelBufferRef`). On success: `allocated_fresh = true` (still uncommitted in local `(buf, tex)`; `staging_res[prep.index]` remains `nil`).
      - *(Record `opt_bench_record(&opt_bench.alloc_ns, alloc_t0)`)*
   6. Logical lease acquisition starts: `bump(&totals.upload_made)` (`partial = true` on all subsequent error returns).
   7. Validate `f := check_copy_texture(n, tex, buf, plan)`:
      - On failure (`f != .None`, i.e., `.Device` or `.Layout`):
        - `bump(&totals.upload_released)`
        - If `allocated_fresh`:
          - `ab_fx := dec.staging_abort(&n.staging, prep, true, false, plan)` → `{allocated = 1, released = 1, allocated_bytes = plan.backing_bytes, released_bytes = plan.backing_bytes, release_mask = 0}`.
          - Release local `(tex, buf)` directly via `tmp := Staging_Res{buf, tex}; release_staging_res(&tmp)`.
          - `apply_staging_counters(n, ab_fx)`.
        - Else (`.Hit` cached entry failed validation):
          - `ab_fx := dec.staging_abort(&n.staging, prep, false, true, plan)` → `{released = 1, released_bytes = bytes, release_mask = 1 << prep.index}`.
          - `release_staging_mask(n, ab_fx.release_mask)` and `apply_staging_counters(n, ab_fx)`.
        - Return `{}, f, true` (outer `acquire` releases `CVPixelBufferRef` and applies rollback).
   8. `CVPixelBufferLockBaseAddress(input, CV_LOCK_READ_ONLY)` → `CVPixelBufferGetBaseAddress(input)` → upload (`upload_t0 := opt_bench_mark()`; `copy_rows` for Linear or `replaceRegion` for Tiled; `opt_bench_record(&opt_bench.upload_ns, upload_t0)`) → `bump(&totals.upload_calls)`, `bump(&totals.upload_bytes, 4 * w * h)`, `bump(&totals.staging_linear_uploads)` (or `staging_tiled_uploads`) → `CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)`:
      - Every successful lock unlocks with identical flags exactly once on all paths.
      - On lock, base, or unlock failure (`.Access`):
        - `bump(&totals.upload_released)`
        - `ab_fx := dec.staging_abort(&n.staging, prep, allocated_fresh, false, plan)`
        - If `allocated_fresh`: release local `(tex, buf)` directly via `tmp := Staging_Res{buf, tex}; release_staging_res(&tmp)` and call `apply_staging_counters(n, ab_fx)` (`allocated = 1, released = 1`, bytes balanced, `release_mask = 0`, zero newly retained GPU memory).
        - If `.Hit`: `ab_fx` is `{}` (`release_mask = 0`); entry stays `.Idle` untouched in `n.staging` / `staging_res[prep.index]` (any future acquire overwrites all pixels before exposure).
        - Return `{}, .Access, true` (outer `acquire` releases `CVPixelBufferRef`).
   9. Commit:
      - `cm_fx := dec.staging_commit(&n.staging, prep, plan, slot, gen)`
      - If `allocated_fresh`: `n.staging_res[prep.index] = Staging_Res{buffer = buf, texture = tex}`
      - `apply_staging_counters(n, cm_fx)` *(bumps `staging_alloc`/`staging_bytes_allocated` or `staging_reuse`, and updates `staging_high_water_entries`/`staging_high_water_bytes`)*
      - Return `Lease{input = input, texture = tex, staging_entry_plus1 = prep.index + 1, staging_buf = buf}, .None, true`; outer `acquire` commits `dec.apply(&n.ledger, step)` and stores `n.leases[slot] = lease`.
   - *(When `faults.no_staging_reuse` is enabled by the benchmark baseline arm only, `import_copy` allocates a fresh tiled texture outside the staging table with `staging_entry_plus1 = 0`, `staging_buf = nil`, still recording `alloc_ns` and `upload_ns` when `OPT_BENCH`, and `retire_slot` releases it directly with `gpu.release_texture`, executing the exact pre-optimization algorithm.)*

3. **`retire_slot` and `destroy` teardown**:
   - In `retire_slot`: release command (if `cmd_rel > 0`); if `image_rel > 0`, handle Direct (`wrapper != nil`), else staging-managed Copy (`staging_entry_plus1 > 0`: call `ret_fx := dec.staging_retire(&n.staging, lease.staging_entry_plus1 - 1, u32(i), n.ledger.slots[i].gen)`, `release_staging_mask(n, ret_fx.release_mask)`, `apply_staging_counters(n, ret_fx)`, `bump(&totals.upload_released)`), else `no_staging_reuse` fallback (`lease.texture != nil`: `gpu.release_texture(&lease.texture)`, `bump(&totals.upload_released)`); release input (`CFRelease(lease.input)\n\t\tbump(&totals.input_released)` — exact parent mutation anchor preserved verbatim); flush if `fx.flush > 0`; bump `submits_observed` if `fx.submit > 0`; clear `lease^ = {}`.
   - In `destroy`: if any slot is live, `dec.apply` returns `.Busy` leaving staging and leases untouched. When empty (`res.fx.pool_rel > 0`): call `close_fx := dec.staging_close(&n.staging)`, execute `release_staging_mask(n, close_fx.release_mask)` and `apply_staging_counters(n, close_fx)`, then flush cache, release pipelines, cache, device, free `Native`, and zero `p^ = {}`.

---

## 5. Proof Obligations, Vectors, and Quint Replay

### 5.1 Audited Lean 4 Proofs (`pixel_buffer/optimization/Staging.lean`)

Independent mathematical definitions (no assumed implementation equality, no `sorry`, `admit`, `native_decide`, or extra axioms). Verified via `.raven/raven lean prove pixel_buffer/optimization/Staging.lean`, `lean -DwarningAsError=true`, and explicit `#print axioms` audit over all 10 named theorems allowing only `propext`, `Classical.choice`, `Quot.sound`:

1. **`plan_invalid_none`**: Whenever `w = 0 ∨ w > MAX_AXIS ∨ h = 0 ∨ h > MAX_AXIS ∨ src_pitch < 4 * w ∨ src_pitch > COPY_PITCH_LIMIT ∨ src_pitch % 4 ≠ 0`, `planCopyStaging` returns the exact zero `StagingPlan` (`kind = .None` and all numeric/bool fields zero/false).
2. **`plan_linear_bounds`**: Whenever `planCopyStaging` returns `.Linear`, inputs satisfy valid Copy geometry, `align` is a power of two in `[4, 65536]`, `4 * w ≤ dst_pitch ≤ 65536`, `dst_pitch % align = 0`, `dst_pitch % 4 = 0`, `backing_bytes = dst_pitch * h ≤ max_buffer_len`, and `backing_bytes ≤ 2^30 < 2^63 - 1`.
3. **`plan_row_safety`**: For every valid Copy layout (`plan.kind ≠ .None`) and every `y < h`, source read `[y * src_pitch, y * src_pitch + row)` satisfies `y * src_pitch + row ≤ (h - 1) * src_pitch + row = span ≤ data_size` (never reads final row padding), destination write `[y * dst_pitch, y * dst_pitch + row)` satisfies `y * dst_pitch + row ≤ backing_bytes`, and distinct rows `y₁ ≠ y₂` write disjoint destination intervals.
4. **`plan_contiguous_equiv`**: Whenever `contiguous = true`, the single interval `[0, row * h)` covers the exact union of per-row source and destination ranges for `0 ≤ y < h`.
5. **`plan_fallback_total`**: For valid Copy geometry, non-unified devices, invalid alignments (`0`, non-power-of-two, `> 65536`), `backing_bytes > max_buffer_len`, or `force_tiled` always produce `.Tiled` and never `.Linear` or `.None`.
6. **`prepare_progress`**: In any well-formed open state with `in_use_count < capacity` and valid `plan` (`valid_plan(plan)`), `staging_prepare` never returns `.Unavailable`; it returns `.Hit` only on a matching `.Idle` entry, `.Alloc_Empty` only on an `.Empty` entry, and `.Alloc_Evict` only on an `.Idle` entry.
7. **`step_preserves_well_formed`**: Every coupled transition (`open`, `acquire` Direct/Copy hit/miss/evict/abort, `draw`, `cancel`, `poll` pending/terminal, `destroy` busy/ok, plus all out-of-domain no-op calls) preserves `WellFormed` (I1–I6): closed emptiness, `in_use + idle ≤ capacity`, `idle_bytes ≤ COPY_IDLE_MAX_BYTES`, exact 1-to-1 bijection between live Copy leases and `In_Use` entries via zero-safe `slot_to_entry_plus1`, and Direct non-interference.
8. **`no_live_overwrite_or_evict`**: Neither `staging_prepare` (hit), `staging_evict_for_miss`, `staging_commit`, nor `staging_retire` eviction ever selects or mutates an `.In_Use` entry; an `.In_Use` entry changes phase only when its owning lease vacates via terminal retirement or authorized cancellation; `staging_commit` with `.Alloc_Evict` on a non-`.Empty` entry is a no-op.
9. **`conservation_and_rollback`**: Every transition's `Staging_Effects` satisfies `Δ(in_use + idle) = allocated - released` and `Δ(live_bytes) = allocated_bytes - released_bytes`; logical `(upload_acq - upload_rel)` delta equals `Δ(in_use)`; `staging_abort` preserves `in_use` and live leases, never increases `live_bytes`, sets `release_mask = 0` on `allocated_fresh`, and sets `release_mask = 1 << idx` on `invalid_reused`; successful `destroy` drains `idle_count = 0`, `live_bytes = 0`, balancing physical and logical ledgers to zero.
10. **`trace_preservation`**: Inductive lifting of `WellFormed`, data-race freedom, and physical/logical conservation to arbitrary finite traces starting from the closed initial state.

*(Scope boundary: Lean proves the pure decision model and arithmetic. Odin compilation, CoreVideo/Metal observations, actual `mem.copy` execution, and GPU sampling are verified by vectors, replay, native validation tests, and mutations.)*

### 5.2 Keyed Lean/Odin Vector Agreement (`pixel_buffer/optimization/vectors/main.odin`)

Python generates a deduplicated input-only TSV key file (fixed seed, zero result columns) fed to `mise exec -- lean --run pixel_buffer/optimization/Staging.lean <keys>` and `optimization/vectors` compiled in both `debug` and `speed`:
- **`P` keys (`plan_copy_staging`)**: Cross-product of `w, h ∈ {0, 1, 2, 3, 5, 7, 1920, 1080, 16383, 16384, 16385}`, `src_pitch ∈ {row-1, row, row+3, row+4, row+64, 65536, 65540}`, `unified ∈ {0, 1}`, `linear_align ∈ {0, 1, 2, 3, 4, 8, 12, 16, 64, 256, 4096, 65536, 65537}`, `max_buffer_len ∈ {0, backing-1, backing, backing+1, 20 GiB}`, `force_tiled ∈ {0, 1}`. Checked against Lean output AND an independent Python big-integer oracle (including every invalid-input `.None` case).
- **`S` keys (staging transitions)**: Pre-states across **`capacity ∈ {0, 1, 2, 3}`**, all entry phase combinations (`Empty`/`Idle`/`In_Use`), matching and mismatching `(kind, w, h, dst_pitch)`, LRU/MRU sequences including equal-seq tie-breaks and `max(u64)` saturation, byte sizes below/at/above `COPY_IDLE_MAX_BYTES = 64 MiB` (including multi-victim eviction where retiring one `64 MiB` entry evicts **2** `.Idle` victims simultaneously at `capacity = 3`), and **all** operations including out-of-domain no-ops:
  - `open`, `prepare`, `evict_for_miss`, `commit` (valid `.Hit`/`.Alloc_Empty`/post-evict `.Alloc_Evict`, plus out-of-domain `.Alloc_Evict` on `.Idle`, duplicate `owner_slot`, `gen == 0`, invalid plan), `prepare_evict_commit`, `prepare_evict_abort_fresh`, `abort` (`allocated_fresh`, `invalid_reused`, neither, both-true out-of-domain, wrong phase/mode), `retire` (0-victim park, 1-victim LRU evict, **2-victim LRU evict at `capacity = 3`**, oversize `> 64 MiB` immediate release, mismatched `(slot, gen)` / wrong phase out-of-domain), and `close` (empty, 1–3 `.Idle` drain, closed, and non-zero `in_use_count` out-of-domain), plus seeded random pre-states across `capacity ∈ {0, 1, 2, 3}`.
- Require exact schema, unique keys, identical row counts, `debug == speed == lean`, and 100% coverage of all decision outcomes (including `release_mask` multi-bit patterns and out-of-domain no-ops).

### 5.3 Quint Model and Strict Rust-Backend Replay (`pixel_buffer/optimization/staging.qnt`, `replay/main.odin`)

- **Coupled model & full-lifetime content-corruption oracle**:
  - Models a pool with `capacity ∈ {1, 2, 3}` coupling lease lifecycle (`decisions.odin`), staging cache (`staging.odin`) with **exact production `COPY_IDLE_MAX_BYTES = 67,108,864` (`64 MiB`)**, zero-safe `slot_to_entry_plus1`, and a content-corruption oracle: every Copy acquire writes a unique monotonic `frame_id` into `entries[k].written_frame_id` and records `slot_expected_frame[s] = frame_id`.
  - At every step, `safe` asserts for **every live Copy phase (`Ready`, `Bound`, and `In_Flight`)** that `slot_to_entry_plus1[s] == k + 1`, `entries[k].phase == In_Use`, `entries[k].owner_slot == s`, `entries[k].owner_gen == slots[s].gen`, and `entries[k].written_frame_id == slot_expected_frame[s]`, while Vacant and Direct slots have `slot_to_entry_plus1[s] == 0`.
- **Concrete production-scale geometry palette** (exercising exact `COPY_IDLE_MAX_BYTES = 64 MiB` with zero constant scaling):
  - `G0`: `1920 × 1080` (`dst_pitch = 7680`, `8,294,400` B ≈ `7.91 MiB`) — 1080p steady reuse.
  - `G1`: `3840 × 2160` (`dst_pitch = 15360`, `33,177,600` B ≈ `31.64 MiB`) — two 4K idle entries (`66,355,200` B ≤ `64 MiB`) fit; parking a third entry (`G0` or `G1`) triggers budget LRU eviction.
  - `G2`: `4096 × 4096` (`dst_pitch = 16384`, `67,108,864` B == **exact `64 MiB` boundary**) — retiring `G2` while 2 other entries are `Idle` forces **2-victim LRU eviction** and lands at `idle_bytes == COPY_IDLE_MAX_BYTES`.
  - `G3`: `5120 × 4096` (`dst_pitch = 20480`, `83,886,080` B = `80 MiB > 64 MiB`) — valid Copy geometry while `In_Use`, immediately released on retirement (`parked = 0`, `released = 1`).
  - `G4`: `1280 × 720` (`dst_pitch = 5120`, `3,686,400` B) — alternating size miss-eviction.
  - `G5`: `7 × 5` (`row = 28`, Linear `dst_pitch = 32`, `backing = 160` B; Tiled `dst_pitch = 28`, `backing = 140` B) — exercises padded alignment difference between `.Linear` and `.Tiled`.
- **Quint 0.35.0 Rust-backend invocation**:
  - Checked with `.raven/raven quint check pixel_buffer/optimization/staging.qnt`.
  - Because Quint 0.35.0's `--backend rust` splits `--out-itf` templates at dots (breaking absolute paths containing `.raven`), every `quint test` and `quint run` invocation **must** execute with `cwd` set to a dedicated trace directory under `RIELA_VIDEO_EVIDENCE` and pass a bare relative template (`--out-itf "<name>.{}.itf.json"` for each directed test, `--out-itf "random.{}.itf.json"` inside per-seed subdirectories for random runs).
  - Run 8 named directed witnesses via `quint test --backend rust --seed 41 --match '^<name>$' --max-samples 1` (`steadyReuseTest`, `multiInFlightReverseRetireTest`, `alternatingSizesEvictionTest`, `oversizeAndMultiVictimCapTest`, `discardAndReadyCancelTest`, `faultAndPostEvictRollbackTest`, `mixedDirectAndCopyTest`, `destroyReinitTest`), plus `quint run --backend rust --init init --step step --invariant safe --max-samples 100 --n-traces 100 --max-steps 60` for seeds `41` and `73`.
  - Python audits every ITF trace strictly (duplicate JSON keys rejected, non-finite constants rejected, canonical `#bigint` strings, `#meta.status == "ok"`, exact step count) and requires nonzero coverage across all edges: `linear_alloc`, `tiled_alloc`, `reuse_hit`, `miss_evict`, `post_evict_abort_fresh`, `retire_park`, `retire_exact_cap_64mib`, `retire_multi_victim_evict`, `retire_oversize_release`, `retire_budget_evict`, `abort_fresh`, `abort_reuse_access`, `abort_reuse_invalid`, `direct_acquire`, `reordered_complete`, `bound_discard_cancel`, `ready_cancel`, `gpu_error`, `destroy_drain`, `reinit`.
- **Strict replay (`pixel_buffer/optimization/replay/main.odin`) & negative controls**:
  - Built in `debug` and `speed` using `vendor/raven/quint-odin/{itf,driver,json_strict}.odin` with `require_exact_fields` and checked integer decoding; drives production `dec.apply` and `dec.staging_*` solely from decoded inputs; asserts exact equality on init and every post-state, effect, `release_mask`, `slot_to_entry_plus1`, content `frame_id`, and physical/logical cumulative ledgers (`leaks=0 bad_frees=0`).
  - After all unmodified traces pass on each binary (`debug` and `speed`), run **5 strict-decoder & replay negative controls** plus **shrink verification**:
    1. Falsified state field (`idle_bytes` altered at a known step) → exit 1 with exact `STATE_MISMATCH` naming only the altered field; then run `.raven/raven quint shrink <bad.itf.json> <min.itf.json> --runner <replay-exe>`, asserting minimal prefix length `step + 1` and identical `STATE_MISMATCH` on `<min.itf.json>`.
    2. Unexpected extra field (`act.extra = true`) → exit 1 with `kind DECODE` / `Unexpected_Field` naming `extra`.
    3. Empty trace (`states: []`) → exit 1 with `kind BAD_TRACE`.
    4. Init-only trace (`states: [states[0]]`, zero transitions) → exit 1 naming zero transitions.
    5. Out-of-range integer (`#bigint` `-1` or `2^64` in an unsigned field) → exit 1 with `kind DECODE` range error.

---

## 6. Failure, Hardware Correctness, Mutation, and Performance Test Matrix

### 6.1 Native Hardware Correctness, Telemetry-Off Builds, and Fault Matrix

All native correctness suites (`pixel_buffer/optimization_test.odin` and `pixel_buffer/optimization/consumer/main.odin`) run in both `debug` and `speed` with `MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, requiring `MTLDebugDevice`/`MTLDebugCommandBuffer` class evidence, zero validation diagnostics, zero Odin leaks, and zero bad frees.

**Telemetry-off build gate (`-define:PIXEL_BUFFER_COUNTERS=false`)**:
- Verify with `-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors`:
  1. `odin check pixel_buffer -collection:gekko=. -no-entry-point`
  2. `odin build pixel_buffer/probe -o:speed` + run under `MTL_DEBUG_LAYER=1` asserting `PROBE ok=true cache_made=0` and `otool -L` allowlist
  3. `odin build pixel_buffer/consumer -o:speed` and `odin build pixel_buffer/optimization/consumer -o:speed`

**Native hardware scenario matrix**:

| Scenario | Required Native Hardware Observation |
|---|---|
| Changed pixels on reuse | Two sequential same-size Copy frames with disjoint pixel patterns: second frame hits `staging_reuse == 1`, `staging_alloc == 1`, readback matches frame 2 at every pixel (0 stale bytes from frame 1). |
| Multi-in-flight + reverse retirement | `capacity = 3`: acquire A, B, C (same size, 3 distinct patterns), draw onto 3 distinct targets/commands (`cmdA`, `cmdB`, `cmdC`). Submit/wait/poll B first; acquire D (pattern 4, verifies `staging_reuse == 1` reusing B's entry); then submit/wait/readback A, C, D. A, C, D must each match their original patterns with 0 mismatches. |
| Alternating sizes & LRU eviction | `capacity = 2`: cycle 2 sizes (0 evictions, steady hits), then 3 sizes (`staging_evict > 0`, `staging_high_water_entries == 2`, exact pixels). `capacity = 1`: alternate `1920×1080` and `1280×720` (`staging_high_water_entries == 1`, exact pixels). |
| Padded rows & exact span (Linear) vs poisoned `pitch*h` (Tiled) | **Linear (`copy_rows`)**: real `CVPixelBufferCreateWithBytes` at `1×1`, `3×2`, `5×3`, `7×5`, `13×11`, `1920×1080` covering `src_pitch > dst_pitch` (`7744` vs `7680`), `src_pitch < dst_pitch` (`12` vs `16`), and `src_pitch == dst_pitch > row` (`32` vs `20`) backed by **exact-span** allocations (`(h - 1) * src_pitch + 4 * w` bytes, zero trailing bytes after the final row) with `0xAA` poison in non-final row padding. Exact 1:1 readback, scaled bilinear, and all 8 `draw_region` orientations. **Tiled fallback (`force_tiled = true`, `replaceRegion`)**: standard `src_pitch * h` backing (matching `source_test.odin:149`, because Metal `replaceRegion` may read full `bytesPerRow` on the last row) with `0xAA` poison in every row's padding `[4*w, src_pitch)`, verifying exact readbacks and zero `0xAA` bleed. |
| Oversize & idle byte cap | Acquire/retire frames hitting `64 MiB` idle cap (two `3840×2160` + `4096×4096` multi-victim LRU eviction) and oversize `5120×4096` (`80 MiB`) immediate release; verify `idle_bytes <= COPY_IDLE_MAX_BYTES`, `staging_evict` / `staging_release` counts, and exact pixels. |
| Safe tiled fallback | Set `faults.force_tiled = true`: verify `staging_tiled_uploads > 0`, `staging_linear_uploads == 0`, tiled reuse works (`staging_reuse > 0`), exact pixel readbacks, balanced counters. |
| Fault injection (cold, post-evict & warm) | Cold miss faults: `texture`, `staging_view` (buffer allocated then view fails → buffer released, `.Allocation`), `tex_device` (`.Device`), `lock`, `base`, `unlock` (`.Access`) → zero newly retained physical entries, generation unconsumed, balanced physical + logical counters (also tested immediately after Step 4 `evict_for_miss`, confirming `I6` holds across miss-evict + rollback). Warm hit faults: `lock`/`base`/`unlock` → `.Access`, `Idle` entry preserved and reusable; `tex_device` → `.Device`, untrusted cached entry physically released, subsequent acquire reallocates cleanly. |
| Exhaustion, discard, destroy & reinit | Pool `Full` and generation `Exhausted` leave staging untouched. Ready `cancel` and Bound `NotEnqueued` discard+`cancel` park entry `Idle` for reuse; submitted Bound `cancel` returns `.Phase` keeping entry `In_Use`. `destroy` while live returns `.Busy` preserving staging; `destroy` when vacant releases all `Idle` entries (`staging_alloc == staging_release`, `staging_bytes_allocated == staging_bytes_released`, `gt.memory` drops). Same-address `init` gets fresh epoch, rejects old tickets as `.Owner`, starts with 0 staging entries. |
| Non-caching by raw pointer | Mutate caller backing bytes after retirement (same `CVPixelBuffer` address / reused address) → next acquire always uploads fresh bytes, never serves stale pixels. |
| Direct preservation | Real IOSurface Direct has 0 locks, 0 uploads, 0 staging alloc/reuse/evict; non-IOSurface under `.Direct_Only` returns `.Not_Shareable` with 0 staging activity; target aliasing check rejects any target sharing `lease.staging_buf` rootResource. |

### 6.2 Exact Mutation Controls (Pristine → Mutated → Restored)

All existing parent `pixel_buffer/pool.odin` mutation anchors (`CFRelease(lease.input)\n\t\tbump(&totals.input_released)` in `retire_slot` for `pixel_buffer/check.py` and `NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)` in `encode_draw` for `pixel_buffer/region/check_native.py`) must remain unmodified and unique.

Every new optimization mutation executes in a fresh private source copy under `.raven` with recorded SHA-256 digests, running (1) pristine passing control, (2) single unique-anchor mutation requiring clean compilation (for runtime/vector/replay mutants) and the **exact predicted failing diagnostic**, and (3) restored passing control matching the pristine digest and result:

1. **Lean proof mutant** (`Staging.lean`): drop `+ align - 1` in aligned pitch calculation → `.raven/raven lean prove` exits 1 with a Lean error whose reported `Staging.lean:<line>:<col>` falls strictly within the line span of `theorem plan_linear_bounds` (captured dynamically from the pristine file). *(This is an extra proof discriminator and never substitutes for the clean `lean` stage proof and pinned `#print axioms` audit.)*
2. **Vector oracle mutant** (`decisions/staging.odin`): weaken contiguous check to `src_pitch == dst_pitch` (omitting `dst_pitch == row`) → vector comparator reports exact first diverging padded row (`contiguous: false → true`).
3. **Quint/replay lifetime mutant** (`decisions/staging.odin`): allow `staging_prepare` `.Hit` on `.In_Use` entries → `optimization/replay` on `multiInFlightReverseRetireTest` exits 1 at the exact acquisition step with `STATE_MISMATCH`.
4. **Native stale-pixel mutant** (`pool.odin` `copy_rows`): skip copy on reused linear entry → `optimization/consumer` `reused_changed_pixels` exits 1 with exact `MISMATCH` at `(0, 0)` reporting previous frame's byte.
5. **Native padded-row stride mutant** (`pool.odin` `copy_rows`): replace per-row destination offset `y * dst_pitch` with `y * row` (unique anchor in `copy_rows`) → `optimization/consumer` padded-row case (`7×5` with `dst_pitch = 32, row = 28`) exits 1 with exact `MISMATCH` on row `y = 1`.
6. **Native teardown leak mutant** (`pool.odin` `destroy`): skip `release_staging_mask(n, close_fx.release_mask)` → `optimization/consumer` teardown accounting exits 1 with exact `staging_alloc > staging_release` imbalance.
7. **Verdict-parser negative unit tests** (`optimization/test_*.py`): verify parsers reject surviving mutants, broken pristine controls, wrong failing line-span/step/field/pixel, compile errors, timeouts, missing/empty/duplicate stage logs, invalid nested region manifests, noisy/inconclusive benchmark failures, and non-atomic manifests.

### 6.3 Controlled Benchmark Plan (`test_benchmark_optimization` & `check_benchmark.py`)

- **Two separate `-o:speed` executables (`MTL_DEBUG_LAYER=0`)**:
  1. **Timing build**: `-define:PIXEL_BUFFER_COUNTERS=false -define:ODIN_TEST_TRACK_MEMORY=false -define:PIXEL_BUFFER_OPT_BENCH=true -vet-packages:<local-packages>`. No tracking, no counters, no validation. Uses the `OPT_BENCH` hook injected by `benchmark_test.odin` to capture raw per-frame `alloc_ns` and `upload_ns`.
  2. **Accounting build**: `-define:PIXEL_BUFFER_COUNTERS=true -define:ODIN_TEST_TRACK_MEMORY=true -define:PIXEL_BUFFER_OPT_BENCH=true -vet -strict-style -warnings-as-errors`. Measures cold allocation, steady-state reuse, high-water entries/bytes, `gt.memory` device bytes (`before`, `cold`, `steady`, `high_water`, `after_destroy`), teardown balance, and zero Odin heap/temp allocations/resizes during the hot loop.
- **Isolated matched per-arm `Pool`s and four lifecycle capture windows**:
  - Parity verification (0 mismatched pixels on every arm) runs first on a separate scratch `Pool` that is destroyed before any timed arm starts.
  - Every timed arm then initializes its own brand-new isolated `Pool` identically (`capacity = 2` for depth-1 arms, `capacity = 4` for depth-3 arms) against the same renderer, matched source bytes, format, shader, target(s), and completion discipline. No arm shares a `Pool` with another arm.
  - **Window 1 — Cold allocation (`frames 0 ..< depth`)**: captured immediately after each arm's fresh `init` before remaining warmup frames run; logs raw `phase=cold` timings and accounting (`staging_alloc == depth`, `staging_reuse == 0`, `gt.memory` delta for candidate Copy arms; `staging_alloc == 0` for Direct and `no_staging_reuse` baseline arms).
  - **Window 2 — Steady state (`5 paired rounds × 120 frames = 600 frames/arm` after `12` warmup frames)**: arms in each pair alternate execution order across rounds (even rounds: baseline then candidate; odd rounds: candidate then baseline); logs raw `phase=steady` per-frame `acquire_ns`, `alloc_ns`, `upload_ns`, `encode_ns`, `gpu_ns` (when valid), `total_ns`, plus per-round and pooled median, p95, and IQR/median dispersion. Accounting build asserts `staging_alloc == 0`, `staging_release == 0`, `staging_reuse == 120`, `staging_evict == 0`, `heap == 0`, `temp == 0`, `resizes == 0` per candidate steady round.
  - **Window 3 — High water**: logs `staging_high_water_entries`, `staging_high_water_bytes`, and `gt.memory` peak (`staging_high_water_entries <= capacity`, `idle_bytes <= COPY_IDLE_MAX_BYTES`).
  - **Window 4 — Teardown**: logs `destroy(&pool)` `teardown_ns`, post-`destroy` `gt.memory`, and exact balance (`staging_alloc == staging_release`, `staging_bytes_allocated == staging_bytes_released`, `upload_made == upload_released`, `input_retained == input_released`, `command_retained == command_released`, `0` Odin leaks / `0` bad frees).
- **Required paired arms** (parity check with 0 mismatched pixels on every arm before timing):
  1. `direct_baseline_1080p` vs `direct_candidate_1080p`: real IOSurface (`1920×1080`, pitch `7680`, depth 1, `.Direct_Only`, `no_staging_reuse = true` vs `false`) — paired Direct non-regression check.
  2. `forced_copy_baseline_1080p` vs `forced_copy_tiled_reuse_1080p` vs `forced_copy_candidate_1080p`: forced Copy on the same IOSurface (`1920×1080`, pitch `7680`, depth 1).
  3. `nonsurface_tight_baseline_1080p` vs `nonsurface_tight_candidate_1080p`: real `CVPixelBufferCreateWithBytes` (`1920×1080`, pitch `7680`, depth 1).
  4. `nonsurface_padded_baseline_1080p` vs `nonsurface_padded_candidate_1080p`: real `CVPixelBufferCreateWithBytes` (`1920×1080`, pitch `7744`, depth 1).
  5. `nonsurface_tight_baseline_1024` vs `nonsurface_tight_candidate_1024`: real `CVPixelBufferCreateWithBytes` (`1024×1024`, pitch `4096`, depth 1).
  6. `depth3_baseline_1080p` vs `depth3_candidate_1080p`: real non-IOSurface `1920×1080` at **in-flight depth 3** (`capacity = 4`, 3 commands simultaneously in flight before FIFO/reverse retirement).
  7. `load_baseline_1080p` vs `load_candidate_1080p`: real non-IOSurface `1920×1080` (depth 1) under **deterministic concurrent background CPU load**.
- **Deterministic concurrent background CPU load harness** (in `#+test` `benchmark_test.odin` only, using `core:thread` + `core:sync/atomic`):
  - Spawns `K = min(4, max(2, os.processor_core_count() / 2))` worker threads (`load_threads=K` logged alongside host `sysctl vm.loadavg`).
  - Each worker executes a pure stack-local integer xorshift64/FNV mix loop over `[64]u64` (zero heap allocations, zero IO, zero locks, zero Metal calls), polling an atomic `stop` flag every 4096 iterations and writing its checksum to an atomic sink.
  - Stopped atomically, joined via `thread.join`, and destroyed via `thread.destroy` before teardown checks (zero thread or memory leaks).
- **Pass gates and explicit noisy/inconclusive reporting (never lower a gate)**:
  - **Copy import speedup**: Candidate Copy median `import_ns` strictly less than Baseline Copy in **5/5 paired rounds** with pooled median ratio `≤ 0.50` (≥50% reduction) for forced Copy 1080p and real non-IOSurface 1080p (tight & padded), and strict improvement in **5/5 paired rounds** for 1024×1024, depth 3, and concurrent CPU load.
  - **Copy total speedup**: Candidate Copy median `total_ns` strictly less than Baseline Copy in **5/5 paired rounds** with pooled median ratio `≤ 0.70` (≥30% reduction) at 1080p depth 1, and strict improvement in **5/5 paired rounds** at depth 3.
  - **Direct non-regression**: `direct_candidate_1080p` pooled median `import_ns <= max(baseline_med * 1.15, baseline_med + 10_000 ns)` and pooled median `total_ns <= max(baseline_med * 1.10, baseline_med + 100_000 ns)`; `direct_candidate_1080p` median `import_ns` remains strictly less than `forced_copy_candidate_1080p` in 5/5 rounds; accounting build proves `0` locks/uploads/staging activity on Direct.
  - **Accounting**: `0` steady-state physical allocations on candidate arms, `staging_high_water_entries <= capacity`, `idle_bytes <= COPY_IDLE_MAX_BYTES`, `0` transient Odin allocations/resizes, and exact teardown balance.
  - **Noisy / inconclusive handling**: Every arm logs per-round and pooled IQR/median dispersion and host load average. If any gate fails, `check_benchmark.py` always exits non-zero; when dispersion (`IQR / median > 0.50`) or high host load indicates contention, it additionally emits `VERDICT=INCONCLUSIVE_NOISY` with the exact arm and dispersion metrics rather than masking or waiving the failure.

---

## 7. Fail-Closed Verification Orchestration (`pixel_buffer/optimization/check.py`)

The verification command builds Raven (`mise run build:raven`), runs `mise exec -- python -B pixel_buffer/optimization/check.py`, and then runs `mise run verify:pixel-buffer`:

1. Validate `RIELA_VIDEO_EVIDENCE` is an existing, empty, non-symlink absolute directory under `<ROOT>/.raven`.
2. Resolve `root=$(python3 -B scripts/odin_paths.py)` before any environment override; create private `mktemp -d "$root/run.XXXXXXXX"` for `TMPDIR`/`TMP`/`TEMP` and remove only that run directory on exit.
3. Record tool versions (`odin`, `lean`, `quint`, `sdk`, `os`, `host-model`, `submodules`), seeds, command `argv`, `cwd`, duration, exit code, and SHA-256 source hashes before and after execution (failing if any source changed).
4. Execute all 10 required stages in foreground with bounded timeouts, writing 10 distinct, nonempty, non-symlink, unique-inode relative log files under `RIELA_VIDEO_EVIDENCE`:
   - **`lean`**: Lean 4 version check, unsafe-construct scan, `.raven/raven lean prove pixel_buffer/optimization/Staging.lean`, `lean -DwarningAsError=true`, and explicit `#print axioms` audit over all 10 named theorems.
   - **`vectors`**: Keyed `P` and `S` (`capacity ∈ {0, 1, 2, 3}`, all ops + out-of-domain no-ops) comparison of `lean --run`, Odin `debug`, Odin `speed`, and Python big-integer oracle.
   - **`quint`**: `.raven/raven quint check`, 8 directed witnesses via `quint test --backend rust`, and seeds `41`/`73` (100 traces × 60 steps each) via `quint run --backend rust` using relative `--out-itf` templates from trace `cwd`, plus strict JSON/ITF and edge-coverage audits.
   - **`replay`**: Strict ITF replay (`debug` and `speed`) of all directed and random traces, plus all 5 strict-decoder/falsification negative controls and `.raven/raven quint shrink` verification.
   - **`debug`**: Static scan + `odin test` (`pixel_buffer/decisions` and `pixel_buffer`, including `staging_test.odin` and `optimization_test.odin`) in `-debug` with `-vet -strict-style -warnings-as-errors`, `MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, zero diagnostics/leaks/bad frees.
   - **`speed`**: Same `odin test` suites in `-o:speed` with `-vet -strict-style -warnings-as-errors`, `MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, zero diagnostics/leaks/bad frees.
   - **`deps`**: All parent + `optimization/` dependency closures (`deps.py`), `otool -L` allowlist checks, caller native-import audit, positive + negative visibility probes on all top-level `@(private)` declarations, and **telemetry-off builds** (`-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors`) of `pixel_buffer`, `pixel_buffer/probe` (built & executed under `MTL_DEBUG_LAYER=1`), `pixel_buffer/consumer`, and `pixel_buffer/optimization/consumer`.
   - **`native`**: Build and run `pixel_buffer/optimization/consumer` in `debug` and `speed` (`MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`), **and** invoke nested `mise exec -- python -B pixel_buffer/region/check.py` with fresh empty `RIELA_VIDEO_EVIDENCE=<evidence>/region-evidence`, validating exit `0`, `manifest.json` (`complete == true`, `failures == []`, `skipped == []`), and all 10 of its stage logs (relative, inside `region-evidence`, regular non-symlink files, `st_size > 0`, 10 unique inodes), recording the nested command, output, evidence path, and manifest validation summary directly in `native.log`.
   - **`mutations`**: Verdict-parser negative unit tests (`test_*.py`) plus all 6 exact mutation controls (Pristine → Mutated → Restored with SHA-256 digests).
   - **`benchmark`**: Timing (`COUNTERS=false`, `TRACK_MEMORY=false`, `OPT_BENCH=true`) and accounting (`COUNTERS=true`, `TRACK_MEMORY=true`, `OPT_BENCH=true`) builds of `test_benchmark_optimization`, validating all paired arms, four lifecycle windows, concurrent load harness, quantitative gates, and noisy/inconclusive diagnostics.
5. Only after every stage, self-test, telemetry-off check, and nested `region/check.py` manifest validation passes, write `manifest.partial` and atomically `replace` to `manifest.json` with:
   ```json
   {"complete": true, "failures": [], "skipped": [], "stages": {"lean": "...", "vectors": "...", "quint": "...", "replay": "...", "debug": "...", "speed": "...", "deps": "...", "native": "...", "mutations": "...", "benchmark": "..."}}
   ```
