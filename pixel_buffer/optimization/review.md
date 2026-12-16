# Independent Review: `pixel_buffer` Metal Copy-Import Optimization

## Verdict

**APPROVED**

All design, safety, non-regression, formal proof, trace replay, native Metal validation, dependency/visibility, mutation control, and controlled benchmark requirements in `pixel_buffer/optimization/design.md` and `pixel_buffer/optimization/design-review.md` are satisfied and independently verified against fresh, unedited evidence produced by `verify-attempt-3-exec-14`.

---

## 1. Fresh Evidence & Provenance Integrity

- **Workflow execution log**: `.raven/import-optimization-workflow.log`
  1. `mise run build:raven` → exit `0`
  2. `mise exec -- python -B pixel_buffer/optimization/check.py` (`RIELA_VIDEO_EVIDENCE=.raven/import-optimization._9zp2dln`) → exit `0`
  3. `mise run verify:pixel-buffer` (evidence `.raven/pixel-buffer-20261216-173238-72090`) → `PASS`, exit `0` (`375.72s`, 8 stages, 114 commands, 0 unexpected nonzero exits)
- **Optimization manifest**: `.raven/import-optimization._9zp2dln/manifest.json`
  - `complete: true`, `failures: []`, `skipped: []`
  - All 10 required stage keys present (`lean`, `vectors`, `quint`, `replay`, `debug`, `speed`, `deps`, `native`, `mutations`, `benchmark`), each pointing to a distinct, nonempty, relative, non-symlink log with 10/10 unique inodes.
- **Source hash integrity**: `.raven/import-optimization._9zp2dln/sources.json`
  - Independently rehashed all **67/67** tracked files under `pixel_buffer/` on disk; exact SHA-256 match with zero drift since verification.
- **Toolchain & host** (`.raven/import-optimization._9zp2dln/versions.json`):
  - Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, Quint `0.35.0`, macOS `26.5.2`, SDK `26.5`, `Mac16,12` (Apple M4), `vendor/raven` `e0be67a1f7ea2e11f705ddf85b152a8ea9419526`.

---

## 2. Scope, API & Non-Regression Audit

- **Repository diff (`git diff --name-status a42239a..HEAD`)**: 29 files touched; zero modifications to forbidden or protected files:
  - Untouched: `pixel_buffer/decisions/decisions.odin`, `pixel_buffer/decisions/region.odin`, `pixel_buffer/draw.odin`, `pixel_buffer/draw.metal`, `pixel_buffer/cv.odin`, `pixel_buffer/check.py`, `pixel_buffer/Decisions.lean`, `pixel_buffer/lifecycle.qnt`, `pixel_buffer/region/**`, `.riela/**`, `vendor/**`.
- **Public API preservation (`pixel_buffer/api.odin`)**:
  - Public entry points (`init`, `destroy`, `acquire`, `draw`, `draw_region`, `cancel`, `poll`), handle types, status codes, paths, policies, and region/orientation types are unchanged.
  - `Counters` adds only `staging_*` telemetry fields; telemetry-off (`PIXEL_BUFFER_COUNTERS=false`) compiles cleanly across all 4 checked targets and passes runtime probing (`probe-nocnt`: `MTLDebugDevice`, `PROBE ok=true cache_made=0`).
- **Production code audit (`pixel_buffer/decisions/staging.odin`, `pixel_buffer/pool.odin`)**:
  - Pure decision planner `plan_copy_staging` validates bounds (`1..MAX_AXIS`, `src_pitch >= row_bytes`, `src_pitch % 4 == 0`, `src_pitch <= COPY_PITCH_LIMIT`), enforces overflow-safe linear alignment (`align >= 4`, power of two, `<= COPY_PITCH_LIMIT`), sets `contiguous = (src_pitch == row_bytes && dst_pitch == row_bytes)` (preventing padded-tail overreads), and falls back cleanly to `.Tiled`.
  - Pure cache machine (`staging_open`, `staging_prepare`, `staging_evict_for_miss`, `staging_commit`, `staging_abort`, `staging_retire`, `staging_close`, `staging_invariant`) enforces capacity `<= pool.capacity`, MRU hit selection, LRU miss eviction, multi-victim LRU idle-byte budget eviction at exact `COPY_IDLE_MAX_BYTES = 67,108,864` (64 MiB), immediate release for oversize (`> 64 MiB`) entries, and closed emptiness.
  - `pool.odin` couples `staging_*` with the existing lease state machine (`dec.apply`), keeping `acquire` Direct-path isolated, validating `check_copy_texture` (including `buffer` identity and `bufferOffset == 0` for Linear views) and `observe_draw` target aliasing (`source_tex == target_tex` or shared `staging_buf`), copying exact-span rows safely (`copy_rows_into_linear` / `replaceRegion`), rolling back cleanly on cold, post-evict, and warm faults, retiring staging entries only on terminal lease completion (`cancel` or `poll` terminal), and draining all idle entries on `destroy`.
  - Internal test/benchmark controls (`faults.force_tiled`, `faults.no_staging_reuse`, `faults.staging_view`, `benchmark_hook`) remain `@(private)` and isolated from public API.
- **Unmodified regression suites**:
  - Parent `mise run verify:pixel-buffer` (`.raven/pixel-buffer-20261216-173238-72090/check.log`): `PASS`, exit `0`, all parent proofs, vectors, Quint/replay, native consumer, visibility/deps, and mutation controls green; parent `bench-speed.log` reflects the speedup (`1080p` Copy import `503.8 µs`, total `1448.2 µs`; `1024×1024` Copy import `205.3 µs`, total `882.4 µs`).
  - Nested `pixel_buffer/region/check.py` (`.raven/import-optimization._9zp2dln/region-evidence/manifest.json`): `complete: true`, `failures: []`, `skipped: []`, 10/10 unique stage logs, `REGION cases=204 draws=416 direct=312 copy=108 leaks=0 bad_frees=0`, region GPU mutations caught, and region `clipped_copy` 1080p import improved to `591.3–668.0 µs` (`total 1583.1–1718.4 µs`).

---

## 3. Formal Proof, Differential Vectors, Quint & Replay Audit

- **Lean 4 proof (`.raven/import-optimization._9zp2dln/vectors/lean.log`)**:
  - `.raven/raven lean prove pixel_buffer/optimization/Staging.lean` exited `0`: `1016 declarations, 660 theorems`.
  - `lean -DwarningAsError=true -o Staging.olean` exited `0`.
  - `#print axioms` audit over all 10 named theorems under `Gekko.PixelBuffer.Optimization` confirmed only standard Lean axioms (`propext`, `Classical.choice`, `Quot.sound`), with no `sorry`, custom axioms, or vacuous hypotheses.
- **Differential vectors (`.raven/import-optimization._9zp2dln/vectors/vectors.log`)**:
  - `seed=20261216`, `total=7493` (`P=6336` planning vectors + `S=1157` staging vectors).
  - Exact 4-way equality across `lean --run`, `vectors-debug`, `vectors-speed`, and the independent Python oracle.
  - All 5 malformed decoder negative controls exited `3` on both debug and speed binaries.
- **Quint model & Odin replay (`.raven/import-optimization._9zp2dln/traces/quint.log`, `traces/replay.log`)**:
  - `staging.qnt` models exact `COPY_IDLE_MAX_BYTES = 67,108,864`, 6-geometry palette `G0..G5`, coupled pool/staging transitions, I1–I6, and a full-lifetime content-corruption oracle across `Ready`, `Bound`, and `In_Flight`.
  - `.raven/raven quint check` exited `0`; 8 directed witnesses (`90` steps total via `quint test --backend rust --seed 41`) and 200 random traces (`seeds 41, 73`, 100 traces × 60 steps = `12,000` steps, `Checked invariants: safe`, `[ok] No violation found`).
  - Both `replay-debug` and `replay-speed` replayed all 8 directed and 200 random traces with exact state/effect/mask/frame-id/ledger agreement, `leaks=0 bad_frees=0`, and **all 20/20 required lifecycle edges covered** with nonzero counts in both directed and random runs.
  - All 5 strict-decoder/falsification controls rejected on both binaries, and `.raven/raven quint shrink` shrunk the seeded fault to 6 states pinning exact `st.idle_bytes` `STATE_MISMATCH`.

---

## 4. Package Tests, Dependencies, Native Metal Validation & Mutation Controls

- **Odin test suites (`packages/debug.log`, `packages/speed.log`)**:
  - `pixel_buffer/decisions`: `25/25 PASS` (debug & speed, `ODIN_TEST_TRACK_MEMORY=true`, 0 leaks/bad frees).
  - `pixel_buffer`: `28/28 PASS` (debug & speed, `MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, `MTLDebugDevice`/`MTLDebugCommandBuffer`, 0 leaks/bad frees).
- **Dependencies, linking, visibility, telemetry-off (`deps/deps.log`)**:
  - 9 exact `deps.py` package closures verified (`decisions`, `vectors`, `replay` remain headless).
  - `otool -L` confirmed headless binaries link `libSystem.B.dylib` only and native binaries stay within the 8-library macOS allowlist.
  - Positive visibility probe passed; all 30 negative `@(private)` probes rejected naming each private symbol.
  - All 4 `PIXEL_BUFFER_COUNTERS=false` builds and `probe-nocnt` passed.
- **Native Metal consumer (`native/native.log`)**:
  - `optimization/consumer` debug & speed: `20/20 PASS`, `leaks=0 bad_frees=0`, `MTL_DEBUG_LAYER=1` (`MTLDebugDevice`/`MTLDebugCommandBuffer`).
  - Covers warm reuse with changed pixels, multi-in-flight reverse retirement (`A/B/C/D`), alternating sizes & LRU eviction at cap 2 and cap 1, padded exact-span linear copies (`1×1` through `1920×1080 pitch=7744`), scaled bilinear readback, all 8 `draw_region` orientations, 64 MiB multi-victim eviction + 80 MiB oversize immediate release, non-pointer caching, discard/cancel reuse, Direct preservation, Full/Busy, teardown balance with observed Metal device memory drop (`67,846,144`/`68,321,280` B → `737,280`/`1,212,416` B), and same-address reinit.
- **Mutation controls (`mutations.log`)**:
  - `unittest discover` on `pixel_buffer/optimization/test_*.py`: `30/30 OK`.
  - Parent mutation anchor uniqueness confirmed (`count == 1`).
  - All 6 Pristine → Mutated → Restored controls passed with exact SHA-256 restoration and predicted diagnostics:
    1. `m1-lean-align` (Lean proof failure)
    2. `m2-vector-contiguous` (differential vector mismatch)
    3. `m3-replay-in-use-hit` (Quint replay invariant/state mismatch)
    4. `m4-native-stale-pixels` (native consumer readback mismatch)
    5. `m5-native-padded-stride` (native consumer padded readback mismatch)
    6. `m6-native-teardown-leak` (native consumer teardown accounting mismatch)

---

## 5. Controlled Benchmark & Accounting Audit

Evidence: `.raven/import-optimization._9zp2dln/benchmark/benchmark.log` (Apple M4, `Mac16,12`, macOS `26.5.2`, SDK `26.5`, `-o:speed`, `MTL_DEBUG_LAYER=0`, 5 alternating rounds × 120 measured frames = 600 frames/arm after 12 warmups).

### Timing Run (`PIXEL_BUFFER_COUNTERS=false`, `ODIN_TEST_TRACK_MEMORY=false`) — `VERDICT=PASS`

All 15 arms passed pixel parity (`OPT_PARITY ok=true`) and emitted 0 `OPT_AUDIT` lines (telemetry completely disabled).

| Group | Baseline Import (µs) | Candidate Import (µs) | Import Ratio | Baseline Total (µs) | Candidate Total (µs) | Total Ratio | Wins |
|---|---:|---:|---:|---:|---:|---:|---:|
| `direct_1080p` | 22.25 | 23.17 | 1.041× (+0.92 µs ≤ +10 µs) | 937.88 | 944.79 | 1.007× (+6.91 µs ≤ +100 µs) | Direct < Copy 5/5 |
| `forced_copy_1080p` | 2093.2 | 578.0 | **0.2762×** (-72.4%) | 3389.0 | 1623.2 | **0.4790×** (-52.1%) | 5/5 |
| `forced_copy_tiled_reuse_1080p` (ablation) | 2093.2 | 1320.1 | 0.6307× (-36.9%) | 3389.0 | 2493.5 | 0.7358× (-26.4%) | — |
| `nonsurface_tight_1080p` | 2102.3 | 525.5 | **0.2500×** (-75.0%) | 3405.8 | 1575.6 | **0.4626×** (-53.7%) | 5/5 |
| `nonsurface_padded_1080p` (`pitch=7744`) | 2103.8 | 542.2 | **0.2577×** (-74.2%) | 3385.3 | 1599.2 | **0.4724×** (-52.8%) | 5/5 |
| `nonsurface_tight_1024` | 1235.1 | 246.6 | **0.1997×** (-80.0%) | 2220.4 | 1015.8 | **0.4575×** (-54.3%) | 5/5 |
| `depth3_1080p` (`cap=4`, depth 3) | 2392.0 | 846.6 | **0.3539×** (-64.6%) | 11316.8 | 3292.7 | **0.2910×** (-70.9%) | 5/5 |
| `load_1080p` (4 CPU workers) | 2015.7 | 511.2 | **0.2536×** (-74.6%) | 3218.7 | 1526.7 | **0.4743×** (-52.6%) | 5/5 |

- Every Copy group easily beats the design gates (`import_ratio <= 0.50`, `total_ratio <= 0.75`, `5/5` round wins).
- The `forced_copy_tiled_reuse_1080p` ablation (`1320.1 µs` vs baseline `2093.2 µs` vs linear candidate `578.0 µs`) confirms both mechanisms contribute materially: staging reuse removes per-frame texture allocation/teardown, and shared linear-buffer staging removes `replaceRegion` tile swizzling.
- Direct path has no regression (`+0.92 µs` import, `+6.91 µs` total) and remains decisively faster than Copy (`5/5` rounds).

### Accounting Run (`PIXEL_BUFFER_COUNTERS=true`, `ODIN_TEST_TRACK_MEMORY=true`)

- All 15 arms passed `OPT_PARITY ok=true`.
- All 75/75 steady-state round audits (`OPT_AUDIT`) reported `heap=0 temp=0 resizes=0`.
- All 15/15 teardowns (`OPT_TEARDOWN`) balanced `staging_alloc == staging_release`, `staging_bytes_alloc == staging_bytes_rel`, `upload_made == upload_rel`, `input_ret == input_rel`, and `cmd_ret == cmd_rel`.
- High-water bounds held on every arm: `staging_hw_entries == 0/2` for Direct and baselines, `1/2` (`8,294,400` B) for depth-1 1080p Copy candidates, `1/2` (`4,194,304` B) for 1024×1024 Copy candidate, and `3/4` (`24,883,200` B) for `depth3_candidate_1080p`, all `<= 67,108,864` B.

### Non-Blocking Audit Observations

- Host `vm.loadavg` was elevated during the verification run (`62.06` → `71.60` → `71.82`), widening upper-tail p95 dispersion (notably `depth3_baseline_1080p` p95 `22.55 ms` vs candidate `4.28 ms`). Alternating round ordering and large effect sizes kept every arm's median, p95, and round-by-round wins decisive in both timing and accounting runs, corroborated by the parent `verify:pixel-buffer` and nested `region` benchmarks.
- `pixel_buffer/optimization/tests.md` records an earlier chronological `unittest` run (`28 tests`) before the post-fix expansion to `30 tests` (explicitly recorded later in `tests.md` and matching `mutations.log` `30/30 OK`). No missing checks exist.
