# Native backing scale fixture — implementation

Test-only opt-in fixture under `window/fixture`, built on the public
`window` API for macOS AppKit/Metal with Odin dev-2026-12. It places a
consumer's own live window on an attached display of the requested
backing scale (1 or 2), holds it at Ready for external capture, and
restores the exact original `NSWindow` frame before handing control
back. There is no contentsScale/drawableSize override, no private API,
no display-mode or defaults change, and no image resampling. The
consumer owns drawing, external capture and pixel assertions.

## Layout

| Path | Role |
| --- | --- |
| `window/fixture/policy/policy.odin` | Value-only production decisions shared by the adapter, replay and vectors: Lean `axis`/`fresh`/`ready`/`restored`, f64 decoding, rectangle/screen choice, Quint `transition`, and monotonic fence refresh. Imports no AppKit, Metal or window code. |
| `window/fixture/fixture.odin` | Public contract (`begin`, `observe_draw`, `poll`, `finish`, `cancel`, `close`, `install_tick`), lease/lifetime gates, deadlines, candidate handling and effect execution. |
| `window/fixture/native.odin` | Darwin adapter: literal-selector Objective-C sends for screens, window frame/backing, view hierarchy and drawable texture/presentation. All native pointers stay here and in the retained candidate/timer. |
| `window/fixture/replay/main.odin` | Typed-ITF Quint replay driving production `policy.transition` from `act` alone; `--directed` and `--negative` self-checks. |
| `window/fixture/vectors/main.odin` | Feeds the 14 input columns of each Lean row to the production predicates and prints the 17-column verdict rows. |
| `window/fixture/consumer/main.odin` | Independent real-window client (see below). |
| `window/fixture/controls.py` | Differential + mutation controls in an isolated staged copy. |
| `window/fixture/fixture_test.odin` | Pure policy/adapter-helper tests (no real window). |

Only `replay` imports `vendor/raven/quint-odin`. No production package
imports `fixture`; there are no dependency additions.

## Public contract

The caller supplies a stable zeroed `Fixture` per transaction, never
copied or reused while bound. Every operation takes `^Fixture` first
and a live borrowed `^window.Window`, and returns a `Report` by value:
phase, status, cause (the original outcome, surviving cleanup),
cleanup, requested scale, source (`Display`/`None`), observed screen
id, backing, point and pixel dimensions, revision, sequence, presented
time, GPU snapshot, verified flag, and explicit validity bits for
missing observations. `active` distinguishes an open lease from a
retryable no-lease rejection.

- `begin(f, w, scale)` — validate and snapshot first; move only this
  window (no animation, no size change) when the current screen does
  not already match, recording rollback responsibility before the
  setter and verifying by immediate readback plus later polls. Prefer
  the current screen; otherwise the first screen in enumeration order
  whose decoded backing equals the request, whose `visibleFrame`
  contains the integral centered frame, and which the target frame
  intersects no other screen (negative secondary origins are valid;
  mirroring/overlap rejects). Screen ids come from `NSScreenNumber`
  in `deviceDescription`. Unavailable gives `Unavailable` cause in
  Restoring with a fresh recovery presentation; setter/readback
  failure gives `Setup` rollback. Invalid numbers give `Invalid`,
  unsupported environments (spanning, mirrored, minimized,
  fullscreen, detached, manually scaled, inconsistent native values)
  give `Unsupported`; neither opens a lease. An unsettled initial GPU
  or unpublished metrics give retryable `Pending` with no lease.
  Begin must be called from a later main-loop turn if it precedes
  publication (the consumer waits for the first settled publication).
- `observe_draw(f, w, frame)` — call once at the end of a successful
  draw before returning true. Retains at most one candidate drawable:
  the view's `currentDrawable` whose texture exactly matches pass
  attachment 0 and the frame metrics, with copied tuple/revision/
  sequence/leg identity. Never moves the window during draw. During
  `Ready` a draw only latches invalidation; the next `poll`/`finish`
  outside draw drives the fault rollback.
- `poll(f, w)` — advance on main-loop turns outside drawing. Unresolved
  candidates (no candidate, unpresented, GPU unsettled, superseded)
  consume wall time only; a resolved sample is compared against the
  pre-sample high-water marks, then either reaches Ready/Restored or
  consumes one attempt and requests a fresh draw. Legs are bounded to
  three resolved samples and five seconds each, with a separate
  ten-second Ready hold. Cancellation during restore cannot reset the
  restore deadline.
- `finish(f, w)` — revalidate the held observation (candidate
  presentation, settled GPU, full native coherence, no intervening
  draw, hold unexpired), refresh fences from published metrics, then
  start restore. Incoherence drives fault rollback instead.
- `cancel(f, w)` — refresh fences, then rollback from Seeking/Held;
  rejected in Restoring.
- `close(f, w)` — call in `Hooks.close`. Invalidates the lease first,
  best-effort synchronous undo only on a still-attached live window,
  releases the candidate and tick timer, and returns `Closed` with
  `verified=false`. Idempotent and safe when `begin` never opened a
  lease or a terminal state (Restored/Restore_Failed) was reached; a
  stored Restored report keeps `verified=true` through close.

Gates, in order: nil fixture/window (`Owner`), main thread (`Thread`,
checked before any window dereference — the public window accessors do
not nil-check), reentrancy (`Busy`), copied-fixture self identity
(`Owner`), same-window token (`Owner`), phase (`Phase`). Rejections
have no effects and do not overwrite the stored terminal outcome. A
terminal report can be read by value without the window via
`close(f, nil)` (windowless terminal-report reads go through `close`;
`poll(f, nil)` rejects a nil window with `.Owner` and never returns
the stored terminal report). No `Frame`, pass, command buffer or screen pointer is
stored; the screen-number dictionary key is allocated once per
transaction, retained in the fixture, and released on terminal/close.
The candidate drawable is retained exactly once and released on
replacement, leg change, evidence, timeout, cancellation and close.

### Tick helper

`install_tick(f, w, cb, user) -> bool` installs a retained 20 ms
main-runloop timer whose block user-data is `f` itself. The trampoline
verifies the timer identity, creates an autorelease pool, calls
`poll(f, w)`, then invokes `cb(user, report)` on the main thread when
non-nil. It is idempotent, sets the fixture self-identity, and fails
closed (false, no move owned) before `begin` on any gate or allocation
failure. Pair it with `close(f, w)`, which invalidates the timer then
releases timer and block. Polling continues across a terminal Restored
so a following `begin` on the same fixture still receives ticks.

## Numeric fences

Exact integral points 1..8192, scale exactly 1 or 2, integer pixels
1..16384, all decoded in `policy` before conversion (NaN, infinities,
signed zero, negatives, fractions and out-of-range rejected; native
unsigned extents range-checked before narrowing; products checked in
u64). Published revisions are positive u64, sequences u32, no wrapping
or subtraction. At leg entry `baseRev` is the latest published
revision and `floorSeq` the latest submitted count. A sample must
strictly advance the sequence; when the required tuple differs from
the leg-entry publication the revision must strictly advance; a
different tuple at equal revision is incoherent (the
`conflictingRevisionTest` case). High-water marks rise after
comparison even on rejected resolved samples, and are refreshed from
published `Metrics` plus `gpu_snapshot` before every rollback
(finish/cancel/fault/timeout/setup). A saturated sequence fence fails
closed through the resulting fault/timeout path.

## Effect execution order

Policy effects are the Quint obligations (1 redraw, 2 move then
redraw, 3 restore then redraw, 4 release, 5 best-effort undo and
release). The adapter executes the move for effect 2 inside `begin`
(responsibility saved before the setter, readback determines
`applied`, redraw after the transition), and executes restore/undo
frames for effects 3/5 at the transition that produces them, each
followed by a redraw request except terminal undo during close. A
restore readback mismatch latches a fault driven on the next poll
(abort as `restore_failed` after a best-effort undo).

## Consumer and downstream handoff

`consumer/` opens a disposable ordinary 320x180 window via
`window.run` (activate true, so the disposable window is frontmost
and actually presented while evidence is sampled), installs the tick
in `init`, encodes
deterministic scale-tinted content in draw and forwards the frame,
then requests the actual scale first and the other scale second. At
Ready it records the presented candidate and calls `finish`. Per
request it prints requested/actual factors, source, points, pixels,
status, cause, revision, sequence, GPU counters and restoration; a
missing scale is printed as its own `fixture missing scale=...`
record and is never counted as presented. After orderly close, a
successful `window.run` result and a settled GPU it prints
`FIXTURE_CONSUMER_OK presented=N restored=1` exactly once, N counting
distinct witnessed Ready presentations.

For a downstream smoke test, replace the deterministic draw with the
consumer's own stable scene. At each Ready, capture that window's
content externally at native resolution, retain the original image,
dimensions, window/display identity and frame report, run consumer
assertions, and `finish` before the hold expires; discard invalidated
captures. Dual-scale acceptance requires both real 320x180 and
640x360 content images for this example size, matching reports,
successful assertions and verified restores. A one-scale protocol pass
(the marker with `presented=1` on a single-scale host) leaves
dual-scale acceptance outstanding.

## Unsupported configurations

Fractional point layouts or scales other than 1/2, windows spanning
or contained by multiple (mirrored) screens, minimized/fullscreen/
detached windows, manually scaled views, wrapper hierarchies
where the MTK view is not a descendant of the content view, more than
16 attached screens, non-finite or signed-zero frame coordinates, and
any drawable/presentation evidence the platform does not expose fail
closed (`Invalid`/`Unsupported` at begin, retry/timeout/fault in a
leg, `Restore_Failed`/`Closed` unverified on cleanup failure). No
private API, resampling, fabricated presentation, unconditional pass
or skip exists anywhere in the fixture.

## Evidence

`verify.py` (Riela verify step) runs: the Raven Lean proof audit and
Quint check; the package dependency closure for `consumer`; `odin
test window/fixture` and `odin test window` at `-vet -o:none` and
`-o:speed`; the consumer at both modes requiring the marker; Raven
Quint replay (`safe`, 100 traces, length 60, seed 12345) through
`replay/`; and `controls.py` (clean differential, three isolated
mutations — pixel equality, saved frame equality, strict sequence
freshness — with pinned mismatch keys, restored pass, unchanged
inputs). Logs and binaries stay under `.raven`. Model evidence
(Lean predicates, Quint safety/replay) and native evidence (adapter
coherence, presentation attribution, frame equality, the consumer's
real-window run) are reported separately; no generated bindings or
extraction claim is made. Transient logs are kept under `.raven`, not
in the source tree (the pre-existing `design-check.log` from the
design step was left untouched).

This implementation step used file tools only; executable results are
those of the separate Riela verify step and its log
(`.raven/window-fixture-verify.log`), pending at handoff.

Retry correction: the first verify run failed at the `deps.py` gate
with Odin syntax errors in `policy/policy.odin` — four parenthesized
predicates (`fresh`, `ready`, `rect_finite`, `rect_contains`) ended
line lists with a dangling `&&` before the closing `)`. The trailing
operators were removed (predicates unchanged), and the missing
`import "base:runtime"` for the tick trampoline's
`runtime.default_context()` was added to `fixture.odin`. The
`controls.py` mutation snippets are unaffected (each still occurs
exactly once in `policy.odin`). No design, proof, Quint, or workflow
inputs were changed. Executable results remain those of the next
Riela verify run, pending at this handoff.

Second retry correction (from `.raven/window-fixture-verify.log`,
second run): the `deps.py` consumer build failed because
`intrinsics.objc_send` requires a constant selector string while the
generic `send_*` helpers in `native.odin` passed a `cstring` variable
(6 errors), and the consumer `App` field named `fx` shadowed the
`fx` package import (illegal declaration cycle, cascading type
errors), and its `begin` status switch used a `default:` label Odin
does not accept. Fixes: per-selector literal-send helpers in
`native.odin` (same selectors, nil-guards preserved), the consumer
field renamed `fixture` with all uses updated, and the switch's
default replaced by the explicit remaining status cases. No design,
proof, Quint, policy, or workflow inputs were changed; the
`controls.py` mutation snippets are unaffected. Executable results
remain those of the next Riela verify run, pending at this handoff.

Third retry: the complete second-run log tail was re-checked
(`exit 1`, FAIL at the `deps.py` gate; Lean prove and Quint check
exit 0) and every error in it is addressed above. A static audit of
the remaining packages (`fixture_test.odin`, `replay/`, `vectors/`,
`consumer/`) against the repo's working patterns found one further
hardening item: `vectors/main.odin` called `os.read_entire_file`
without an allocator and `strings.split` without the temp allocator
every other caller passes explicitly; both calls now pass them
explicitly. No other unaddressed compile errors were found by the
audit (driver API signatures, counting-allocator shape, arena and
tracking-allocator usage, exhaustive switches, and import usage all
match compiling code in `window/`, `gputest/`, and
`vendor/raven/quint-odin`). This step ran no shell commands, so all
executable results — `deps.py`, `odin test` fixture and window at
`-vet -o:none`/`-o:speed`, consumer runs, Quint replay, and
`controls.py` — remain pending the separate Riela verify step and
its complete log at `.raven/window-fixture-verify.log`; pending is
not a pass.

Fifth retry correction (from the fourth-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check and the
`deps.py` consumer closure all exit 0; `odin test window/fixture
-vet -o:none` fails to compile `fixture_test.odin`): three test-only
compile defects fixed — `pol.choose_screen` returns three values, so
`allocation_failure_paths` now binds `_, _, scr_ok`; the second
`decode_published` calls in each loop body of
`decode_published_counterexamples` used fresh names (`got3`/`got4`)
instead of redeclaring `got`; and `adapter_pure_helpers` now reads
the actual `Obs` field names (`backing_ok`, `revision_ok`,
`points_ok`, `pixels_ok`, `seq_ok`, `screen_ok`) rather than the
`Report`-style `*_valid` names. No production, policy, design, proof,
Quint, consumer or workflow inputs were changed. Executable results
remain those of the next Riela verify run, pending at this handoff;
pending is not a pass.

Fourth retry correction (from the third-run `odin test window/fixture`
failure at `-vet -o:none`): a static audit of the added tests found
the flaw in `allocation_failure_paths`. Its fixed-arena exhaustion
assertions assumed an oversized arena allocation refuses, but
`mem.Arena` falls back to its backup allocator — the restored default
allocator at that point in the test — so the third allocation succeeds
and the `p3 == nil` expectation fails. The arena block was removed
(the counting-allocator probe in the same test is the allocation
refusal proof; production paths allocate nothing either way). The
same audit hardened `bad.seq = max(u32)` in `scalar_contract` to an
explicit `u64(max(u32))` conversion. No production, policy, design,
proof, Quint, consumer or workflow inputs were changed. Executable
results remain those of the next Riela verify run, pending at this
handoff; pending is not a pass.

Sixth retry correction (from the fifth-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check and the
`deps.py` consumer closure exit 0; `odin test window/fixture
-vet -o:none` runs 49 tests with exactly 2 failures, exit 1):
`decode_adversarial` expected `decode_pixels_f64` to reject 8193,
but 8193 is a valid pixel axis (1..16384) — only point axes stop at
8192 — and `geometry_property_sweep` compared `rects_intersect`
against positive-overlap arithmetic over inner sizes that could be
zero, where the production inequality chain returns true for a
zero-size rect strictly inside another (overlap length zero). Both
were test-only oracle defects in `fixture_test.odin`: 8193 is now
asserted accepted for pixels and rejected for points (16385 rejected
for pixels), and the sweep generates positive inner sizes 1..500
(zero-size behaviour remains pinned in `rect_counterexamples`).
Production `policy.odin` was already correct on both points and is
unchanged, as are design, proof, Quint, consumer and workflow
inputs; the `controls.py` mutation snippets are unaffected. This
step used file tools only (no shell), so executable results remain
those of the next Riela verify run — `odin test` at `-o:none` and
`-o:speed`, consumer runs, Quint replay and `controls.py` — pending
at this handoff; pending is not a pass.

Seventh retry correction (from the sixth-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check, the
`deps.py` consumer closure, `odin test window/fixture` (53 tests)
and `odin test window` (224 tests) at `-o:none` all exit 0; the
consumer at `-o:none` exits 1 with `begin(2) rejected status
Unsupported` and `presented=0`): two adapter coherence conditions
that the immutable design does not impose were rejecting or would
have rejected a legitimate live window, and both are removed.
First, occlusion: `begin` and sample coherence rejected any window
whose `occlusionState` Visible bit was clear, but the design
rejects only non-visible (`isVisible` false), minimized,
fullscreen, detached and spanning windows. A freshly fronted or
partially covered disposable window can transiently or
legitimately report a clear occlusion bit while its drawable
presents normally, so occlusion is now recorded only as a
diagnostic bit and visibility means `isVisible`. Second,
visible-frame containment: sample coherence required the window
frame to lie inside the expected screen's `visibleFrame`, but the
consumer's ordinary window sits at the screen origin and can
legitimately extend under the Dock or menu bar. Placement equality
against the expected frame already encodes containment for a
chosen target (whose centered target was required inside
`visibleFrame` at selection), so the redundant check is removed
and the original frame needs only to lie fully on its one display,
as `begin` already verifies. The consumer now opens its disposable
window with `activate = true` so the window is frontmost and
actually presented while evidence is sampled. Reports gain
`begin_diag` (branch/bitmask identifying the exact `begin`
rejection site, including an informational occlusion bit) and
`sample_diag` (bitmask of failed coherence sub-checks from the
last resolved sample, 2048 for a vanished expected screen); the
consumer prints both plus the published metrics on rejection, and
`report_mapping` pins their propagation through `build_report`.
No policy, design, proof, Quint or workflow inputs were changed;
the `controls.py` mutation snippets are unaffected. This step used
file tools only, so all executable results remain those of the
next Riela verify run, pending at this handoff; pending is not a
pass.

Eighth retry correction (from the seventh-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check, the
`deps.py` consumer closure, `odin test window/fixture` (57 tests)
and `odin test window` (224 tests) at `-o:none` and `-o:speed`,
and both consumer runs all exit 0 with `FIXTURE_CONSUMER_OK
presented=1 restored=1`; only the Quint replay gate fails, exit 1,
before any trace replays): the replay runner does not compile —
`window/fixture/replay/main.odin` lines 409 and 423 pass bare string
literals (`"begin"`, `"pending"`) to `q.Record_Field.value`, and
`quint_odin.Value` is a union of both `string` and the distinct
`Big_Int`, so the untyped literals are ambiguous conversions. Both
literals now carry an explicit typed conversion (`string("begin")`,
`string("pending")`), exactly as the adjacent `q.Big_Int("2")`
literals already do; the negative-test record is otherwise
unchanged and still fails decoding closed on the missing `px`
field. A static audit of the replay against `scale.qnt` found no
further divergence: policy `transition`/`observe`/`rollback`/
`abort_run` branch order, high-water updates and effect selection
match the model step for step, the directed expectations in
`replay/main.odin` match the six Quint runs, and the decode ranges
cover every value the model can emit. No design, proof, Quint,
policy, consumer or workflow inputs were changed; the
`controls.py` mutation snippets are unaffected. No executable
check was run in this step, so the Quint replay (`safe`, 100
traces, length 60, seed 12345) and `controls.py` — which also
builds this runner at `-vet` and runs `--directed`/`--negative` —
remain pending the next Riela verify run at this handoff; pending
is not a pass.

Ninth retry correction (from the eighth-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check, the
`deps.py` closure, both unit suites at `-o:none`, and the Quint
replay fix pass; the consumer at `-o:none` exits 1 with
`presented=0` — the first (actual-scale, no-move) transaction ends
`Restored cause=Timeout`, the second correctly reports the other
scale `Unavailable` with verified recovery): the consumer began its
first transaction at the first settled publication, which can still
be inside the freshly fronted window's initial layout settling, so
early seek samples are superseded or incoherent and the immutable
three-sample/five-second leg budget expires before a resolved
sample can reach Ready, while the later restore leg (after settling)
verifies normally. The consumer now waits for 25 consecutive
settled ticks at an unchanged publication revision (about 500 ms)
before calling `begin`, for either transaction; begin itself still
validates the full native snapshot. The per-request record now also
prints `sample_diag`/`begin_diag`, and each rejected resolved
sample (`Retry`) is logged with its coherence bits, so any future
timeout rollback is diagnosable from the log alone. No fixture
policy, design, proof, Quint or workflow inputs were changed; the
`controls.py` mutation snippets are unaffected. A local foreground
attempt in this worker sandbox could not produce executable
evidence: the full `verify.py` run fails writing the `.raven` home
outside the sandbox writable roots, and a direct sandboxed consumer
run exits 1 with `Renderer (stage device: no Metal device
available)` and `presented=0` (log kept at
`/tmp/fixture-consumer-run/consumer.log` in that sandbox), which is
an environment refusal, not a pass or a fixture result. All
executable results therefore remain those of the next Riela verify
run, pending at this handoff; pending is not a pass.

Tenth retry correction (from the ninth-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check, the
`deps.py` closure, both unit suites and both consumer runs at
`-o:none`/`-o:speed`, and the Quint replay all exit 0; only the
`controls.py` gate fails, exit 1, at its first step with the
controls log showing `lean-vectors: exit 1` / `FAIL lean --run
failed` and the per-step log reading `error: no default toolchain
configured` from the elan shim): `controls.py` staged only
`window/fixture` plus a `vendor` symlink, so its inner
`mise exec` runs in the staged tree found no `mise.toml`, activated
no pinned tools, and bare `lean` resolved to the ambient elan shim
with no default toolchain. `controls.py` now resolves the pinned
`lean` and `odin` executables with `mise which <tool>` in the
checkout root (the established `window/retirement` controls
pattern), failing closed if either resolution is missing or
non-executable, and runs every staged-tree command by absolute
path directly with no nested `mise exec` — an earlier variant that
copied `mise.toml` into the staged tree was rejected during local
testing because nested `mise exec` there needs mise
config-trust handling in the staged tree. No production, policy,
design, proof, Quint, consumer or workflow inputs were changed;
the mutation snippets still occur exactly once each in
`policy.odin`. A local foreground run of `controls.py` then
passed end to end (exit 0, `FIXTURE_CONTROLS_OK` printed once:
clean differential over 42 keys, replay `--directed`/`--negative`,
three mutants rejected with 12/3/2 pinned mismatches, restored
clean pass, inputs unchanged; evidence logs under the run's
private evidence directory). The full `verify.py` gate itself
could not complete in this worker sandbox — it fails writing the
`.raven` home outside the sandbox writable roots before any
fixture check — so the full-gate result remains that of the next
Riela verify run, whose previous run passed every other gate;
pending is not a pass for that gate.

Review correction (six blocking findings against the design review):
(1) `policy.observe` now builds the scalar `Sample` from the
pre-sample high-water marks (folding the `lastRev`/`lastScale` check
and non-negative bounds into coherence) and decides solely through
`ready`/`restored`, so the three `controls.py` mutations change
production transition behavior; `controls.py` additionally requires
each mutant to make `replay --directed` reject. (2) `apply_result`
maps the policy status on `Release`/`Undo_Release` instead of
hardcoding a verified restore, latches a restore fault on a nil or
mismatched readback, and guards the undo `set_frame` with an
attached-window check — an unmoved restore failure now reports
`Restore_Failed` with `verified=false`. (3) A resolved candidate is
released immediately when consumed (`Retry` and `Ready`); at `Ready`
its seq/tuple/revision/leg/presented-time are kept by value (`held_*`)
for hold/finish revalidation instead of retaining the drawable.
(4) Native guards: `MTKView.autoResizeDrawable` is queried
(`responds`-guarded), saved as part of the automatic sizing state
(the window-owned MTKView default is `true`, so the value itself is
accepted and required unchanged on every leg; manually scaled views
whose sizes disagree are rejected by the exact size checks),
`backing_size` and exact
axis consistency are checked in `begin` and `resolve_sample`,
`presentedTime` is `responds`-guarded and a newly captured drawable
must be initially unpresented (a later review correction below
tightens `autoResizeDrawable` to required-enabled; see the final
correction section), partial setup refreshes fences before
rollback, `begin` validates scale/generation before any reset,
generation increment, or key retention (and fails closed on
changed-at-`max(u64)` revision), `resolve_sample` fails closed on
truncated enumeration and changed point dimensions, `close` drives
the policy Close transition and drops lease/tick before the undo
frame, and `install_tick` rejects a mismatched active window.
(5) The consumer counts a presentation only after a verified
`Restored` with cause `Complete`, requires `finish` to return
`Restoring`/`Complete`, and requires the actual scale to end
`Complete` and the other scale to end `Complete` (counted) or
`Unavailable` (missing, uncounted). (6) A package-private ops seam
(`Ops`, nil = production Darwin op) with fake test operations
recording ordered effects and retain/release balance, injected
main-thread verdicts and an injected monotonic clock drives six new
deterministic adapter tests covering the design's lifecycle and
fault scenarios on any test runner thread (see `tests.md`); real
main-thread branches in older tests remain thread-branched, but every
gate verdict they name is now also executed deterministically under
the verify gate's default multi-threaded runner. The leftover
`window/fixture/design-check.log` still needs removal by the
coordinator (this step has no file-deletion tool); `controls.py`
already excludes `*.log` when staging its isolated copy. This step
used file tools only (no shell), so all executable results — Lean
prove, Quint check, `deps.py`, `odin test` fixture/window at both
optimizations, consumer runs, Quint replay, and `controls.py`
including the new mutant-replay rejection — remain those of the next
Riela verify run at this handoff; pending is not a pass.

Review-retry correction (from the eleventh-run log at
`.raven/window-fixture-verify.log`: Lean prove, Quint check and the
`deps.py` closure exit 0; `odin test window/fixture` fails 3 of 80
tests — the moved-scale adapter lifecycle, the unmoved-restore-failure
test, and the vanished-restore-readback test): the fake helper
`fw_present_draw` published the live tuple and texture extent only
after `observe_draw`, so `observe_draw` correctly rejected every
moved-scale draw on texture-extent mismatch (320x180 retained extent
against 640x360 frame pixels) and no candidate was ever captured;
the helper now publishes before the draw, as a real draw at the new
scale would, after which the traced moved lifecycle, retry-release
exhaustion and latched restore fault follow the pinned verdicts.
`begin` is also hardened to the design's validate-before-changing-
anything rule in full: all validation now reads into locals
(diagnostics in a local `diag`) and every pre-lease failure returns
through the pure `begin_fail` report, so no `reset_txn`, generation
increment, key retention or prior-terminal-report overwrite can
happen unless validation succeeds and the lease opens (`adapter_
begin_guards` pins the preservation for an axis validation failure).
The leftover `window/fixture/design-check.log` still needs removal
by the coordinator (no file-deletion tool in this step). File tools
only again: all executable results are pending the next Riela verify
run; pending is not a pass.

Final review correction (three blocking findings in
`window/fixture/review.md`): (1) Manually scaled views are now
rejected before any lease opens: `begin` requires
`snap.auto_ok && snap.auto_resize` (diag bit 1024, `.Unsupported`, no
generation/key/move, prior terminal report preserved),
`resolve_sample` coherence (`ok64`) and the `original` predicate
likewise require `auto_resize` enabled and unchanged, and the fake
world's healthy default is `auto_resize = true` (the window-owned
MTKView default). This supersedes the earlier "(4) Native guards"
wording above, under which the queried value itself was accepted.
`adapter_begin_guards`, `begin_validation_preservation_matrix` and
`allocation_failure_begin_preservation_and_cross_decode` pin the
rejection at begin (same-scale and moved), the preservation, and the
mid-leg true->false incoherence. (2) Every declaration in
`native.odin` and every non-public declaration in `fixture.odin`
(including the `Ops`/`Obs`/`Sample_Outcome` seam, the `f_*` dispatch,
internal helpers and the tick trampoline) is now `@(private)`;
only the public contract (`Status`, `Cleanup`, `Source`, `Report`,
`Fixture`, `begin`, `observe_draw`, `poll`, `finish`, `cancel`,
`close`, `install_tick`) is exported, and the consumer names only
that contract. (3) The `design.md:207-211` cases omitted before are
now covered deterministically through the ops seam and at policy
level (90 tests total): a full 2x->1x->2x round trip in both
`policy_reverse_direction_2x_to_1x_to_2x` and
`adapter_reverse_direction_2x_to_1x_to_2x` (exact 320x180 at Ready,
exact 640x360 at Restored, ordered move/redraw effects, balanced
retains), wrong `pixel_h` on seek and restore
(`adapter_wrong_pixel_h_seek_and_restore`), changed origin x/y and
changed screen with both screens attached on seek and restore
(`adapter_changed_origin_and_screen`, diag bits 256/128), and
repeated stale revisions and sequences across
`observe_draw`+`poll` (`adapter_repeated_stale_revision_and_sequence`).
Non-blocking items also fixed: the premature pre-validation
`f.self = f` write in `begin` is removed (self identity is set only
after validation passes, at lease open), `controls.py` now requires
mutant `replay --directed` rejection to exit exactly 1 (crash, usage
or other exits are not intended rejections), the replay diagnostic
format string is `"directed check failed: %s"`, and the gates
paragraph above now documents that windowless terminal-report reads
go through `close(f, nil)` because `poll(f, nil)` rejects nil with
`.Owner`. The leftover `window/fixture/design-check.log` has been
removed from the source tree.

Measured results on this corrected code (worker sandbox, evidence
directory `/tmp/fixture-verify.j1Gl8bE8`): `odin test window/fixture`
passes all 90 tests at `-vet -o:none` and `-vet -o:speed`
(`ODIN_TEST_RANDOM_SEED=12345`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`);
the consumer builds at `-vet` under both optimizations (proving the
privatized seam leaves the public contract sufficient);
`raven quint check` exits 0; and `controls.py` exits 0 with
`FIXTURE_CONTROLS_OK` once (clean 42-key differential, each mutant
rejected by `replay --directed` at exit 1, restored pass, inputs
unchanged). The remaining gates could not execute inside the worker
sandbox and are recorded here as environment refusals, not passes:
the Raven Lean audit and Quint replay cannot create their private /
trace directories under `.raven`, `deps.py` cannot create its
temporary directory under `.raven`, the sandboxed consumer run
reports `no Metal device available`, and the inline `window` test
run fails its Metal-backed backdrop tests at renderer init. Those
exact checks last passed unsandboxed in the coordinator run logged
at `.raven/window-fixture-verify.log` (Lean prove, Quint check,
`deps.py` closure, 224 `window` tests and both consumer runs at
`-o:none`/`-o:speed`, Quint replay 100 traces, controls) on the
pre-correction code; the full Riela verify run on this corrected
code remains the terminal evidence for those items and is pending
at this handoff — pending is not a pass for them.

## One geometry evaluator

`match_geometry` is the only place `begin` and `resolve_sample` decode the
snapshot's backing scale, bounds, drawable and the backing-converted size.
It takes values and returns four agreements with a published tuple. Each
phase keeps its own bits (begin 1, 2, 4, 256; sample 2, 4, 8, 16), and each
still reads the backing size once per attempt. `geometry_test.odin` pins the
bits for begin, seek, hold and restore. The unit tests run under
`verify:unattended-window`.
