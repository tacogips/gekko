# One-Pass Clipped Pixel-Buffer Draw — Implementation & Verification Review

## Verdict

**APPROVED (`approved: true`)**

Independently reviewed the implementation under `pixel_buffer/`, the ten-stage region verification suite under `pixel_buffer/region/`, the workflow transcript [`.raven/pixel-region-workflow.log`](../../.raven/pixel-region-workflow.log), the fresh region evidence bundle [`.raven/pixel-region.wom53j_k/manifest.json`](../../.raven/pixel-region.wom53j_k/manifest.json), and the follow-on parent regression bundle [`.raven/pixel-buffer-20261216-142408-67126/manifest.json`](../../.raven/pixel-buffer-20261216-142408-67126/manifest.json) against [`.riela/workflows/pixel-region/README.md`](../../.riela/workflows/pixel-region/README.md), [`design.md`](design.md), and [`design-review.md`](design-review.md).

All design requirements, arithmetic/UV invariants, ownership and retirement rules, Lean proofs and axiom audits, keyed differential vectors, Quint invariants and strict Rust-backend production replays, real Metal hardware readbacks under API validation, dependency closures, isolated mutation discriminators, benchmarks, and parent regression checks passed in full foreground execution with exact verified outputs and zero optimization regressions.

Only `pixel_buffer/region/review.md` was written during this review.

---

## Fresh Evidence & Manifest Audit

- **Workflow sequence (`.raven/pixel-region-workflow.log`):**
  1. `mise run build:raven` -> `exit 0`
  2. `mise exec -- python -B pixel_buffer/region/check.py` with fresh empty `RIELA_VIDEO_EVIDENCE=.raven/pixel-region.wom53j_k` -> `exit 0`
  3. `mise run verify:pixel-buffer` -> `exit 0` (`pixel_buffer check: PASS`, `Finished in 984.59s`)
- **Manifest contract (`.raven/pixel-region.wom53j_k/manifest.json`):**
  - `complete: true`, `failures: []`, `skipped: []`.
  - Exact 10 stage keys (`lean`, `vectors`, `quint`, `replay`, `debug`, `speed`, `deps`, `native`, `mutations`, `benchmark`) mapped to 10 distinct (unique inode), nonempty, relative log files beneath `RIELA_VIDEO_EVIDENCE`.
- **Source integrity:** Independently recomputed SHA-256 digests of all 44 `.odin`, `.lean`, `.qnt`, `.metal`, and `.py` files under `pixel_buffer/` and confirmed `44/44` exact matches against `.raven/pixel-region.wom53j_k/sources.json` (`0` mismatches). `mise.toml` remains unchanged; the coordinator integrates task wiring after review.
- **Host & pinned toolchain:** Apple M4 (`Mac16,12`), macOS `26.5.2`, macOS SDK `26.5`, Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, Quint `0.35.0`, `vendor/raven` pinned at `1e8bd683706b68d9658d47c8920b07a47a395c48`.

---

## Implementation Audit

- **Public API (`pixel_buffer/api.odin`):** Adds `Pixel_Rect`, `Orientation` (8 variants with compile-time value assertions `0..7`), `Region`, `draw_region`, and atomic `Counters` fields `draw_requests` and `draw_calls` (`#assert(size_of(Counters) == COUNTER_FIELDS * size_of(u64))`). Existing `Status` values and `draw` signature are unchanged.
- **Pure integer planner & replay boundary (`pixel_buffer/decisions/region.odin`):** `plan_region` validates target bounds (`1..16384`, `Target`), orientation (`0..7`, `Input`), rectangle dimensions (`d.w/h > 0`, `c.w/h >= 0`, `Dimensions`), and overflow-free endpoints (`a <= max(i64) - n`, `Overflow`) across all axes before checking empty half-open intersections (`hx <= lx || hy <= ly`, returning zeroed `(Ok, visible=false)`). Visible plans narrow only `[0, 16384]` scissor fields to `u32` and compute `Region_Axis` (`axis`, `start`, `denominator`) preserving original `D` dimensions across all 8 orientations. `prepare_region` gates on a scratch ledger copy before planning; `finish_region` commits `Bound` with `cmd_acq = 1` only for visible successful draws.
- **Guarded native draw & shader (`pixel_buffer/pool.odin`, `pixel_buffer/draw.odin`, `pixel_buffer/draw.metal`):**
  - `draw` and `draw_region` share `draw_impl`: `enter` (`Owner` > `Busy` > `Closed`), `defer leave`, `NS.scoped_autoreleasepool()` (draining before clearing `busy`), ticket/phase gate before indexing `n.leases[index]`, `observe_draw` preflight (`Input` > `Device` > `Phase` > `Target`, including all alias checks), `prepare_region`, `encode_draw` only on visible work (`draw_requests` bumped; `pass`/`encoder` nil -> `Encoding`; `defer end_overlay` immediately on open; `owns_encoder` failure -> `Device`; scissor override; 32-byte stack `Region_Uniforms` with `#assert` size/offset checks; `setFragmentBytes`; single `drawPrimitives(.Triangle, 0, 3)`; `draw_calls` bumped), `finish_region`, and single command retain on success. Never submits, commits, waits, or allocates per frame.
  - `draw.metal` computes `delta = floor(in.position.xy) - region.origin`, selects and signs axes via `select`, evaluates `(cell + 0.5f) / region.denominator` with normalized linear clamp-to-edge sampling, and retains the unique `return tex.sample(s, uv);` parent mutation anchor.
- **Link probe & visibility (`pixel_buffer/probe/main.odin`, `pixel_buffer/check.py`):** `probe/main.odin` exercises `draw_region`, `Region`, `Pixel_Rect`, and `Orientation` without expanding its closure; parent `verify:pixel-buffer` verified all 18 negative visibility probes including `draw_impl`, `Region_Uniforms`, and `observe_draw`.

---

## Independent Verification of Stage Logs & Counts

| Stage | Log | Verified Result |
|---|---|---|
| **Controls** | `controls.log` | `unittest` discovery passed **25/25** parser and gate negative-control tests (`exit 0`). |
| **Lean** | `vectors/lean.log` | `.raven/raven lean prove` passed with standard axioms only for `Geometry.lean` (68 decls, 39 theorems), `Region.lean` (190 decls, 87 theorems), and `Draw.lean` (81 decls, 37 theorems), all built with `-DwarningAsError=true`; `Audit.lean` verified `#print axioms` for all **29** named theorems (`propext`, `Classical.choice`, `Quot.sound` only). |
| **Vectors** | `vectors/vectors.log` | `seed=69374795`, **7,942** unique 22-column input-only rows (`sha256=f7a1966a...`). `Oracle.lean`, `vectors-debug`, and `vectors-speed` produced byte-identical 7,942-row, 34-column outputs (`sha256=e13062a58e399ad85784078d69b8d6438014c9e66c1f722d2a8f9168a83bc46b`); both binaries rejected all **15** malformed input tables. |
| **Quint** | `traces/quint.log` | `.raven/raven quint check` exit `0`; 4 Rust-backend directed runs (`retryTest` 14, `discardTest` 12, `submitTest` 15, `rollbackTest` 14) passed (`1 passing` each); seeds `41` and `73` each ran 100 traces × 50 steps (`[ok] No violation found`, `Checked invariants: safe`). All required transitions and all 8 orientations exercised (`skip=95`, `shared-discard=104`, `pending-repeat=174`). |
| **Replay** | `traces/replay.log` | Strict `vendor/raven/quint-odin` replay processed **204 traces / 10,055 steps** with `leaks=0 bad_frees=0` in both `debug` and `speed`. All 6 negative controls (`status`, `ticket` + `raven quint shrink` to 5-state prefix, `clip`, `extra`, `empty`, `init-only`) rejected with exact expected diagnostics in both builds. |
| **Debug & Speed** | `debug.log`, `speed.log` | `pixel_buffer/decisions`: **21/21** tests (debug & speed); `pixel_buffer`: **19/19** tests (debug & speed) under `MTL_DEBUG_LAYER=1` (`MTLDebugDevice`/`MTLDebugCommandBuffer`), `-vet -strict-style -warnings-as-errors`, `ODIN_TEST_TRACK_MEMORY=true`, zero leaks/bad frees. |
| **Native** | `native/native.log` | External `region/consumer` passed **204/204** hardware readback cases (`draws=416 direct=312 copy=108 leaks=0 bad_frees=0`) in both `debug` and `speed` on `Apple M4` under `MTL_DEBUG_LAYER=1` (`MTLDebugDevice`/`MTLDebugCommandBuffer`, zero validation diagnostics), covering Direct & padded Copy, 1× (`19×13`) & 2× (`38×26`), all 8 orientations × both alpha modes, clip UV invariance, full-target equivalence, exact-center opaque/blend checks, edges/touch/empty/retry, huge endpoints, disjoint/overlapping multi-region commands, reverse poll, and command discard. |
| **Deps** | `deps.log` | Exact `deps.py` closures verified for all 6 parent entries and 3 region entries (`vectors`, `replay`, `consumer`). `otool -L` confirmed strictly `/usr/lib/libSystem.B.dylib` for `vectors` and `replay`, and only the 8 allowed libraries/frameworks for `consumer` (debug & speed). No native/foreign imports in `consumer/main.odin` or `consumer/oracle.odin`. |
| **Mutations** | `mutations.log` | All **5** isolated single-case controls passed clean baseline first with recorded pre/post SHA-256 digests and produced exact predicted divergences: `touch` (`visible=false→true`, `width=0`), `uv_clip` (`u_start=2→0`), `retain` (`step 4` `fx.ca 1→0`, `tot.ca 1→0`, `balanced true→false`, plus falsified ITF `expected 0 actual 1`), `mirror` GPU (`x=0 y=0 ch=2` red `210→10`, `MTLDebug*`), `scissor` GPU (`x=0 y=0 ch=2` red `7→200`, `MTLDebug*`). |
| **Benchmark** | `benchmark/benchmark.log` | `test_benchmark_region` (`1920×1080`, `pitch=7680`, 12 warmup + 120 measured frames × 2 alternating rounds, 4 arms) verified 2,073,600-pixel parity per arm and passed **21** real-transcript negative controls. Timing run (`counters=false`, `validation=off`): `clipped_direct` total median `1.11–1.12ms` (GPU `342–395µs`, import `32µs`, encode `40–42µs`) vs `clipped_copy` `4.43–4.54ms` (GPU `591–612µs`, import `2.74–2.76ms`); `full_region` (`1.28–1.29ms`, encode `40–43µs`, GPU `530–552µs`) matches `legacy` (`1.24–1.26ms`, encode `40–44µs`, GPU `513–549µs`) with no regression. Accounting run (`counters=true`, tracking on): `ALLOC allocations=0 frees=0 outstanding=0`, `heap=0 temp=0 resizes=0` on every arm; Direct `wrappers=120 textures=0 locks=0 uploads=0 bytes=0`; Copy `wrappers=0 textures=120 reads=120 locks=120 unlocks=120 uploads=120 bytes=995328000`; `draws=120 encoders=120 commands=120 submits=120`. |
| **Parent Aggregate** | `.raven/pixel-buffer-20261216-142408-67126/manifest.json` | All 8 parent stages passed (`exit 0`): `21/21` decisions tests, `19/19` pool tests, `6/6` closures, `18/18` negative visibility probes, `12,748` parent vectors, `8` directed + `100` random Quint traces, `49/49` parent consumer cases (debug & speed), `bench-speed`/`bench-counts` (`0` allocations), and `16/16` parent mutation controls. |

---

## Non-Blocking Observations

1. **Vertical huge-extent native case (`consumer/main.odin:215-218`):** Native `huge` cases test `max(i64)` horizontal spans near left and right UV edges; vertical `max(i64)` spans are covered by the 7,942 Lean/Odin vectors (`check_vectors.py:31-32`) rather than a separate native readback case.
2. **Fault-injection entry points (`pool_test.odin`):** `pass`/`encoder`/`encoder_foreign` and `device_mixup` fault tests invoke `draw` rather than `draw_region`, though both enter the single shared `draw_impl` / `observe_draw` / `encode_draw` implementation. `test_rejections_preserve_state` checks `encoder_begins == encoder_ends` rather than explicitly asserting `== 0`, and `test_encoder_device_mismatch_ends_once` does not assert `draw_calls == 0` (verified by code inspection before `drawPrimitives`).
3. **Negative visibility probe placement:** The 18 negative visibility probes (including `draw_impl`, `Region_Uniforms`, and `observe_draw`) and `probe` link/execution checks run in `verify:pixel-buffer` rather than inside `region/check.py`'s `dependencies` stage, and both ran and passed in `.raven/pixel-region-workflow.log`.
4. **Historical handoff notes (`implementation.md`, `tests.md`):** Both documents retain older pre-integration retry notes from earlier turns; authoritative fresh evidence is in `.raven/pixel-region-workflow.log`, `.raven/pixel-region.wom53j_k/manifest.json`, and `.raven/pixel-buffer-20261216-142408-67126/manifest.json`.

## Integration note

The approval above applies to the isolated review checkout. The integrated
branch retains the stricter evidence-directory check from 6543cdd. It also
retains the unmodified Lean source without the two trailing blank lines
and omits superseded retry notes. The region renderer is byte-identical.
Positive manifest tests run inside .raven, and the outside-directory
rejection tests remain active. All nine evidence gate tests passed together.
