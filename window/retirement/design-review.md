# Retained Window Retirement Design Review

## Verdict

**APPROVED** (with 6 non-blocking implementation notes).

`window/retirement/design.md`, `window/retirement/proofs/Retirement.lean`, and `window/retirement/lifetime.qnt` satisfy all requirements in `.riela/workflows/window-retirement/README.md` across real callers, existing `window`/`gpu`/`metal` sources, pinned toolchains, lifetime/ownership boundaries, and formal proof obligations. No blocking API, soundness, ownership, concurrency, or verification defects were found.

## Independent Verification

Reviewed against `.riela/workflows/window-retirement/README.md`, `.riela/workflows/window-retirement/verify.py`, `window/{types,session,appkit,backend,frame,classes,fake,resident,resident_driver}.odin`, `window/lifecycle.qnt`, `window/replay/main.odin`, `window/{window_test,backpressure_test}.odin`, `gpu/{pass,resources}.odin`, `metal/renderer.odin`, `scene_paint/host.odin`, `scene_paint/smoke/main.odin`, `ime/appkit.odin`, `tests/imports/imports_test.odin`, `mise.toml`, `.agents/skills/odin-package-design/scripts/deps.py`, `vendor/raven/cli/quint.odin`, and the prove log `/Volumes/Samsung SSD/builds/raven/gekko-drain-e3008374f1bf1950/window-retirement-prove.log`.

Pinned toolchain confirmed in foreground (`mise exec`):
- Odin: `dev-2026-12-nightly:709b1cf`
- Lean: `4.36.0` (`arm64-apple-darwin24.6.0`)
- Quint: `0.35.0`

Independent foreground checks executed:
1. `.raven/raven lean prove window/retirement/proofs/Retirement.lean` -> exit `0` (`axiom audit ok: window/retirement/proofs/Retirement.lean (161 declarations, 63 theorems, only propext/Classical.choice/Quot.sound)`). Matches prove log.
2. `quint test window/retirement/lifetime.qnt` -> exit `0` (`lateTest` and `hostTest` both pass).
3. `quint run window/retirement/lifetime.qnt --backend rust --invariant safe --max-samples 100 --n-traces 100 --max-steps 60 --seed 12345 --verbosity 1` -> exit `0`, 0 invariant violations across 100 traces. Empirical reachability across the 100 traces: `stage == 3` reached in 100/100, `timed == 1` in 27/100 (all 27 discharged to `stage == 3`), GPU `errors > 0` in 33/100, host deferral at zero debt in 47/100 (33 without timeout discharged to `stage == 3`), positive-debt consent masking in 30/100, two overlapping submissions in 24/100, late post-close callback finish in 45/100.
4. Independent Lean 4.36.0 `#eval` of `Retirement.vector` across all 1,200 tuples (`p in 0..2`, `d,n in {0,1,2,4294967294,4294967295}`, `t,op,late,ready in {0,1}`) in a temporary private script -> exit `0`, all 1,200 4-column vectors evaluated cleanly.

## Gate-by-Gate Audit

### 1. Public API & Real Callers — Pass
- Opt-in surface (`Retirement`, `Retirement_Status`, `Retirement_Report`, `Retained_Hooks`, `run_retained`, `retirement_progress`) preserves `run`, `run_resident`, `Hooks`, `Config`, `Result`, and `result_ok` ABI without breaking `scene_paint`, `window/demo`, `window/replay`, `tests/imports`, or existing `window` tests.
- Appending `Failure.Allocation` to `Failure` in `window/types.odin` breaks no exhaustive switches or `[Failure]`-indexed arrays in the repository.
- Supports the motivating real editor embedding multiple decoded movies: bounded return on late GPU completion (`Pending` with nonzero checked token), per-draw commit/abandon bookkeeping via `disposition`, bounded main-thread partial and zero-debt reconciliation via `reconcile`, host deferral even at zero GPU debt, and dependent destruction with a valid `^gm.Renderer` in `release` strictly before native teardown and `gm.renderer_destroy`. No editor, codec, or loan policy enters Gekko.
- Package boundary (`window/retirement` portable decision package imported by `window` and `window/retirement/replay`, with no Darwin/AppKit/Metal/GPU/window imports) matches `verify.py` (`deps.py window/retirement/consumer --require window/retirement --require window --forbid-tests-under window`) and `odin-package-design`.

### 2. Ownership, Guards, Native Quiesce & Autorelease Lifetimes — Pass
- Checking `NS.Thread.isMainThreadStatic()` before touching mutable slot state, `run_claim`, or creating an autorelease pool (even for fake backends) cleanly isolates off-thread calls (`Wrong_Thread` with zero payload, leaving any pending owner untouched).
- Holding `appkit.odin`'s process-wide `run_claim` across the entire retained lifecycle (including the gap between `Pending` and `Done`, pool drainage, and owner free) prevents concurrent `run`, `run_resident`, `run_retained`, or activation-policy/AppKit mutation while pending.
- Single private main-thread slot with monotonic nonzero `u64` generation, checked `Stale` before `Busy`, `busy` held across all callouts/drains/teardown, and no generation reuse prevents stale-handle access, recursive advancement, and unbounded expired-owner maps.
- Correctly identifies that `ak_detach` leaves `VIEW_IVAR` bound and explicitly requires clearing both `DELEGATE_IVAR` and `VIEW_IVAR`, clearing `dirty`/`deferred_display`/`frame_deferral`, and calling `orderOut(nil)` after unbinding so synchronous responder/resign callbacks see no bound session while `Native` remains valid for `live.close` (e.g., `ime.detach`).
- Correctly identifies that `ak_prepare_loop` stores an autoreleased `wake_event` and requires clearing `wake_event` after the loop (and `cmd`/`drawable` per cycle) with per-entry/per-turn autorelease pools rather than carrying pools across returns.
- Guarding legacy `window_cleanup` against bypass for retained sessions prevents saved `^Window` misuse from tearing down the renderer prematurely.
- Startup rollback before `init` entry unwinds only acquired slots (relying on `ak_acquire`'s partial-slot rollback) with no host retirement callbacks; after `init` entry (including init rejection, close in init, front/metrics/wake/loop failure), the full retained protocol always runs.

### 3. Frame Disposition & Atomic GPU Accounting — Pass
- `window_frame_cycle` delivers exactly one `disposition(user, sequence, committed)` per actual `call_draw` (after `frame_commit` with `true`, or after `frame_abandon` with `false` on every noncommit exit), keeping `w.in_draw` and `w.depth` active and `w.draw_depth == 0`, with no disposition for pre-draw skips.
- Accurately reflects Metal/Objective-C semantics: abandoned buffers never fire completion handlers, their copied blocks dispose when the frame pool drains after `window_frame_cycle`, and committed handlers may publish before `disposition` returns.
- Release-Acquire ordering on `Gpu_Stats.finished` matches `window/frame.odin:38-67`. Properly accounts for `completed`/`failed` leading `finished` during concurrent publication while requiring exact checked-subtraction agreement (`completed <= submitted && failed == submitted - completed`) once `finished == submitted`.
- Preserves first failure, first reason, and bounded 256-byte diagnostic; requires latching observed GPU failure into owner state during snapshot construction (addressing the fact that existing `window_result` only synthesizes `.Gpu` locally without mutating `w.failure`); avoids `window_drain_timeout`'s second outstanding check; preserves sticky `timed_out` without overwriting earlier failures or allowing late GPU errors to overwrite `Drain_Timeout`.

### 4. Deadline, Boundedness & Caller Contracts — Pass
- Monotonic `time.tick_now`/`time.tick_since` (confirmed in pinned Odin `core:time`) captured at first `window_stop` before quiesce, bounded by `budget_ns in [0, 5_000_000_000]`, `delay` cap `1_000_000` ns, at most 5,000 sleeps + 1 final sample, zero sleeps on `budget_ns == 0` and on every `retirement_progress` call, fail-closed on negative/regressing elapsed or slot exhaustion.
- Explicitly states caller requirements (pinning `user`, allocator, `config.title`, backend, callback code, and worker contexts through `Done`; durable free-capable allocator; honest nonblocking hooks) and accurately disclaims unconditional OS progress (blocked native/commit calls, sleep overshoot, never-returning host hooks, missing GPU completions).

### 5. Lean Proof, Quint Model & Verification Plan — Pass
- `Retirement.lean` has zero external imports, zero `sorry`, and zero extra axioms. Proves `release_gate`, `destroy_gate`, `initial`, `preservation`, `safe` (no `release` or `destroy` with live work under `Covers`/`Honest`/monotone actual work), `account`/`history`/`once` (at-most-once `release` and `destroy`, `destroy <= release` for every prefix of arbitrary event lists), `expiry`, `deferral`, `sticky`, `stale`, `terminal`, `discharge`/`conditional_liveness`, and `bounded_delay`.
- `step` performs only comparisons and assignments on `debt`/`remaining`, so `Nat` -> `u32` has zero arithmetic overflow/underflow discrepancy across `0..4294967295`.
- `lifetime.qnt` faithfully models live submissions (up to 2), close/revocation, split concurrent callback lifetimes (`enter`/`finish` with error bit), positive-debt consent masking, expiry, zero-debt host deferral, `release`, and `returned` -> `destroy`, with exact transition agreement with `Retirement.step` and strong invariant `safe`.
- Verification plan aligns with `verify.py`: 1,200 independent Lean/Odin vector checks, 100-trace Quint replay + directed witnesses (`lateTest`, `hostTest`) + corrupted-row negative check, `-o:none`/`-o:speed` with `-vet` and bad-memory checks, `deps.py` closure check, focus-neutral macOS native + Fake `consumer/main.odin`, and isolated-copy mutation/timeout/allocation controls in `controls.py`.

## Non-Blocking Implementation Notes

1. **Sticky owner failure latching on `gpu.failed > 0` before `err_state == 2` (`design.md:223-232`):** Under concurrent failing Metal callbacks (`window/frame.odin:42-52`), a second failing handler can increment `gpu.failed` before the first handler publishes `err_state = 2`. In retained snapshot/poll helpers, check `window_poll(w)` first (so published error text wins), and if `w.failure == .None && snap.failed > 0`, latch `w.failure = .Gpu` (with fallback diagnostic) directly on the owner before checking expiry or constructing any `Pending`/`Done` report—do not rely solely on `window_result`, which only mutates the returned local `Result`.
2. **Sticky quarantine flag on impossible counts (`design.md:218-220`):** Store an explicit sticky `quarantined: bool` on the private retained owner when observing `fin > sub`, `comp > sub || fail > sub - comp`, `remaining > state.debt`, or `fin == sub && (comp > sub || fail != sub - comp)`. Once quarantined, keep returning `Pending` (with `Failure.Submission`) on all subsequent `retirement_progress` calls without calling `reconcile`, `release`, or `Destroy`.
3. **Preserve `ak_detach` for existing `run` callers (`design.md:182-186`):** Implement the retained `unbind_view` + `orderOut(nil)` behavior via a private `retained_backend` (mirroring `resident_backend` in `window/backend.odin`) or an AppKit-only helper in the retained driver rather than altering `ak_detach` for `appkit_backend`, and guard against nil `ns.view`/`ns.window` when a `Fake` backend is injected. Clear both `w.native_state.wake_event = nil` and `w.wake_ready = false` when the loop returns.
4. **Keep `window_frame_cycle` zero-overhead for non-retained callers (`design.md:164-171`):** Keep the disposition hook as a private field on `Window` initialized to `nil` in `window_begin` and populated only by `run_retained`, so `run`, `run_resident`, `window/replay`, and existing tests see unchanged behavior. Invoke `disposition` after recording the outcome (`window_fail` / `frame_deferral` / `frame_commit`) while `w.in_draw` and `w.depth > 0` are still active and `w.draw_depth == 0`.
5. **Strengthen native Metal resource verification in `consumer/main.odin` (`design.md:338-346`):** In the focus-neutral native macOS run under `MTL_DEBUG_LAYER=1`, consider creating a small real `MTLTexture` (or command buffer/device retain) on `renderer.device` in `init`, verifying `gpu.ready(renderer)` and `gpu.owns_texture(renderer, tex)` during `reconcile` and `release`, and releasing it in `release` before final teardown to exercise genuine renderer-dependent resource lifetime across the `Pending` boundary without stealing focus.
6. **Strict checkout immutability in `controls.py` (`design.md:347-354`, `verify.py:45,83`):** `verify.py` verifies `st_ino`, `st_ctime_ns`, and SHA-256 of `window/` and `metal/` before and after `controls.py`. Ensure `controls.py` copies the required source trees into its private evidence directory for clean, mutated, and restored builds and never modifies or touches any file under the checkout root.
