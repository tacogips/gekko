# Implementation: composited window backgrounds

The approved contract in `design.md` is implemented without changing the
three stamped inputs (`design.md`, `proofs/Backdrop.lean`,
`appearance.qnt`).

## Portable decisions (`window/backdrop/backdrop.odin`)

Allocation-free, imports only `core:math`. It owns `Surface`,
`Backdrop_Request`, `Backdrop_Fallback` and `Appearance`, the first-match
`resolve`/`chrome` pair (mirroring Lean `resolve`/`chrome`), the sticky
`refresh` downgrade, `setup_count`/`setup_token`/`release_token` ownership
plans with Quint token values 1–7, the `snapshot` publication gate, the
shared visibility-edge decision, and the bounded rational arithmetic
(`premul`, `over_alpha`, `over_channel`, half-up `byte_round`, clear and
blend byte oracles, `color_valid` admission). Re-exported by alias from
`window` (`window/types.odin`).

## Window wiring

- `window.Config` gained a trailing `appearance: Backdrop_Request` and
  `window.Result` a trailing `appearance: Appearance`. Omitted fields keep
  opaque behaviour; `config_valid` rejects unknown surface codes as
  `Bad_Config` before acquisition. `Resident_Request.config` reuses the
  same struct, so resident callers are covered unchanged.
- `window.Window` stores `appearance` (live) and `last_appearance` (last
  verified). `current_appearance` returns the live snapshot (invalid zero
  for nil/unpublished). `window_begin` resets both; publication moves both
  together (`window_publish_appearance`); `window_cleanup` clears only the
  live value after the close hook returns, before disconnecting views;
  `window_result` reports `last_appearance`.
- Session helpers apply the Waiting rule in one place:
  `window_appearance_invalidate` sets only `dirty` while
  `frame_deferral == .Waiting` (preserving `.Waiting`, leaving
  `deferred_display` clear, calling neither geometry nor display requests),
  and otherwise goes through the existing `window_request_display`.
  `window_apply_appearance_refresh` publishes a sticky downgrade;
  `window_layer_replaced` and `window_visibility_sampled` share the same
  path. Visibility samples update the cached bit before scheduling so
  repeats coalesce, record falling edges silently, and mark
  `metrics_stale` on a rising edge.

## Darwin backend (`window/backend.odin`, `window/backdrop_darwin.odin`)

- `.View` samples `accessibilityDisplayShouldReduceTransparency`
  (unreadable ⇒ reduced) and probes the `NSVisualEffectView` class plus
  material/blending/state selectors, then resolves the candidate.
  Requested-nonopaque surfaces (including an initial fallback) use a
  cached alpha-capable subclass of the registered base class;
  default opaque keeps the original class and direct content.
- Transmitting plans set the window nonopaque with a clear background,
  force the MTK layer nonopaque with no background, and build a clear
  `NSView` root with full-bounds autoresizing: effect first (only for
  blur; `UnderWindowBackground`, behind-window, active), MTK last. Fallback
  keeps direct content, an opaque window, `windowBackgroundColor` forced
  to alpha 1, and a nonopaque MTK layer. Titlebar transparency is set and
  read back in every mode.
- Every acquisition pushes its token immediately (window 1, MTK 2, root 3,
  effect 4, effect edge 5, MTK edge 6, content 7 at `setContentView:`).
  Hierarchy and properties are verified privately at attachment;
  both snapshots commit as the last step of `.Delegates`, after tracking
  allocation, `addTrackingArea` and `setDelegate`. A tracking failure
  after token 7 therefore leaves both snapshots invalid, while later
  `.Timer`/init/front failures keep the committed result.
- `.View` release unbinds the MTK view, then pops the exact prefix in
  reverse (detach edges before balancing `+1` releases). `ak_close_native`
  consumes token 7, closes once, and marks that so `.View` release skips
  its explicit close; the failed-`.View` local unwind closes through
  token 1. Repeated cleanup emits nothing.
- Rechecks run before fronting, on the health tick (sharing the
  `isVisible && Visible-bit` sampler with the new
  `windowDidChangeOcclusionState:` delegate method in `window/classes.odin`),
  on geometry/drawable-size changes, and at frame begin. A needed
  downgrade first supplies opaque backing, hides the effect and verifies,
  then publishes through the session helper, keeping the original token
  plan. Layer identity is compared only while valid and re-flagged on
  replacement. Invariant failures record `.View` before ordering out.

## Alpha class (`window/classes.odin`)

`alpha_view_class_for` caches one subclass per (mode, installer, base).
It overrides only `isOpaque` (constant false), copies the base's direct
protocols with `class_copyProtocolList`/`class_addProtocol` on the
unregistered pair (freeing the C array on every path), and in
`.Text_Client` mode requires known `NSTextInputClient` conformance on
both base and subclass before registration. Failures dispose the pair
without caching; registered classes are never disposed. No installer
reruns on the subclass.

## Evidence programs

- `window/backdrop/consumer/` — public-API resident consumer (opaque,
  transparent, blurred, reopen) printing
  `BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1`
  only when all observations pass.
- `window/backdrop/replay/` — relative-import Quint replay over the
  portable decisions, comparing every column (`op`, `arg`, state fields,
  `fx`, `beforeDepth`), rejecting illegal actions, with `--directed`
  (trackingFailure/native/effect expectations) and `--negative` modes.
- Repair note: `objc_send` requires a constant selector string and typed
  arguments, so the consumer's readback helpers are one literal-selector
  wrapper per message and the Darwin layer/chrome setters pass `bool(true)` /
  `bool(false)` explicitly.
- Repair note (replay): `replay/main.odin` carries the
  `dynamic-literals` feature directive for its `q.Model` action map, `act_init`
  uses its bounded argument, and `--negative` keeps `arg = 20` in the
  expected open row so the correct row matches before mutation.
- Repair note (controls): the generated vectors program passes `&w` to
  `ui.window_init`, and the protocol mutation negates the
  `class_addProtocol` result (compiling, and failing the alpha-class
  round-trip test) instead of replacing the condition with `false`
  (which left the loop index unused and failed to compile).
- Repair note (controls mutations): mutations now run on a staged copy
  of the checkout under the evidence directory (`vendor/` symlinked,
  staged baselines pass first), never in place on the originals.
  `verify.py` snapshots inode/ctime of every input, so the previous
  in-place mutate/restore changed `backdrop.odin`/`classes.odin`
  metadata and failed `inputs changed during verification` despite
  byte-identical restoration and all checks passing.
- Repair note (consumer opaque view): the original MTK class used on the
  default opaque path reports `isOpaque == false` (only transmitting
  surfaces get the alpha subclass overriding it to false), so the
  consumer now requires view `isOpaque == false` only for nonopaque
  attempts and relies on the window opaque flag for the opaque witness.
- Repair note (native close): `stop_count` counts only loop stops
  (`loop_active`), so the stepped-session native-close test asserts the
  latched stop gate with `stop_count == 0` and no `Loop_Stop`, matching the
  pre-existing no-loop expectation in `window_test.odin`.
- Repair note (sweep window test): `backdrop_sweep_waiting_unpublished_and_nil_seed`
  leaves the session in `Starting` with a partial acquisition prefix, so the
  shared `finish` helper (which only closes a `Live` session before unwinding)
  returned false. The test now latches the stop gate with
  `window_request_close` after its Waiting/unpublished assertions, moving
  `Starting -> Stopping` so `finish` unwinds and cleans up normally, and
  asserts the drained teardown (tokens zero, one native close, three
  releases, invalid result); `backdrop_sweep_starting_partial_prefix_teardown`
  pins the refusal-then-unwind sequence directly. No production lifecycle
  change: `window_cleanup` still refuses a session that is neither stopped
  nor draining.
- Repair note (window tests): value-`Window` locals pass `&w`/`&p` to
  `window_acquire_next`/`window_begin`, and the alpha-class IMP checks use
  literal-selector wrappers (`bd_imp_accepts`/`bd_imp_key_down`, avoiding the
  `imp_key_down` method implementation in `classes.odin`) with the instance
  cast to `^NS.Object` for `objc_send`.
- `window/backdrop/controls.py` — independent rational vectors, 1x/2x
  scene capture samples, corrupted-trace rejection, directed runs, and
  isolated alpha/ownership/protocol mutations with passing–failing–
  restored cycles. Logs stay in the evidence directory.
- Review repair (production): `bd_recheck` now verifies the target
  downgraded appearance and layer state before publishing either
  snapshot (`window_publish_verified_appearance`), fails through
  `bd_live_fail` retaining the last verified result on backing, nil
  color, layer-flag or verification failure, and coalesces downgrade
  plus layer replacement into one invalidation that folds into an
  active draw instead of deferring an extra frame. `bd_color_alpha(nil)`
  fails both endpoint checks, solid-backing application reports
  failure, layer identity is seeded on the default opaque path (and
  only a non-nil prior identity counts as replacement), both
  `bd_occlusion` and `bd_health_recheck` require a bound Live session
  and update the cached visibility bit before revalidating (skipping
  stale marking after a failed recheck), and installation/recheck
  verify `alphaValue`, the layer background, and root hit testing on
  the opaque path too. The reduced-transparency selector is probed
  before sending.
- Review repair (evidence): `replay --directed` executes all five
  directed Quint runs in full; `controls.py` adds a separate Lean
  driver cross-checked against Odin and the GPU readback, a
  dark/light fractional-clear capture with labels, exact endpoint
  alpha and a sample-count guard, portable package-isolation checks,
  strict target-assertion mutation matching, and Darwin-targeted
  alpha/ownership mutations. The fake backend gained per-token
  `.View` failure injection with independent
  disconnect/close/release counts, and
  `window/backdrop_darwin_window_test.odin` exercises the real Darwin
  helpers (layer flags, solid backing/downgrade, hierarchy and hit
  verification, token unwind, occlusion/timer guards, and initialized
  `.Text_Client` alpha views with IME). The consumer hit-tests a
  clear-region point and checks the layer background; the
  `class_copyProtocolList` count width is now `^u32`.
- Repair note (verify attempt 10): the third-round Darwin token-stack
  test redeclared `ok` in one scope (`got, ok := bd_token_pop` after an
  earlier `_, ok :=`), which failed `odin test window` compilation
  before any test ran; the final pop now binds `top`/`top_ok`.
- Repair note (verify attempt 9): the second-round Darwin test helpers
  assign `w.b = &f.b` (the `Window.b` field is `^Backend`), and the
  controls Lean driver copies the project `mise.toml` into its evidence
  directory so `mise exec -- lean` resolves the pinned toolchain from
  a cwd outside the checkout; its setup-plan vector is printed with a
  `foldl` string join.

- Repair note (verify attempt 11): `verify4_channel_factorization`
  bound `blend_bounded`'s first (alpha) return to `chan_n`, so the
  factorization oracle compared alpha against the channel oracle and
  failed for every non-trivial case. The binding now takes the second
  (channel) return; production `blend_bounded` already returns
  `(alpha_num, channel_num, ok)`, matching every other suite.
- Repair note (controls Lean driver): the driver now copies the
  project `mise.toml`/`.tool-versions` into its evidence directory so
  `mise exec` resolves the pinned Lean toolchain from a cwd outside
  the checkout, and its `LEAN_PATH` appends the toolchain library
  directory to the driver directory instead of replacing the search
  path.
- Repair note (verify attempt 12): the `window` suite failed to
  compile under `ODIN_TEST_INLINE=true` because
  `window/backdrop_verify4_darwin_window_test.odin` imported
  `backdrop` as `bd` without using it (the token-stack helpers it
  calls are package-local). The unused import is removed; no test
  body changed. The same round added an explicit
  `orderFront:`/`orderOut:` occlusion-consistency test on a real
  opaque hierarchy (`backdrop_verify3_darwin_order_front_out_occlusion_consistency`),
  asserting the cached visibility bit equals a fresh sampler read
  and that stale marking follows exactly the rising-edge case.

## Outstanding on-device evidence

Offscreen capture proves alpha readback, not WindowServer compositing.
Visual blur and legibility on a physical display, titlebar interaction,
live IME typing, display migration between 1x/2x monitors, and
sleep/wake revalidation are not proved by the automated checks here and
must not be reported as passed without device evidence. If the host has
Reduce Transparency enabled, the consumer reports the fallback and
fails the blur witness by design.
