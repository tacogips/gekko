# Pixel pass implementation — retry addressing review.md findings

Scope: the four blocking gaps in [review.md](review.md). Core implementation, PassLifetime
proofs/vectors, Quint/replay, the 256-scene matrix, benchmark, and parent regressions from
the previous run are preserved unchanged.

## 1. Native/private-seam tests

[pixel_buffer/scoped_pass.odin](../scoped_pass.odin) gained private seams gated on
`PIXEL_BUFFER_PASS_SEAMS` (same convention as the existing draw seam):

- Opening faults: `pass_open_nil_descriptor` (`.Encoding`, 0 ends),
  `pass_open_attachment_mismatch` (`.Target`, 0 ends), `pass_open_nil_encoder`
  (`.Encoding`, 0 ends), `pass_open_foreign_encoder` (`.Device`, exactly 1 end of the
  real begun encoder). Body is never invoked, the serial is burned, and a fresh higher
  serial then succeeds on the same command.
- `pass_native_observations` counts native-observation entries (open preflight, paint
  command-status read). Capability rejections (copied cell, stale ID, nil/foreign
  renderer) are asserted to leave it unchanged in
  `pass_capability_zero_case`; a successful paint increments it.
- `pass_paint_command_not_ready` injects the paint command-phase observation so
  empty-parent precedence (`.Phase` before skip, nil painter `.Input` before skip,
  bad ticket `.Owner` before skip) is exercised through real `with_pass`.
- `pass_force_observe_device` injects the foreign-encoder observation in `pass_draw`;
  combined with an empty clip it still returns `.Device` with no draw request, draw
  call, or command retain, prior Bound sibling intact and the failed ticket Ready.
- Source/target aliasing: the simultaneous-fault case also probes a pass whose target
  is replaced (private state) by the lease texture itself; rejected `.Target` before
  any draw. Note the extent/`check_overlay` rows precede the alias row in
  `observe_draw`, so this asserts the aliased configuration is rejected with `.Target`;
  it does not isolate the alias comparison from those earlier rows.
- Exit-only damage through real `with_pass`: painter damaging the cell (then a second
  paint is `.Stale`), painter nil-ing `renderer.queue` (body exit `.Owner`), malformed
  raw paint byte 23 (`.Input`), malformed raw body byte 255 (`.Input`).
- `pre_issue_sibling` now paints between the successful draw and the failing draw with
  a painter that performs no viewport/scissor setup, then commits and reads back real
  pixels: exactly the parent box is green, outside is the untouched clear. (A paint
  after the failing draw cannot run: the sticky first error bars later children by
  design, so restoration after the failing draw is proven by the clean single end,
  counters, and the inter-draw painter evidence.)
- Serial exhaustion last in the isolated process: serial `max(u64)` succeeds, the next
  reservation is `.Exhausted` with zero native observations and no wrap.

[pixel_buffer/pass_test.odin](../pass_test.odin) prints one `PASS_CASE` line per named
case in the order `check.py:PRIVATE_CASES` audits (10 cases).

Public consumer ([readback/main.odin](readback/main.odin)) modes 5–7:

- Mode 5: joined worker thread calling `with_pass`/`paint_in_pass`/`draw_region_in_pass`
  while main holds a live borrow (all `.Owner`, scope intact); legacy
  `acquire`/`draw`/`draw_region` on the same pool and a second pool, and
  `destroy(second pool)`, all `.Busy` inside the pass; CoreVideo release-callback
  reentry into `with_pass` is `.Busy`; custom pool allocator reentry during `init` is
  `.Busy`; visible draw then early `.Input` return, Bound sibling discarded and
  cancelled cleanly (`command_released` +1).
- Mode 6: foreign same-device renderer rejected `.Device` by `with_pass` (wrong queue)
  and `.Owner` by `paint_in_pass`; incompatible real targets (wrong format, missing
  `.RenderTarget`, `.Memoryless`, multisample, 2D-array, texture view with
  `parentTexture != nil`, mismatched `options.pixels`) rejected `.Target`; completed
  command via `gt.with_completed_command` rejected `.Phase` by `with_pass` (and the
  expired borrow `.Closed` by `paint_in_pass`); then a normal mixed pass, commit, wait.
- Mode 7: replaced pool (destroy + re-init at the same address): visible draw on the
  new ticket, then the pre-replacement ticket rejected `.Owner` before its empty clip
  can skip; early return, discard + cancel releases the retained command.
- Post-teardown probe in `main`: after pool/renderer/command teardown, saved
  `(cell, id)` yields `.Closed` without following freed owners.

Fixture totals updated analytically for the three added modes (+3 `gt.begin` commands,
+1 committed/readback command, +3 scoped begins/ends):
`commands=265 setup=256 readback=261 importer=521`, 9 scopes, 4 discarded commands.
`native_controls.py` and its unit test pin the same strings.

## 2. ScopedClip Lean precedence and differential vectors

[ScopedClip.lean](ScopedClip.lean) now defines `gateCode`, `extentBad`, and
`scopedCode` mirroring `prepare_scoped_region` precedence
(Closed > ticket_gate Owner/Stale/Duplicate > Phase > supplied preflight > extent >
orientation > dimensions > overflow > skip) with 16 theorems: one ordering theorem per
adjacent pair (plus closed/owner/stale/dup/phase wins over all later rows), and extent
boundary theorems (far-edge empty valid, zero/oversize/inverted invalid, boundary valid).
`check.py` run_lean now also runs `audit_axioms.py defs` on both Lean modules.

Differential vectors: [lifetime/scoped_clip_vector/main.odin](lifetime/scoped_clip_vector/main.odin)
(638 cases: gate×preflight×orientation, extent×parent, orientation×dims/overflow,
visibility×parent, 200 seeded LCG) vs the independent Lean model in
[lifetime/OracleScopedClip.lean](lifetime/OracleScopedClip.lean), compared field-by-field
(status, visibility, rect) in debug and speed by the new
[lifetime/verify_scoped_clip.py](lifetime/verify_scoped_clip.py), wired into the
`vectors` stage. Slot-limit cases (0/1/16/17, out-of-range u32 tickets) remain covered
by the decisions unit tests and the PassLifetime grid; the differential grid's ticket
variants are closed/owner/stale/duplicate/bound/ready.

## 3. check.py exact counts, gpu tests, Python suites

- `declared_test_count()` counts unconditional `@(test)` declarations per package;
  `run_mode` requires `Finished <declared> tests` exactly for `pixel_buffer/decisions`
  (47) and for the newly executed `gpu` package (1, debug and speed, Metal validation
  on). Silently dropped/skipped tests now fail the pattern.
- New `python` runner executes the 9 verdict-parser suites via unittest discover:
  84 tests under `pixel_buffer/pass` and 24 under `pixel_buffer/pass/lifetime`
  (108 total), with exact `Ran N tests` + `OK` patterns.
- `run_scoped_random` seeds corrected to 41/73 (test expectation updated).

## 4. Temporary-directory isolation

- `check.py` resolves `scripts/odin_paths.py` at startup and points
  `TMPDIR`/`TMP`/`TEMP` at one private `run.*` directory, removed on exit
  (evidence-local fallback only if the build root is unwritable in the sandbox).
- Lifetime sub-runners (`verify.py`, `verify_traces.py`, `verify_dual.py`,
  `verify_pool.py`, `verify_scoped.py`, `verify_scoped_dual.py`,
  `verify_scoped_clip.py`) and `native_controls.py` isolate the same way; work
  directories go under `GEKKO_PASS_EVIDENCE` when set, else `.raven` as before.
- `verify.py` builds the unoptimized vector binary with `-debug` instead of `-o:none`;
  printed label and `check.py` patterns updated (`debug 48300 ...`).

## Local verification (sandbox: Metal device unavailable)

Observed in this worker (exit 0 unless noted):

- `odin test pixel_buffer/decisions` debug: `Finished 47 tests ... successful`.
- `odin test pixel_buffer` seams-off `test_pass_private`: `Finished 1 test ... successful`.
- Seams-on private test and `odin test gpu`: compile clean under
  `-vet -strict-style -warnings-as-errors`; runtime stops at
  `gt.init Unavailable` / `no Metal device available` (sandbox GPU denial, expected).
- `verify_scoped_clip.py`: `debug 638 scoped-clip vectors matched`,
  `speed 638 scoped-clip vectors matched` (run with a writable `ODIN_BUILD_ROOT`
  override inside the sandbox only; the script defaults to the checkout root).
- `verify.py`: `debug 48300 lifetime vectors matched`, `speed 48300 ...`,
  retained-end mutation detected and restored.
- `raven lean prove ScopedClip.lean`: axiom audit ok (62 declarations, 55 theorems);
  `audit_axioms.py defs ScopedClip.lean`: definition audit ok.
- Python suites: `Ran 84 tests OK` and `Ran 24 tests OK` (108 total).
- Readback consumer builds clean in debug and speed (`-vet -strict-style
  -warnings-as-errors -define:PIXEL_BUFFER_COUNTERS=true`); execution requires Metal
  and is left to the command verification node, as are the seams-on private cases,
  `gpu` test execution, pristine/mutant native controls, and the full
  `pixel_buffer/pass/check.py` integrated evidence run.

## 5. Retry: private-case state restoration (from `.raven/pixel-pass-check.log`)

The integrated run in `.raven/pixel-pass.se_b0eb4/` passed provenance, lean,
vectors, quint, all witness/random stages, replay and python, then failed the
`debug` stage: `pre_issue_sibling` passed, but every later private case failed
its first `with_pass` expectation (`pass_opening_failure_cases`,
`pass_capability_zero_case`, `pass_exit_damage_cases`, `pass_empty_parent_case`,
`pass_simultaneous_case`, `pass_serial_exhaustion_case`).

Root cause in [pass_test.odin](../pass_test.odin): the scalar admission section
overwrote the globals with synthetic `pass_state = {phase = .Body, ...}` and
restored the saved Idle state only via a `defer` at the end of
`test_pass_private`. The real `with_pass` cases therefore ran with
`phase == .Body`, so `dec.pass_reserve` rejected each with `.Busy` before any
native work. Fix: restore `pass_state = saved`, `pass_cell = 0`, `scope = {}`
immediately after the scalar section, before the real cases; the synthetic
state is no longer live across them.

The simultaneous-failure case now scopes its two leases and command
together. The deferred discard runs before either checked cancellation,
including on early returns. The alias probe starts after both tickets
have retired. The case no longer cancels the first lease twice.

All other cases and the readback modes 5–7 were re-audited statically against
`dec.pass_reserve`/`pass_admit`/`apply_cancel` and the pool guards; no further
changes were needed. Execution (seams-on private cases in debug and speed,
native readback, controls, benchmark, parent region) remains with the
independent verify command; no acceptance gate was weakened.

## 6. Retry: deps stage — native imports isolated to the source fixture

The next integrated run (`.raven/pixel-pass.p46pfyv0/`) passed provenance,
lean, vectors, quint (all witness/random stages), replay, python, debug and
speed, then failed `deps`: `boundaries.py:check_imports` raised
`native import outside source fixture: pixel_buffer/pass/readback/main.odin`.
Mode 6 had added a direct `vendor:darwin/Metal` import to the public consumer,
which the design forbids for clients (native construction belongs in the test
fixture, as with the existing CoreVideo/`source.odin` isolation).

Fix, preserving every mode 5–7 assertion and all fixture totals:

- [readback/source.odin](readback/source.odin) (the exempt fixture) now owns
  `bad_target(r, kind)` (kind 0 wrong format, 1 missing `.RenderTarget`,
  2 `.Memoryless`, 3 multisample, 4 2D-array, 5 plain view parent) and
  `bad_target_view(r)` returning a texture view plus its parent, using the
  single `vendor:darwin/Metal` import there.
- [readback/main.odin](readback/main.odin) drops the Metal import and the
  selector calls; mode 6 loops kinds 0–4 asserting `.Target` from
  `with_pass`, then asserts `.Target` for the view and releases both handles.
  No other consumer file imports native packages (`probe`, `benchmark/main`
  were already clean; their fixtures use their own `source.odin`).

Lifetime state was re-inspected before this visit: `pool.qnt` already models
the full pool transitions (init rollback, acquire failure classes, draw/skip,
poll/cancel retirement, destroy, capacity and epoch/generation exhaustion,
foreign/identity/reentry rejection) and `pool_replay` replays every Quint
trace through the production `pixel_buffer/decisions` transitions in both
builds; the fresh run above passed the quint and replay stages, so no model
change was needed and none was made.

Local checks this visit (Metal execution left to the verify node):

- `check_imports()` from [boundaries.py](boundaries.py): OK.
- Readback consumer builds clean in debug and `-o:speed` with
  `-vet -strict-style -warnings-as-errors -define:PIXEL_BUFFER_COUNTERS=true`
  under the checkout build root from `scripts/odin_paths.py` (session TMPDIR
  sandbox fallback only).

No gate was weakened: the boundary rule, fixture totals
(`commands=265 setup=256 readback=261 importer=521`, 9 scopes, 4 discarded),
and all stage expectations are unchanged.

## 7. Retry: five review findings (weak oracles, coverage, temp cleanup)

This visit fixes the five blocking findings in [review.md](review.md).
Earlier sections' claims about `pass_force_observe_device`, the lease-texture
alias probe, and scoped-clip slot coverage are superseded by this section.

1. **Exit damage and capability zero-observation** ([pass_test.odin](../pass_test.odin)):
   `damage_body` mode 3 now returns raw byte `255` directly after an `.Ok`
   child, so `pass_body_exit` normalization is the rejecting check (the old
   path latched `.Input` in the child first). New mode 4 is exit-only cell
   damage: the zeroing painter returns `.Ok`, the body returns `.Ok` with no
   further child, and only `pass_body_exit` cell integrity rejects (`.Stale`);
   mode 0 remains the admission-time variant. `pass_capability_zero_case`
   additionally probes synthetic `Idle` (`.Closed`) and non-`Body`
   (`Opening`/`Painting`/`Drawing`/`Closing`, `.Busy`) phases with paint and
   draw, a second-fixture foreign non-nil renderer for paint and draw, all
   asserting `pass_native_observations` unchanged; synthetic state is
   restored before the real pass.
2. **Observe seams and aliasing**: `pass_force_observe_device` is deleted.
   `pass_obs_device`/`pass_obs_phase`/`pass_obs_target` ([scoped_pass.odin](../scoped_pass.odin))
   are folded into the device/phase/extent predicates inside `observe_draw`
   ([pool.odin](../pool.odin)), so reordering those rows changes the result.
   `pass_simultaneous_case` runs three fresh passes (all faults → `.Device`
   with a Bound sibling intact; phase+target → `.Phase`; target → `.Target`),
   each with an empty clip to prove precedence over skip. Aliasing now uses
   `alias_target`: a `.RenderTarget` texture created with
   `newTextureWithDescriptor_iosurface_plane` on the Direct lease's IOSurface.
   The body asserts `check_overlay == .None`, distinct texture pointer, and
   equal nonzero IOSurface ID, so only the IOSurface alias rows reject —
   visible and clipped away, ticket Ready. The public consumer ([readback](readback/main.odin),
   [source.odin](readback/source.odin)) adds the same IOSurface alias case in
   mode 6 (visible and clipped away). The `target == tex` / parent / buffer /
   rootResource disjuncts share one `||` group in `observe_draw`; the public
   buffer-backed target (below) and existing view cases enter that group at
   `pass_open`/observe, while the IOSurface rows are now isolated in both
   consumers. No new `gt` commands were added, so fixture totals
   (`commands=265 setup=256 readback=261 importer=521`, 9 scopes,
   4 discarded) are unchanged.
3. **Pool-op release reentry and buffer-backed target**: mode 5's
   `release_reentry` now also fires inside legacy pool operations — stage 1
   `cancel` and stage 2 `destroy` on a dedicated probe pool release the pool's
   retain of a `CVPixelBufferCreateWithBytes` buffer (caller ref already
   dropped) with `tls_in_pool` set; removing `tls_in_pool` from either op
   turns the reentry result from `.Busy` into `.Input`. Stage 0 keeps the
   direct in-pass `CFRelease` probe. Mode 6 adds `bad_target` kind 6, a
   buffer-backed texture (`buffer() != nil`, asserted in the fixture), rejected
   `.Target` by `with_pass`.
4. **Scoped-clip vectors**: [OracleScopedClip.lean](lifetime/OracleScopedClip.lean)
   and [scoped_clip_vector/main.odin](lifetime/scoped_clip_vector/main.odin) now
   emit all six `Region_Axis` fields (`u.axis/start/denominator`,
   `v.axis/start/denominator`) per case, computed in the Lean model from the
   visible rect and the orientation switch, including parent-restricted
   recomputation. Family F adds slot limits: capacities `0/1/16/17` × ticket
   slots `0/1/16/17/max(u32)` (19 cases; `(17,16)` omitted because production
   capacity is capped at `MAX_SLOTS=16` by init and slot 16 at capacity 17
   would index beyond the fixed `[16]` storage rather than short-circuit in
   `ticket_gate`). Total is exactly 657 cases: [verify_scoped_clip.py](lifetime/verify_scoped_clip.py)
   enforces `EXPECTED_CASES = 657` and 14-field records, and [check.py](check.py)
   requires the literal `657` for both builds (no `\d+`).
   [boundaries.py](boundaries.py) `PACKAGES` now includes
   `lifetime/scoped_clip_vector` and `lifetime/scoped_pool_consumer`, and
   `PRIVATE` includes `pass_native_observations`, the four opening seams,
   `pass_paint_command_not_ready`, and `pass_obs_device`/`pass_obs_phase`/`pass_obs_target`.
5. **Temp cleanup**: [native_controls.py](native_controls.py) wraps its
   `scripts/odin_paths.py` run directory in `tempfile.TemporaryDirectory`
   inside a `main()` function, removed on success and error alike; a new unit
   test runs the script with missing arguments and asserts no new `run.*`
   directory remains. The two previously orphaned empty directories
   (`run.lzw9kouq`, `run.l0et4_0e`) still exist under the checkout build root:
   this worker's sandbox denies `rmdir` there (`Operation not permitted`);
   remove them with an unsandboxed
   `rmdir \"$(python3 -B scripts/odin_paths.py)/run.lzw9kouq\" \"$(python3 -B scripts/odin_paths.py)/run.l0et4_0e\"`.

Local checks this visit (Metal execution left to the verify node):

- `verify_scoped_clip.py`: `debug 657 scoped-clip vectors matched`,
  `speed 657 scoped-clip vectors matched`.
- Python suites: `Ran 88 tests OK` (pass dir; +1 cleanup regression) and
  `Ran 24 tests OK` (lifetime) — 112 total; [check.py](check.py) patterns updated.
- `odin test pixel_buffer/decisions`: `Finished 47 tests ... successful`.
- Readback consumer builds clean debug and speed; `pixel_buffer` tests compile
  clean with seams on and off under `-vet -strict-style -warnings-as-errors`;
  runtime stops only at sandbox GPU denial (`gt.init Unavailable`).
- `scoped_pool_consumer` witness runs (77 checks); `scoped_clip_vector`
  emits 657 lines; `boundaries.check_imports()` OK.

No acceptance gate was weakened: vector counts became exact, boundary
closures widened, and all pre-existing assertions were preserved or replaced
by strictly stronger probes.
