# Measuring Copy Acquisition Stalls — Final Review

## Verdict

**APPROVED (`approved: true`)**

Independently inspected the full working-tree diff (`pixel_buffer/api.odin`, `pixel_buffer/pool.odin`, `pixel_buffer/pass/benchmark/main.odin`, `pixel_buffer/pass/benchmark/source.odin`), all untracked files (`pixel_buffer/pass/benchmark/stalls.odin`, `pixel_buffer/pass/stalls/{audit.py,check.py,implementation.md,test_audit.py,tests.md}`), the committed contract artifacts (`pixel_buffer/pass/stalls/{design.md,Timing.lean,design-review.md}`), the fresh verification log (`.raven/copy-stalls-verify.log`), and the raw evidence directory (`.raven/copy-stalls.gnzu6syn`).

No blocking defects or omissions were found. Only `pixel_buffer/pass/stalls/review.md` was written during this review.

---

## Scope & Boundary Audit

- **Allowed files only:** Working-tree modifications are strictly limited to narrowly guarded benchmark probes in `pixel_buffer/api.odin` and `pixel_buffer/pool.odin`, opt-in driver integration in `pixel_buffer/pass/benchmark/{main.odin,source.odin,stalls.odin}`, and the auditor/runner/tests/notes under `pixel_buffer/pass/stalls/`.
- **Untouched shipping & workflow surfaces:** Confirmed zero diff since `adb6cf7` in `pixel_buffer/decisions/`, `pixel_buffer/cv.odin`, `pixel_buffer/draw.odin`, `pixel_buffer/pass/benchmark/{run.sh,report.py,test_report.py}`, `pixel_buffer/pass/boundaries.py`, and `pixel_buffer/optimization/`. Contract files (`design.md`, `Timing.lean`) match `.raven/copy-stalls-contract.json` SHA-256 digests verbatim.
- **Zero local absolute path leaks:** Verified zero local home or volume absolute paths in all modified/untracked repo files and in `manifest.json`, `report.json`, `summary.md`, `controls/summary.json`, and `controls/regression-summary.json`.

---

## Fresh Verify Log & Raw Evidence Integrity

- **Workflow gate log (`.raven/copy-stalls-verify.log`, `passed: true`):**
  - `.raven/raven lean prove pixel_buffer/pass/stalls/Timing.lean`: exited `0` (`axiom audit ok: pixel_buffer/pass/stalls/Timing.lean (77 declarations, 35 theorems, only propext/Classical.choice/Quot.sound)`).
  - `.raven/raven quint check pixel_buffer/optimization/staging.qnt`: exited `0`.
  - `sh pixel_buffer/pass/benchmark/run.sh`: exited `0` (`benchmark streams audited and mutation controls passed`).
  - `python -B pixel_buffer/pass/stalls/check.py <evidence>`: exited `0`, stdout exactly `COPY_STALLS_OK` on its own line.
- **Evidence directory (`.raven/copy-stalls.gnzu6syn`):**
  - Independently re-hashed all 7 `artifact_digests` (`bin/*`, `streams/*`, `report.json`, `summary.md`) and all 18 `source_digests` in `manifest.json`; every digest matches disk and working tree byte-for-byte.
  - Independently parsed and verified all 440 rows in `streams/probe-off.tsv` and all 440 rows in `streams/probe-on.tsv` (monotonic outer stamps across both scenes, nonoverlapping positive GPU intervals, strict `Copy.Ordered` containment and 5-gap residual identity, `hit`/`linear_rows`/`7700`/`7680`/`8294400` consistency on all 220 warmup+measured Copy-1 rows, explicit `-` absent markers on Direct-1 and probe-off rows).
  - Independently recomputed `verify_saved_report`, p50/p95/max selections by `(total_ns, frame_id)` and `(acquisition_ns, frame_id)`, and cross-checked `summary.md` against `report.json`; exact match.
  - Confirmed zero bytes on `logs/probe-off.stderr.log` and `logs/probe-on.stderr.log`, clean `AGXG16GDevice` / `AGXG16GFamilyCommandBuffer` classes, and stripped validation environment variables.

---

## Real Probe Boundaries & Monotonic Accounting

- **Outer and inner boundaries:** `stalls.odin` reuses `main.odin`'s `frame()`, `stamp()`, and `time.tick_now()` epoch and binds `stamp` into `pb.stall_probe_bind_clock(stamp)` for the run. Inside `pixel_buffer/pool.odin:import_copy`, the four inner half-open spans match `design.md` and `Timing.lean`:
  - **Resource:** Starts at the existing `alloc_t0` boundary after `staging_prepare` (covering `.Hit` lookup or `.Alloc_Evict`/`.Alloc_Empty` allocation) and ends immediately before `opt_bench_record(&opt_bench.alloc_ns, alloc_t0)`.
  - **Lock:** Immediately wraps `CVPixelBufferLockBaseAddress(input, CV_LOCK_READ_ONLY)`.
  - **Upload:** Starts at the existing `upload_t0` boundary around `copy_rows` (`.Linear`) or `replaceRegion_mipmapLevel_withBytes_bytesPerRow` (`.Tiled`) and ends immediately before `opt_bench_record(&opt_bench.upload_ns, upload_t0)`. `copy_rows` records `.Linear_Bulk` only in the `contiguous` (`src_pitch == dst_pitch == 4*w`) branch and `.Linear_Rows` with exact summed row bytes (`8,294,400`) otherwise; `.Tiled` derives `4 * region.size.width * region.size.height` with absent destination stride (`-`).
  - **Unlock:** Immediately wraps `CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)`.
- **Atomic publish & exclusions:** Checks (`check_copy_texture`), `CVPixelBufferGetBaseAddress`, `staging_commit`, and ledger updates remain outside the four spans. Stack locals are published once into `stall_probe.record` immediately before the final `.None` return, preventing partial writes on any rollback/error path. `import_copy_unpooled` marks `unpooled = true`, which `stalls.odin` rejects; `acquire` cannot fail after `import_copy` succeeds because preflight already validated the step.
- **Timing hygiene:** Row storage (`[220]Stall_Row`) is preallocated before timing; pre-warmup rendered equality (8,294,400 BGRA bytes, SHA-256 `6244a28f...d88471` matching within and across builds) frees readbacks before timing; no formatting, I/O, hashing, reporting allocations, or extra waits occur inside timed frames; no new state machine is added.

---

## Disabled Build, Compile-Out & Visibility Controls

- **Compile-time gating:** `STALL_PROBE` (`PIXEL_BUFFER_STALL_PROBE`, default `false`) is `@(private)` in `pixel_buffer/api.odin`, and all probe types, state, and procedures are wrapped in `when STALL_PROBE`. `STALL_DRIVER` (`PIXEL_BUFFER_STALL_DRIVER`, default `false`) in `pixel_buffer/pass/benchmark/stalls.odin` independently gates `stalls_main()` and enforces `#assert(!pb.COUNTERS)` and `#assert(!STALL_OPT_BENCH)`.
- **Verified compile-out and visibility:**
  - `check.py` external `odin check` confirms `'stall_probe_arm' is not declared by 'pb'` in default builds and succeeds with `-define:PIXEL_BUFFER_STALL_PROBE=true`.
  - `nm` confirms positive presence (`_gekko_pixel_buffer::[api.odin]::stall_probe`) in `bin/stalls-probe-on` and zero `stall_probe` symbols in `bin/stalls-probe-off` and `bin/baseline-speed` (and zero `stalls_main` symbols in `baseline-speed`).
  - Independent `otool -tV` disassembly of `_gekko_pixel_buffer::[pool.odin]::copy_rows` confirms zero probe instructions in `stalls-probe-off` versus hoisted byte-count recording in `stalls-probe-on`.
  - Independent compile-time negative checks confirmed `PIXEL_BUFFER_STALL_DRIVER=true` fails to compile when combined with `PIXEL_BUFFER_COUNTERS=true` or `PIXEL_BUFFER_OPT_BENCH=true`.
  - Independent `odin check` confirmed `pixel_buffer` builds cleanly with `PIXEL_BUFFER_OPT_BENCH=true`, `PIXEL_BUFFER_STALL_PROBE=true -define:PIXEL_BUFFER_COUNTERS=false`, and default `PIXEL_BUFFER_COUNTERS=false`.
  - `otool -L` confirms all three binaries link only the exact 8 allowed Apple frameworks/system libraries.

---

## Success & Failure Fixtures

- **Real-binary sandwich controls (`check.py`):** Audited all 43 isolated negative fixtures (schema, run/build nonces, dirty validation env, `MTLDebugDevice`, enabled counters/opt_bench, reordered/parity/duplicate/missing schedule rows, unknown tags, trailing data, missing trailer, `i64` overflow, stale probe tokens, wrong presence on Direct/probe-off/probe-on, pitch/path/payload-byte mismatches, unexpected post-validation allocation, fresh-flag mismatch, outer nonmonotonicity/overlap, reversed/overlapping/escaped spans with plausible residual sums, residual errors, invalid/nonincreasing/overlapping/missing-order GPU intervals, failed within-build and cross-build rendered equality, and forged-rank/swapped-stage/omitted-max report tampering) plus 4 positive edge cases (tied max selecting last frame ID, zero-tick inner spans, unavailable GPU preserving slowest CPU frame, and tiled non-unified plan), followed by byte-for-byte SHA-256 verification and re-audit of original streams and report from disk.
- **Standalone regression & mutant suite (`test_audit.py`):** Independently executed standalone (`REGRESSION_SUMMARY passed=23 failed=0 total=23`, exit `0`), covering unit oracles, field-level stream/report tampering, and 4 seeded `audit.py` source mutants (rank off-by-one, residual check removal, span-overlap check removal, presence check removal).
- **Direct binary & runner negative checks:** Independently verified `bin/stalls-probe-on` exits nonzero when `MTL_DEBUG_LAYER=1` is inherited or CLI args are missing, and `check.py:validate_evidence_dir` rejects relative paths, outside-home paths, non-empty directories, and `..` components.

---

## Resource Lifetime & Existing Gate Verification

- **Driver resource cleanup:** `stalls_main` discards `probe_cmd` via `gt.discard`, frees `device_name` and `rows` via `defer delete`, releases the color target and destroys the fixture (`gt.release_color`, `gt.destroy`), and unbinds the clock (`defer pb.stall_probe_unbind()`). `stalls_scene` disarms the probe via `defer pb.stall_probe_disarm()`, frees readback slices before timing, polls tickets after wait, destroys the pool (`pb.destroy == .Ok`), and verifies producer release count and `0xed` padding preservation (`release(&s.src[0])`).
- **Independent repo gate checks (all exited `0`):**
  - `pixel_buffer/optimization/check_native.py:static_audit()` and all `check_mutations.py` anchors (`STALE_ANCHOR`, `STRIDE_ANCHOR`, `TEARDOWN_ANCHOR`, `PARENT_ANCHORS`): exact count 1, zero forbidden `core:time`/`core:thread` imports.
  - `.agents/skills/odin-package-design/scripts/deps.py` on `pixel_buffer` and `pixel_buffer/pass/benchmark`: exact expected dependency closures.
  - `mise exec -- python3 -B pixel_buffer/pass/boundaries.py`: exited `0` (`Scoped pass closures, linked libraries and private names verified`).
  - `MTL_DEBUG_LAYER=1 mise exec -- odin test pixel_buffer ... -define:ODIN_TEST_TRACK_MEMORY=true`: exited `0` (`Finished 32 tests ... All tests were successful`, `MTLDebugDevice`/`MTLDebugCommandBuffer`, zero leaks).
  - `mise exec -- odin test pixel_buffer/decisions ... -define:ODIN_TEST_TRACK_MEMORY=true`: exited `0` (`Finished 47 tests ... All tests were successful`, zero leaks).
  - `pixel_buffer/optimization/consumer` (`-debug`, `MTL_DEBUG_LAYER=1`): exited `0` (`CONSUMER cases=20 passed=20 failed=0 leaks=0 bad_frees=0`).
  - `.raven/raven lean prove pixel_buffer/pass/stalls/Timing.lean` and `.raven/raven quint check pixel_buffer/optimization/staging.qnt`: both exited `0`.

---

## Interpretation & Statistical Discipline

- **Sound attribution on M4 raw results:** Under load (`loadavg` ~53.8), `Copy-1` `probe_on` validation allocated fresh once (`alloc_empty`) and every subsequent frame (`validation/shared` plus all 220 warmup+measured frames) hit staging reuse (`hit`, `allocated_fresh=false`, `linear_rows`, `src_pitch=7700`, `dst_pitch=7680`, `payload_bytes=8294400`).
  - On acquisition-dominated slow frames (e.g., `shared` max frame `#390`, pair 74 AB: total `89.476 ms`, acquisition `88.497 ms`, wait `0.736 ms`, GPU `0.319 ms`; and `separate` acquisition max frame `#380`, pair 69 BA: total `70.287 ms`, acquisition `56.387 ms`, wait `13.514 ms`, GPU `1.877 ms`), `Resource` lookup was `0.000 ms`, `Lock`/`Unlock` were `0.001–0.008 ms`, `Residual` was `0.028 ms`, and `Upload` (`copy_rows` `linear_rows`) accounted for `88.460 ms` / `56.353 ms`.
  - On other slow frames (e.g., `separate` total max frame `#357`, pair 58 AB: total `147.672 ms`, acquisition `0.773 ms`, `encode` `127.836 ms`, `wait` `19.001 ms`, GPU `0.557 ms`; `separate` p95 frame `#424`, pair 91 BA: total `37.424 ms`, acquisition `0.651 ms`, `wait` `36.600 ms`, GPU `0.557 ms`), acquisition stayed sub-millisecond while host encoding or completion waiting dominated.
- **No statistical misuse:** Whole frames are selected via `Timing.lean`-proved nearest-rank indices without summing percentiles or attaching stages from another rank; paired `shared - separate` deltas are split by `AB`/`BA` order; `probe_off` and `probe_on` are compared only as independent process distributions; GPU intervals remain non-additive and absent when unavailable; uncertainty/confounders (scheduling, page faults, contention, 24 MHz timer quantum, probe perturbation, run order, tail-selection bias) are explicitly documented; no speedup claims or machine speed thresholds are asserted.
