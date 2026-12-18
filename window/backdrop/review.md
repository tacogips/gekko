# Composited macOS Window Backgrounds Implementation & Evidence Review

## Verdict

**APPROVED (`approved: true`)**

Independent audit of the full diff from base `8fb9f78` through `HEAD` (`241370c`), the fresh verification log (`$(.raven/raven home)/window-backdrop-verify.log`), and the fresh evidence directory (`$(.raven/raven home)/window-backdrop.zqw7cv0v/controls/`) against `.riela/workflows/window-backdrop/README.md`, `window/backdrop/design.md`, `window/backdrop/proofs/Backdrop.lean`, and `window/backdrop/appearance.qnt` finds all nine prior blocking defects (B1–B9) resolved and no remaining blocking issues.

---

## Scope & Evidence Audited

- **Contract & proof stamp:** `window/backdrop/{design.md,design-review.md,proofs/Backdrop.lean,appearance.qnt}` match `.raven/window-backdrop-contract.json` SHA-256 digests (`08f93266f8ab`, `7935e31c599d`, `4d0b796963fc`). Zero files under `window/` have mtimes newer than `window-backdrop-verify.log` (`2026-12-18 12:54:55`).
- **Production changes:** `window/backdrop/backdrop.odin`, `window/backdrop_darwin.odin`, `window/{appkit,backend,classes,fake,session,types}.odin`. No existing tests under `window/` and no files in `scene_paint/`, `metal/`, `ui/`, `text/`, `ime/`, or `vendor/` were modified.
- **Evidence programs & tests:** `window/backdrop/{backdrop*_test.odin,controls.py,implementation.md,tests.md}`, `window/backdrop/consumer/{main,native}.odin`, `window/backdrop/replay/main.odin`, and `window/backdrop*_window_test.odin` (all test files carry `#+test`, Darwin-native tests also carry `#+build darwin`).
- **Fresh verification log & artifacts:** `$(.raven/raven home)/window-backdrop-verify.log` (all steps `exit 0`) and `$(.raven/raven home)/window-backdrop.zqw7cv0v/controls/*`.

---

## Verification Summary (Fresh Log)

| Check | Evidence & Outcome |
| --- | --- |
| Lean 4.36.0 kernel & axiom audit | `axiom audit ok: window/backdrop/proofs/Backdrop.lean (152 declarations, 54 theorems, only propext/Classical.choice/Quot.sound)`, exit 0. |
| Quint 0.35.0 typecheck & replay | `quint check` exit 0; `quint test window/backdrop/appearance.qnt safe 100 60 12345` with `RAVEN_RUNNER=window/backdrop/replay` -> `Replayed 100 traces`, exit 0. |
| Package isolation & Darwin tags | Native-import scan across 14 `window/backdrop/*.odin` files, `deps.py window/backdrop --forbid-tests-under window/backdrop` -> `window/backdrop`, `darwin_imports.py .` -> `162 production files`, and `deps.py window/backdrop/consumer --require window/backdrop --require window --require scene_paint --forbid-tests-under window` all exit 0. |
| Portable & window test suites (`-o:none` & `-o:speed`) | `odin test window/backdrop` (`74 tests`, `-vet`, seed `12345`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`) and `odin test window` (`178 tests`, `-vet`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_INLINE=true`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `Metal API Validation Enabled`) all pass in both optimization modes, exit 0. |
| Public consumer (`-o:none` & `-o:speed`) | `Metal API Validation Enabled` and exact line `BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1` in both modes, exit 0. |
| Independent Lean / Odin / GPU vectors (`controls.py`) | Separate Lean driver compiles and imports audited `Backdrop.lean` (`lean-module`, `lean-vectors`, exit 0, 73 rows) and agrees exactly with Odin (`vectors.log`, 98 rows) and Python oracle across `premul`, `over`, `channel`, `byte`, `resolve`, `chrome`, `refresh`, `setup`, and `snapshot`. |
| 1x & 2x dark/light labeled scene capture (`controls.py`) | `scene_paint.capture` under `Metal API Validation Enabled` over dark `(0.25,0.25,0.5,0.5)` and light `(0.75,0.875,0.625,0.5)` fractional clears at 1x and 2x: exact count of 20 samples (`clear`, `translucent-over-clear`, `opaque panel`, `translucent-over-panel`, `opaque patch`), exact endpoint alpha (`255`) on opaque probes, fractional alpha (`< 255`) on clear/translucent-over-clear probes, `light > dark` channel ordering, Lean/GPU channel agreement within 1 UNorm code, and rendered label `"Hi"` (`63` bright pixels at 1x, `292` at 2x). |
| Directed & corrupted replay (`controls.py`) | `replay-bin --directed` runs all 5 Quint directed runs in full (`effectFailureTest`, `attachmentFailureTest`, `deniedTest`, `trackingFailureTest`, `nativeTest`, exit 0); `--negative` rejects every mutated column (exit 0); original trace replays (exit 0) and corrupted `fx` trace is rejected (`field fx: expected 2, actual 1`, exit 1). |
| Staged mutation controls (`controls.py` + `verify.py`) | Staged baselines pass (`74` backdrop, `178` window). All 8 targeted mutations (`alpha`, `ownership`, `protocol`, `snapshot-gate`, `blend-rejection`, `byte-round`, `darwin-alpha`, `darwin-ownership`) exit 1 with an `[ERROR]` assertion at the exact target test function and invariant test counts, restore byte-for-byte, and pass restored (`exit 0`, `All tests were successful.`). `BACKDROP_CONTROLS_OK` printed alone, exit 0. |

---

## Resolution of Prior Blocking Findings (B1–B9)

- **B1 (Unverified downgrade publication & coalescing) — Resolved:** `bd_apply_solid_backing` (`window/backdrop_darwin.odin:149-158`) checks `bd_set_window_backing` and returns `bd_apply_layer_flags(w)`; `bd_color_alpha(nil)` returns `-1`; `bd_recheck_ex` (`window/backdrop_darwin.odin:261-306`) verifies `bd_verify(w, effective)` before calling `window_publish_verified_appearance`, stops through `bd_live_fail` retaining last verified snapshots on failure, and coalesces downgrade + layer replacement into one invalidation that folds into active draws (`window_appearance_invalidate` returns early when `w.in_draw` is true, and sets only `w.dirty` when `.Waiting`).
- **B2 (Default opaque layer identity seeding) — Resolved:** `window/backend.odin:262-264` seeds `ns.layer_id` on the default opaque path, and `bd_recheck_ex` (`window/backdrop_darwin.odin:278,297`) treats only a non-nil prior mismatch as a replacement while silently seeding an unseeded layer.
- **B3 (Visibility caching order, live-session guards & failure handling) — Resolved:** `bd_occlusion` and `bd_health_recheck` (`window/backdrop_darwin.odin:327-359`) require `w.phase == .Live && !w.stopped && w.native_state.bound && ns.vis_seeded`, update `ns.vis_cached` before revalidating, skip `metrics_stale` and invalidation if `bd_recheck_ex` fails, and avoid duplicate invalidation when `changed` is already true.
- **B4 (Native verification & selector probing) — Resolved:** `bd_reduced_transparency` probes `class_getInstanceMethod` and `respondsToSelector:` before sending; `bd_apply_layer_flags` and `bd_verify` check `layer->backgroundColor() == nil`, `!layer->isOpaque()`, `win->alphaValue() == 1`, and `bd_hit_reaches_view(w)` (converting root bounds to `superview` coordinates) on opaque and transmitting plans; `consumer/native.odin:67-76,117` probes a clear-region margin point `(12, height - 12)` and verifies `layer->backgroundColor() == nil`.
- **B5 (Independent Lean/Odin vector evaluation) — Resolved:** `controls.py:115-203,342-384,449-457` compiles and imports audited `Backdrop.lean` in a separate Lean driver and verifies exact agreement with Odin, Python oracle, and GPU readback.
- **B6 (1x/2x capture coverage & guards) — Resolved:** `controls.py:267-304,385-465` covers translucent-over-clear blending, labels (`max_labels = 2`), dark and light fractional clears, exact endpoint alpha, and an exact 20-sample count guard.
- **B7 (Complete directed replay) — Resolved:** `window/backdrop/replay/main.odin:259-354` executes all five directed runs in full.
- **B8 (Darwin-native tests, per-token accounting & Darwin mutations) — Resolved:** `window/backdrop_darwin_window_test.odin` and `window/backdrop_verify{2,3,4,6}_darwin_window_test.odin` cover real Darwin layer/backing/downgrade/verification/hit-test/unwind/occlusion/stale-timer/`.Text_Client` IME paths; `window/fake.odin` adds per-token `.View` failure injection with independent disconnect/close/release counts; `controls.py` adds strict regex target-assertion matching and Darwin-targeted `darwin-alpha-mutation` and `darwin-ownership-mutation` probes against `window/backdrop_darwin.odin`.
- **B9 (Portable package-isolation checks) — Resolved:** Both `verify.py:45-60` and `controls.py:544-563` execute the native-import scan, `deps.py window/backdrop`, and `darwin_imports.py .`.

---

## Remaining Non-Blocking Notes & Outstanding On-Device Checks

1. **On-device manual checks (not claimed passed):** As documented in `implementation.md` and `tests.md`, offscreen Metal capture and hierarchy readback verify alpha preservation, owned-layer compositing, and AppKit configuration, not live WindowServer compositing. Visual behind-window blur and foreground legibility over live desktop content, titlebar traffic-light interaction, live IME composition typing, physical 1x/2x display migration, and sleep/wake revalidation remain on-device checks.
2. **Non-blocking hygiene:** `alpha-mutation-mutated.log` (~190 MB) and `byte-round-mutation-mutated.log` (~7 MB) are verbose because exhaustive loops log every failing iteration when mutated (`verify.py` streams them cleanly). `tests/backdrop_model.py` (from design commits `deb18a9`/`4ea1a15`) remains outside `window/` and is not imported by production code or test suites.
