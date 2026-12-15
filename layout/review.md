# Layout Review (Final Re-Review)

**Verdict: APPROVED (`approved: true`)**

The current verification run (`.raven/layout-check.log`, evidence `.raven/layout.mvi71k3g`, `RESULT PASS`, `overall_exit: 0`, 84/84 commands exiting as expected) resolves both remaining blockers and both non-blocking items from the prior review. All 22 source files under `layout/` and both frozen reference files under `.raven/layout-reference/` match their SHA-256 digests in `.raven/layout.mvi71k3g/manifest.json` with zero drift, and every source timestamp predates the `2026-12-15 22:36:11` run completion.

---

## Resolution of Prior Review Findings

1. **Lean water-filling, `levelOf`, `R/W` level equation, unsaturated cap bounds, and `growLine` proofs — RESOLVED**
   - `layout/Layout.lean` now proves the full water-filling chain directly on the audited executable definitions (`levelAt`/`levelOf`, `shares`, `growLine`, `clampT`):
     - `clampT_ge_min`, `clampT_le_max` (`Layout.lean:70-77`).
     - `terms_sum_split`, `terms_sum_lower`, `restW_zero_total`, `level_arith`, `level_core`, `level_exact`, `levelAt_ok`, `levelOf_ok` (`Layout.lean:796-1186`): exact saturated-set selection with ties (`isSat = true → c.1 * W ≤ R * c.2`, `isSat = false → R * c.2 < c.1 * W`), zero deficit (`satCap ≤ t`), and positive unsaturated weight (`0 < restW`), discharging `shares_total` unconditionally (`shares_total_ok`, `Layout.lean:1189-1193`).
     - `level_equation` (`Layout.lean:1203-1216`): `(terms R W cw).sum = W * t` (`S(R/W) = T`).
     - `div_step`, `assign_capped`, `shares_capped` (`Layout.lean:1222-1293`): `0 ≤ share ≤ cap` for every child in `assign`/`shares`.
     - `growLine_length`, `growLine_total`, `growLine_no_deficit`, `growLine_reservation`, `growLine_shortage`, `growLine_slack`, `growLine_capped` (`Layout.lean:1410-1535`): exact spend `min(max(0, inner - reserve), sumcap)`, zero deficit spending, fixed/cap preservation, shortage/overflow (`0` shares), and residual slack (`capSum`).
   - `.raven/raven lean prove layout/Layout.lean` (`004-lean-prove.log`) passes with zero warnings: `433 declarations, 341 theorems, only propext/Classical.choice/Quot.sound`.
   - `.raven/raven lean olean layout/Layout.lean` (`005-lean-olean.log`) passes definition audit on the same 433 declarations.
   - `layout/check.py:56-75` enforces every new theorem by name in `REQUIRED_THEOREMS`.
   - `layout/implementation.md:138-155` binds each theorem family to its production procedure, manifest vector family, and failing semantic control.

2. **Handoff documentation and benchmark evidence — RESOLVED**
   - `layout/implementation.md` and `layout/tests.md` were updated to record the verified `.raven/layout._tmmbhgz` baseline (12-node Bukko, `BENCH` + `BUILD` timings, measured `ALLOC success_calls=0 failure_calls=0 control_calls=1`), complete theorem correspondence table, distinguishing examples, and limitations, honestly noting the subsequent Lean-only repair pass as awaiting coordinator execution.
   - This confirming verification run (`.raven/layout.mvi71k3g`) has now executed and passed all 84 gates on those exact sources (including bit-identical benchmark checksums across all 24 workloads).

3. **Non-blocking items from prior review — RESOLVED**
   - `layout/check.py:1017-1018` records `source_hashes` (22 `layout/` files) and `reference_hashes` (both frozen `.raven/layout-reference` files) in `manifest.json`; all 24 SHA-256 digests match the files on disk.
   - Direct `clampT_ge_min` and `clampT_le_max` theorems are proved in `layout/Layout.lean:70-77` and required in `layout/check.py:68`.

---

## Verified Evidence Audit (`.raven/layout.mvi71k3g`)

Inspected `.raven/layout-check.log`, `.raven/layout.mvi71k3g/manifest.json`, and individual logs `001`–`084`:

- **Toolchain & package boundaries (`001`–`015`):**
  - macOS arm64 (`macOS-26.5.2-arm64`), Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0`, Lean `4.36.0`, Python `3.13.18`.
  - `layout/layout.odin` has zero imports; `package-none` and `package-speed` compile cleanly with `-vet`; `deps.py layout` closes over `{layout}` only; `deps.py layout/scene` closes over `{layout, layout/scene, ui}` only; `reverse-ui` confirms no `ui -> layout` dependency; `otool -L` on `scene-{none,speed}` and `replay-{none,speed}` links only `/usr/lib/libSystem.B.dylib`.
  - Visibility negatives (`ticks`, `snap_edge`, `distribute`) fail compilation with the expected unexported-symbol diagnostics.
- **Lean proof & executable oracle (`004`–`006`, `016`–`017`):**
  - `433` declarations, `341` theorems, standard axioms only, zero warnings.
  - `LayoutDriver.lean` (`lean -DwarningAsError=true --run`) emits `28,083` JSONL rows (`fit`: 4,542; `grow`: 13,575 across `zero`/`all`/`partial`/`partial-sat`/`partial-tie`; `snap`: 9,563; `align`: 403), matching independent `layout/oracle.py` (`fractions.Fraction` iterative-saturation reference) and public `layout.update` actuals byte-for-byte in both `-o:none` and `-o:speed`.
- **Unit, independent, concurrency, and counter tests (`016`–`017`):**
  - `38/38` tests pass in `-o:none` (2.17s) and `-o:speed` (431ms) under `-vet -define:LAYOUT_COUNTERS=true -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` with zero memory leaks or bad frees.
  - Covers all 20 `Code` variants, malformed trees, interleaved subtrees, 65,535-node deep chain and broad line + one-over-limit, numerical/precision boundaries (1x and 2x, negative ties, `Logical_Start`/`Logical_End`/`Snapped_Start`/`Snapped_End`/`Snapped_Span`), explicit vs auto container sums, empty container at domain edge, concurrent calls on shared immutable input, work/probe bounds (`<= 50` probes per growing line), and independent arithmetic tests (`independent_test.odin`).
- **Independent client comparisons & real `ui.Window` scene (`018`–`029`):**
  - Generic (`3,000` seeded nested trees), Emaki (`7,522` cases), and Bukko (`2,940` cases) match `layout/oracle.py` 100% in both `-o:none` and `-o:speed`, reading `Result.snapped` directly without a second snapping helper.
  - Emaki raw-vs-quantized divergence reporting records `144` divergent off-grid cases across `canvas_h`, `canvas_valid`, `rows`, `toolbar_h`, and `visible`, explicitly including `1e-6 x 720` (`raw.canvas_valid=1`, `quantized.canvas_valid=0`).
  - `scene-{none,speed}` passes: `SCENE ok=1 frames=36 points=104988 rects=488 clips=488 failed_resizes=3 extra_frames=4 touching=4 disjoint=2 flex3=2 mismatches=0`.
- **Rust Quint & strict ITF replay (`030`–`053`):**
  - Both `layout/directed.qnt` and `layout/random.qnt` typecheck cleanly and pass `.raven/raven quint simulate` (`safe`).
  - Directed trace (`20` states, `19` updates, error codes `0,5,10,11,16,19`, growth=3, shrink=2) and random simulation (`12` traces, `372` states, `360` updates, seed `42`, growth=43, shrink=33) replay cleanly in `-o:none` and `-o:speed` via `quint-odin`'s typed `Driver` with `leaks=0 bad_frees=0` and byte-snapshot publication preservation checks.
  - All 11 negative ITF variants (`unknown-op`, `missing-column`, `extra-column`, `wrong-err`, `wrong-count`, `wrong-pub-length`, `empty`, `no-init`, `truncated`, `trailing-data`, `duplicate-key`) exit 1 with exact diagnostics.
- **Benchmark & allocation counters (`054`–`055`):**
  - `-o:speed`, Darwin arm64, 31 batches per row, `424` bytes/slot (`update`) and `168` bytes/slot (`Builder`):
    - `emaki-1100x720` (21 nodes): `update` median 4.27 us (p95 11.4 us, 203 ns/node), `BUILD` median 0.33 us (15.9 ns/node).
    - `emaki-360x240` (21 nodes): `update` median 4.03 us (p95 10.2 us, 192 ns/node), `BUILD` median 0.42 us (20.0 ns/node).
    - `bukko-800x600` (12 nodes): `update` median 3.18 us (p95 12.3 us, 265 ns/node), `BUILD` median 0.20 us (16.3 ns/node).
    - `bukko-300x200` (12 nodes): `update` median 2.35 us (p95 6.31 us, 196 ns/node), `BUILD` median 0.18 us (15.3 ns/node).
    - 65,535-node workloads (`wide`, `wrap`, `capped`, `deep`, `wrap-y`): `update` median 22.1–74.8 ms (338–1,142 ns/node), `BUILD` median 1.67–2.47 ms (25.4–37.7 ns/node).
    - Measured allocation counters: `ALLOC success_calls=0 failure_calls=0 control_calls=1`.
- **Baseline-first mutation controls (`056`–`084`):**
  - All 11 source mutants (`fit-equality-breaks`, `snap-offset`, `quantize-tie`, `failed-update-corrupts`, `failed-update-corrupts-box`, `stretch-ignores-line`, `share-rounding`, `independent-span-rounding`, `client-visibility`, `client-clip`, `omit-ancestor-clip`) pass their unmodified private-copy baselines first, compile cleanly under `-vet`, and fail on their predicted witnesses with exact diagnostics, plus `control-itf-mutant` failing with `field n: expected 4 actual 3`.
- **Scope check:** No changes to applications, `ui/`, or other packages from the layout work.

---

## Non-Blocking Notes

1. **Exact boundary `t = 2^32` in Lean hypotheses (`layout/Layout.lean:1175, 1434`):** `levelOf_ok`, `shares_total_ok`, `level_equation`, `shares_capped`, and the `growLine_*` theorems state `t < 4294967296` / `inner < 4294967296`, whereas the proof only requires `65536 * t < 2^64` (so `≤ 4294967296` holds as well, matching the `1 << 32` tick maximum at 1x, which is already covered by executable oracle vector `rows.append(("grow", [0, 1 << 32, ...]))`).
2. **Handoff status notes (`layout/implementation.md:22-63`, `layout/tests.md:17-22, 63-72`):** Because worker turns cannot execute `check.py`, those handoff paragraphs describe the final Lean repair as unexecuted; the confirming `.raven/layout.mvi71k3g` run (`RESULT PASS`, 84/84 commands) recorded above closes that handoff.
