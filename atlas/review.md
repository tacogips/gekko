# Atlas GPU Backend Implementation, Test, and Proof Review

## Verdict

**APPROVED (`approved: true`)**

The latest verification run (`.raven/atlas-check.log`, evidence `.raven/atlas.4xh_upcg/`, 104 commands, exit 0) completed cleanly at `2026-12-15 21:15:32`, strictly newer than every source, proof, model, and test file under `atlas/`. All five previous blocking findings (**B1–B5**) are fully resolved with current passing evidence, zero Odin memory leaks, zero Metal API validation errors, clean Lean axiom/definition audits, full Quint directed and random ITF replay in both optimization modes, external consumer and `atlas/interleave` Private-target blit readback, and 18/18 baseline-then-mutant controls.

---

## Resolution of Previous Blockers (B1–B5)

| Blocker | Resolution Verified | Evidence |
| --- | --- | --- |
| **B1** (`preflight` negative slice lengths) | `atlas/atlas.odin:538` rejects `len(textures) < 0`, `len(draws) < 0`, and positive-length nil-data headers with `.Bad_Input`. `malformed_slice_headers` (`atlas/review_test.odin:94–154`) tests all 7 malformed `preflight` slice headers plus malformed `upload` `src` headers via `runtime.Raw_Slice`, asserting `.Bad_Input`, zero `Prepared`, zero captured events, and usable subsequent pass. | `043-unit-none.log`, `054-unit-speed.log` (35/35 tests pass). |
| **B2** (`Atlas.lean` batch/run/cache/stats & upload endpoint theorems) | `atlas/Atlas.lean` proves `upload_endpoint_iff` (full `↔` mathematical sum bounds), `upload_intermediates_fit` (64-bit intermediate representability), `split_noprem` (no premature split), `runs_expand`/`runs_pos`/`runs_adjDistinct`/`runs_total`/`runs_replicate`, `emitRuns_kinds`/`emitRuns_draws`/`emitRuns_idx`, `emitChunk_facts`, `uniform_shortcut_equiv`, `planChunks_facts`, `plan_nil`, `plan_facts` (including `selFold 0 0 (plan ds) = seqN 0 ds.length`, binding cache exactness, and conditional restore), and `plan_stats`/`plan_nil_stats` (all 10 counters). | `030-lean-prove.log`: `497 declarations, 291 theorems, only propext/Classical.choice/Quot.sound`, zero warnings, zero `sorry`; `031-lean-olean.log`: `definition audit ok`; `032-lean-driver.log`: exit 0. |
| **B3** (`atlas/interleave` & viewport+scissor callback restoration) | `atlas/interleave/main.odin` imports only public APIs of `atlas`, `gpu`, `metal`, `paths`, `text` (no `window`/`ui`/`bridge`), validates with `text.validate_pass_descriptor`, `paths.validate_draws`, `text.validate_draws`, and `atlas.preflight`, renders `quad–atlas–path–text–atlas–quad` on one encoder against an exact pixel model and stats via Private-target blit readback, and tests a callback mutating both viewport and scissor with `gpu.restore_full` plus a negative control omitting restoration. | `010`–`012`, `017`–`020`: builds, `otool -L` (no AppKit/CoreText), `deps.py atlas/interleave` = `{atlas, atlas/interleave, gpu, metal, paths, text}`, `INTERLEAVE ok=1 outstanding=0 code=0` in both modes. |
| **B4** (Blit readback, rect upload/partial replace, preflight variants, precedence & `.Record` checks, 1x/2x translucent parity, device reporting) | (1) `rig_test.odin`, `consumer/main.odin`, `interleave/main.odin`, and `review_test.odin` all use Private render targets and test-owned `MTLBlitCommandEncoder` readback (zero `getBytes` calls remain). (2) `rv_rect_subrect_upload_blit` (40×24) and `rv_partial_replace_after_completion` test rectangular padded/edge/one-row uploads and partial replacement after GPU completion. (3) `preflight_target_variants` tests multisample, 2D array, `.Memoryless`, bidirectional texture-view aliasing, and independent `target_tag` foreign target. (4) `check.py:159–165, 190–194` adds 10 upload and 5 draw precedence-conflict rows (7,725 total); `oracle_test.odin:288–322` and `independent_test.odin:192–207` assert every `.Record` field and real texture pointer mapping. (5) `rv_translucent_batched_equals_single` compares 1x and 2x translucent batched vs. single-record spans over transparent and partially opaque clears with untouched exterior and positive ink checks. (6) `replay/main.odin:467–476` queries `MTL.CopyAllDevices()` and prints `REPLAY_DEVICES physical=1 mode=simulated`, recorded in `manifest.json`. | `043`, `046`–`047`, `054`, `057`–`058`, `manifest.json` (`manifest_cases: 7725`, `actual_rows_{none,speed}: 7725`, `devices_physical_{none,speed}: 1`, `device_tag_coverage_{none,speed}: "simulated"`). |
| **B5** (`implementation.md` API signatures) | `atlas/implementation.md:56–66` matches the exact exported signatures of `init`, `destroy`, `create`, `release`, `upload`, `preflight`, and `emit_prepared` (`stats: ^Stats = nil`). | Verified against `atlas/atlas.odin` and `atlas/design.md:26–49`. |

---

## Run Evidence Audited

- **Root log:** `.raven/atlas-check.log` (`$ mise exec -- python -B atlas/check.py`, `PASS`, `exit 0`, `2026-12-15 21:15:32`).
- **Evidence directory:** `.raven/atlas.4xh_upcg/` (`manifest.json`, 104 complete logs `001`–`104`, every log ending in `--- EXIT <rc> ---`).
- **Toolchain & hardware:** `odin version dev-2026-12-nightly:709b1cf`, `quint 0.35.0`, `Lean 4.36.0`, Apple M4 (Metal 4, 1 physical GPU, unified memory).
- **Normal package, consumer, interleave & dependency gates (`005`–`029`):**
  - `-vet -o:none` and `-vet -o:speed` builds for `atlas`, `atlas/consumer`, and `atlas/interleave` all pass with zero warnings.
  - `deps.py` exact closures: `atlas` = `{atlas, gpu, metal}`, `atlas/consumer` = `{atlas, atlas/consumer, gpu, metal}`, `atlas/interleave` = `{atlas, atlas/interleave, gpu, metal, paths, text}`.
  - Reverse edges (`023`–`024`): neither `gpu` nor `metal` reaches `atlas`.
  - `otool -L` (`008`, `011`, `015`, `018`, `045`, `056`): links only macOS system frameworks (`libobjc`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `Metal`, `libSystem`); no AppKit or CoreText linkage.
  - Visibility negatives (`025`–`029`): `Atlas_Constants`, `ATLAS_BATCH_CAP`, `upload_check`, `batch_flush`, and default-build `test_attach` each fail specifically on the referenced symbol.
- **Lean proof & oracle (`030`–`032`):**
  - `.raven/raven lean prove atlas/Atlas.lean`: `497 declarations, 291 theorems, only propext/Classical.choice/Quot.sound`, zero warnings.
  - `.raven/raven lean olean atlas/Atlas.lean`: `definition audit ok`.
  - `lean -DwarningAsError=true --run atlas/AtlasDriver.lean`: exit 0, 7,725 strictly validated canonical JSONL rows + terminal row (`upload: 7176, draw: 153, verify: 28, target: 72, flush: 25, batch: 271`).
- **Quint model & ITF replay (`033`–`042`, `044`–`053`, `055`–`064`):**
  - `.raven/raven quint check atlas/lifecycle.qnt`: exit 0.
  - 8 directed traces via Quint 0.35.0 Rust backend (113 states, covering all 14 `REPLAY_OPS`, all 14 `init` acquisition cutoffs, and results `{0,1,2,3,5,6,7}`).
  - `.raven/raven quint simulate atlas/lifecycle.qnt safe 32 40 42`: 32 random traces, 1,312 states (`.raven/traces.5092697433`, copied into evidence).
  - `atlas/replay` in both `-o:none` and `-o:speed`: replays all 8 directed (113 steps) and 32 random (1,312 steps) traces with live texture width/height cross-check, zero Odin leaks, zero Metal validation diagnostics, and all 6 negative replay variants (`unknown-op`, `empty`, `no-init`, `bad-result`, `bad-balance`, `malformed`) rejected with expected diagnostics.
- **Unit tests & oracle comparison (`043`, `054`):**
  - 35/35 tests pass in both `-vet -o:none` and `-vet -o:speed` with `ODIN_TEST_TRACK_MEMORY=true`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `MTL_DEBUG_LAYER=1`, zero leaks, zero Metal validation errors.
  - All 7,725 actual rows match the Lean oracle byte-for-byte in both modes (verified in Odin and independently by `check.py`).
  - Zero heap/temp allocations in warmed `preflight` + `emit_prepared` (`no_heap_in_hot_path`).
- **Baseline-then-mutant controls (`065`–`104`):**
  - All 18 controls (`upload-one-short`, `upload-offset`, `slot-device`, `page-flush`, `flush-at-84`, `mixed-base`, `rebind-texture`, `rebind-scissor`, `omit-restore`, `shader-origin`, `blend-dest`, `uniform-miss`, `alias-check`, `scissor-bound`, `upload-pitch`, `blend-source`, `init-temp-release`, `itf-result`) pass unmodified baseline on isolated copies under `.raven/atlas.4xh_upcg/mut/` and fail on the exact targeted diagnostic when mutated. All 16 pinned source hashes remained unchanged.

---

## Parity, Architecture, and Scope Audit

- **Emaki / Gekko boundary:** `atlas/` contains only GPU pipeline lifecycle, texture create/release/borrow, checked subregion upload, borrowed-encoder preflight, and prepared sprite emission using `gpu` and `metal` handles. Zero Emaki types, shelf allocation, LRU, admission, budgets, generations, frame ledgers, or ticket policy; no packing algorithm duplicated outside `atlas/`. No tracked files outside `atlas/` were modified.
- **Shader & native parity:** `atlas/atlas.metal` is byte-identical to `.raven/atlas-reference/odin/rich_paint/atlas.metal`. `Atlas_Constants` layout (`align 16`, `size 48`, offsets `0/16/24/32/40`), `ATLAS_BATCH_CAP :: 85` (4080 bytes), premultiplied source-over blend state (`One`/`OneMinusSourceAlpha`/`Add`), sample count 1, `metal.PIXEL_FORMAT`, widened origin+size NDC conversion, uniform shortcut `(0, 4, n, 0)`, mixed singleton `(4*i, 4, 1, 0)`, mixed run `(0, 4, run, base)`, texture/scissor caching across flushes, and conditional final scissor restore match the reference and `design.md`.
- **No hidden work:** `upload`, `preflight`, and `emit_prepared` open no autorelease pool, allocate zero heap/temp memory, create no Obj-C temporaries, and never clear, open/end encoders, submit, wait, or read back. First-failure error ordering in `atlas.odin` and `checks.odin` matches `design.md:83–94` and `Atlas.lean` verbatim.

---

## Non-Blocking Notes for Coordinator Handoff

1. **N1 (`atlas/atlas_test.odin:974`):** `lifecycle_balance` emits a non-fatal `-vet` stack-escape warning on `init(&p, &r)` (which returns `.Not_Ready` and does not store `&p`); adding `defer destroy(&p)` would make test builds warning-free.
2. **N2 (`perf_report` instrumentation):** `perf_report` (`atlas/atlas_test.odin:1026–1073`) runs inside `odin test` with `ATLAS_TEST_HOOKS=true`, event capture attached, no warmup, and `MTL_DEBUG_LAYER=1` (`-o:speed` medians: `short` 9.8 µs, `long` 81.9 µs, `alternating` 904 µs, `multipage` 1.91 ms). For matched same-device comparison against the frozen Emaki host, measure uninstrumented `-o:speed` without `MTL_DEBUG_LAYER=1`.
3. **N3 (Single-GPU host coverage):** On this 1-GPU Apple M4 host (`MTL.CopyAllDevices()` count = 1), foreign-device transitions are verified via simulated logical tags (`device_tag_coverage_{none,speed}: "simulated"`). Real pointer inequality (`!= p.device`) is present at every check site; physical two-device replay remains untested on single-GPU hardware.
4. **N4 (Minor doc/code cleanups):** `atlas/implementation.md` and `atlas/tests.md` retain pre-verify worker handoff headers ("unverified; coordinator must rerun"), now superseded by `.raven/atlas-check.log` (`.raven/atlas.4xh_upcg/manifest.json`) and this review. Minor defensive cleanups (nil checks on `NS.AT(...)`/`colorAttachments()` in `atlas/atlas.odin:199,210,237`, legacy unified-memory assertion message in `atlas/rig_test.odin:48`, and asserting `assert_copy_selected` on mutant depfiles in `atlas/check.py:983,995`) are optional follow-ups.
