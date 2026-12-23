# Region blur over rendered content

Status: implemented in slice `gekko-region-blur`, base `a290ef58`, and checked offscreen by
`mise run verify:region-blur`. Still open: everything under [Left open](#left-open), including
presentation in a visible window, and Bukko's wiring of `ui.backdrop_blur_synth` and
`ui.modal_backdrop`. "Current gap" describes the base commit.
"Must" marks a requirement. Measured results are listed under [Design evidence](#design-evidence).

## Current gap

Gekko cannot blur pixels it has already rendered.

| Fact | Evidence |
| --- | --- |
| The only blur is AppKit's behind-window material. It never sees in-app content. | `window/backdrop/backdrop.odin:16`, `window/backend.odin:372`, `window/blur_darwin.odin:10` |
| `surface` renders to a sampled BGRA8 texture, but its only GPU consumer is a full-size, unblended 1:1 copy. | `surface/surface.odin:291` (usage), `surface/surface.odin:453` (`composite`), `surface/composite.metal` |
| A target records its compositor id but not which texture allocation it holds. A holder cannot detect that `ensure` replaced the texture. | `surface/surface.odin:57`, `surface/surface.odin:269` |
| `scene_paint` always opens a clearing pass, so it cannot supply an effect between two layers. | `scene_paint/paint.odin:850`, `text/composite.odin:131` |
| A preserving pass for later content already exists. | `gpu/pass.odin:120` (`begin_preserving`) |
| Every consumer of `surface` must build an `NS.Block` itself. | `surface/surface.odin:34`, `surface/consumer/main.odin:65` |

The Rust reference (`de61b84`) redraws a coarse CPU picture of the canvas or pane at up to 160 px,
then blurs it with sigma 4.5 (canvas, modal pane) or 2.6 (interactive pane). It adds a haze of
alpha 0.22 or 0.30 and animates opacity for 180 ms. Gekko needs only the primitive: blur, tint,
opacity and shape. Modal policy, cache keys, animation and colors stay in Bukko.
A sigma of 4.5 on a 160 px buffer is about 40 pt across a 1440 pt window, or 81 device px at 2x,
so large radii are the normal case.

## User journey

1. The host renders its canvas and panes into a `surface.Target` and commits that producer.
2. In the window draw hook it calls `surface.composite` to show the sharp content.
3. It calls `region_blur.draw` with the same target and one region per pane or modal.
4. It opens `gpu.begin_preserving` on the same command and pass, then draws the modal card and text.
5. When that frame has completed or been abandoned it calls `region_blur.retire`.

The user sees sharp content outside the rounded rectangle, frosted content inside it, and a crisp
modal card on top. Fading the backdrop only changes `opacity`.

## Decisions

- **New package `region_blur`.** It needs only `gpu`, `metal` and `surface`. Extending
  `scene_paint` would force text, bridge and window on every consumer.
- **The source is the offscreen target, never the drawable.** Window drawables may be
  framebuffer-only. All regions in one call sample the same unblurred source.
- **Replace, do not paint over.** For coverage times opacity `m`, the result is
  `m * C + (1 - m) * D` in all four premultiplied channels. `C` is the tinted blur and `D` is the
  destination. Source-over would show sharp content through a translucent blur and would double
  alpha at radius 0. This needs dual-source blending.
- **Explicit retirement, no completion callback.** `window/backend.odin:836` records that Metal may
  run handlers on abandoned commands. A handler that wrote into the blur owner could therefore run
  after the owner was freed. `draw` returns a ticket and the host retires it.
- **Scratch is shared between frames.** Every use is on one queue with tracked hazards, and each
  command writes scratch before reading it. Commands retain their textures, so growing scratch
  while an earlier frame is pending is safe. `draw` must reject a command whose
  `retainedReferences()` is false.

## Definitions

- All coordinates are device pixels, top-left origin, y down. Pixel `(x, y)` has center
  `(x + 0.5, y + 0.5)`. Source, destination and `size` have equal extents and map 1:1.
- `radius` is the standard deviation of the Gaussian, as in CSS `blur()`. Range `0 ..= 256`.
- Outside the source, the value is that of the nearest edge pixel.
- `tint` is straight RGBA. `C = tint.rgb * tint.a + (1 - tint.a) * blurred`, and likewise alpha
  `tint.a + (1 - tint.a) * blurred.a`.
- The shape is the rounded `bounds` intersected with the plain rectangle `clip`. `clip` is
  required: an empty clip draws nothing.

### Algorithm

| Step | Rule |
| --- | --- |
| Factor `f` | Smallest of 1, 2, 4, 8, 16, 32 with `radius / f <= 8` |
| Cell sigma, half width | `s = radius / f`, `h = ceil(3 * s)`, so `1 <= h <= 24` |
| Weights | `exp(-k*k / (2*s*s))` for `-h ..= h`, normalized in f64, sent as f32 |
| Downsample, `f > 1` | Cell `i` is the mean of source pixels `i*f ..< (i+1)*f`, each index clamped. The grid is fixed to the source origin, so a moving region does not shimmer. |
| Horizontal, vertical | Two RGBA16Float passes using integer texel reads |
| Resolve | `f = 1` reads one texel. `f > 1` interpolates four cells at `(x + 0.5) / f - 0.5`. |
| Radius 0 | No scratch pass. The resolve pass reads the source directly. |

There is no sampler. The full shader is in [Appendix A](#appendix-a-shader).

### Integer plan

For one axis with visible pixels `[x0, x1)`, `0 <= x0 < x1 <= extent`, and floor division `fdiv`:

```text
f = 1:  need = [x0, x1)
        run  = [max(0, x0 - h), min(extent, x1 + h))
f > 1:  need = [fdiv(2*x0 + 1 - f, 2*f), fdiv(2*(x1 - 1) + 1 - f, 2*f) + 2)
        run  = [need.lo - h, need.hi + h)
```

`need` is the cells the resolve pass reads. `run` adds the kernel apron. For `f = 1` the apron is
trimmed to the source because a cell is a pixel; trimming also keeps the extent within 16384.

Texture extents, width by height:

- A: `run.x` by `run.y` when `f > 1`, otherwise `need.x` by `need.y`
- B: `need.x` by `run.y`

A and B share one capacity: the larger requirement on each axis, rounded up to 64 and capped at
16384. Capacity grows and never shrinks until `trim` or `destroy`. The memory bound is two textures
of 8 bytes per pixel, each within the source extent divided by `f`, plus 50 cells and rounding.
A 5120 by 2880 region needs about 236 MB at `f = 1` and about 60 MB at `f = 2`.

## Public API

### `region_blur`

```odin
package gekko_region_blur

MAX_RADIUS :: 256.0
MAX_REGIONS :: 16
MAX_FRAMES :: 8

Error :: enum {
	None,
	Invalid_Argument, // nil, nonfinite, negative or out-of-range input
	Invalid_Use,      // uninitialized, destroyed or initialized twice
	Unavailable,      // renderer not ready or replaced since init
	Incompatible,     // stale or foreign source, ticket, command or destination
	Busy,             // frames outstanding, or MAX_FRAMES reached
	Allocation,
	Compilation,
	Encoding,         // a pass could not open: the caller must abandon the command
}

Region :: struct {
	bounds:        gpu.Rect,
	clip:          gpu.Rect,
	corner_radius: f64,    // limited to half the shorter side
	radius:        f64,    // Gaussian standard deviation
	tint:          [4]f32, // straight RGBA
	opacity:       f32,    // 0 ..= 1
}

Ticket :: struct {owner, serial: u64} // zero: nothing was encoded

Blurrer :: struct { /* fields internal by convention */ }

init        :: proc(b: ^Blurrer, r: ^gpu.Renderer) -> Error
destroy     :: proc(b: ^Blurrer) -> Error // Busy leaves b unchanged; nil and empty are None
draw        :: proc(b: ^Blurrer, source: surface.Source, cmd: ^gpu.Command, pass: ^gpu.Pass,
                    size: [2]int, regions: []Region) -> (Ticket, Error)
retire      :: proc(b: ^Blurrer, t: Ticket) -> Error
retire_all  :: proc(b: ^Blurrer)
outstanding :: proc(b: ^Blurrer) -> int
trim        :: proc(b: ^Blurrer) -> Error // releases scratch; Busy while frames are outstanding
scaled      :: proc(r: Region, scale: f64) -> Region // points to device pixels; tint and opacity unchanged
```

### Additions to `surface` (new file `surface/source.odin`)

```odin
Source :: struct {target: ^Target, owner_id, serial: u64} // copyable token for one allocation
View   :: struct {renderer: ^gpu.Renderer, texture: ^gpu.Texture, size: Size}

source :: proc(c: ^Compositor, t: ^Target) -> (Source, Error)
borrow :: proc(s: Source) -> (View, Error)
```

`Target` gains `serial: u64`. `ensure` sets it from a process-wide counter for each new texture and
leaves it alone on reuse. `release` clears it with the other fields. `borrow` applies, in order:

1. nil target: `Invalid_Argument`
2. no texture, or `owner_id` or `serial` differs: `Incompatible`
3. nil owner: `Incompatible`; then any `compositor_state` error
4. `target_owned` false: `Incompatible`

The target and compositor storage must stay addressable while a token is used. This is the existing
`surface` rule.

### Additions to `gpu` (new file `gpu/completion.odin`)

These let a consumer supply completion blocks without importing Foundation.

```odin
Latch_State :: enum u32 {Pending, Completed, Failed}
Latch :: struct {state: u32, block: ^NS.Block} // stable address

latch_init    :: proc(l: ^Latch) -> bool      // false if nil, already initialized or allocation fails
latch_block   :: proc(l: ^Latch) -> ^NS.Block // nil when uninitialized
latch_state   :: proc(l: ^Latch) -> Latch_State // acquire load
latch_destroy :: proc(l: ^Latch)               // releases the block; nil and repeat are harmless
scoped_pool   :: NS.scoped_autoreleasepool
```

The callback uses `gpu.completed` and stores the state with release ordering as its last access.
Use one latch per command. Its storage must outlive every possible callback, including one from an
abandoned command.

## Ownership and failure

- `Blurrer` is caller-owned, zero-initialized, never copied while live, and used only on the
  renderer owner's thread. It retains the device and queue and owns six pipelines and two textures.
- `draw` borrows everything else for the call. No encoder may be active on `cmd`. The producer must
  already be committed. Base content must already be encoded in `cmd`, because `draw` preserves it.
- `draw` leaves the pass descriptor's load and store actions as it found them and never commits.
- Call `retire` only after the command has completed, failed, or been abandoned.

In a window, pass `gpu.latch_block` to `window.on_frame_completion` and retire when that latch leaves
`Pending`. If `disposition` reports `committed = false`, retire at once. Do not infer completion of
one frame from `gpu_snapshot` totals (`window/frame.odin:52`). In the `close` hook, after the window
has drained, call `retire_all` and then `destroy`.

`draw` checks everything before it opens an encoder, in this order:

1. nil `b`, `cmd` or `pass`: `Invalid_Argument`
2. empty owner: `Invalid_Use`; renderer not ready or its device or queue changed: `Unavailable`
3. more than `MAX_REGIONS`, or any invalid region, including regions that would draw nothing:
   `Invalid_Argument`
4. `surface.borrow` error, mapped by name; then a different renderer: `Incompatible`
5. destination: the same predicates as `surface/surface.odin:501`, plus `size` equal to the source
   size, retained references and no aliasing of the source: `Incompatible`
6. no visible region: return a zero ticket and `None`
7. `MAX_FRAMES` outstanding: `Busy`
8. scratch growth: `Allocation`. Both new textures must exist before either old one is released.

A region is invalid if `bounds` or `clip` is nonfinite, has a negative extent or a nonfinite far
edge; if `corner_radius` is negative, nonfinite, or above 16384 after limiting; if `radius` is
outside `0 ..= 256`; if `tint` fails `gpu.color_valid`; or if `opacity` is outside `0 ..= 1`.
NaN must fail every test. Zero extent, zero opacity and off-screen regions are valid and invisible.

If an encoder cannot open, `draw` returns `Encoding`, a zero ticket, and records no frame. Every
encoder it opened must already be ended.

`retire`: a zero ticket is `None`. A ticket from another owner instance, or one already retired, is
`Incompatible` and changes nothing. Owner ids come from a process-wide counter and are never reused.

## Invariants

1. Pixels outside the shape are byte-identical before and after `draw`.
2. Radius 0, opacity 1, tint alpha 0 and no partial coverage gives the exact source bytes.
3. Every source read uses an index inside the source.
4. If source and destination are premultiplied, so is the result, within one rounding level.
5. Regions apply in slice order, above earlier encoders and below later ones.
6. `destroy` and `trim` release nothing while a ticket is outstanding.
7. A repeated frame of the same shape allocates no texture and no Odin memory.
8. A rejected call opens no encoder and changes neither scratch nor tickets.

## Files

| Path | Change |
| --- | --- |
| `gpu/completion.odin`, `gpu/completion_test.odin` | Add latch and pool alias |
| `surface/surface.odin` | Add `Target.serial`; set it in `ensure` |
| `surface/source.odin`, `surface/source_test.odin` | Add token and borrow |
| `region_blur/region_blur.odin` | Types, init, destroy, draw, tickets, checks |
| `region_blur/plan.odin` | Pure plan and weights. No Darwin import. |
| `region_blur/lifetime/lifetime.odin` | Pure ticket ledger. No Darwin import. |
| `region_blur/region_blur.metal` | Appendix A |
| `region_blur/hooks.odin` | Test counters and faults, off by default |
| `region_blur/plan_test.odin` | Lean rows and weight checks |
| `region_blur/Plan.lean`, `region_blur/PlanDriver.lean` | Plan proofs and rows |
| `region_blur/lifetime.qnt`, `region_blur/replay/main.odin` | Ticket model and replay |
| `region_blur/consumer/main.odin` | Public-API example |
| `region_blur/check.py` | Verification harness |
| `tests/region_blur/*_test.odin` | Device tests and CPU oracle |
| `mise.toml`, `README.md`, `ODIN-PACKAGES.md` | Task, boundary checks, documentation |

`region_blur/region_blur.odin` may import `base:intrinsics`, `../gpu`, `../metal`, `../surface`,
`lifetime`, `core:math`, Foundation and Metal. Nothing in production imports `region_blur`.

## Formal models

**Lean, `Plan.lean`.** Integer arithmetic only. For each `f` in 1, 2, 4, 8, 16, 32 and
`1 <= h <= 24`, with `0 <= x0 < x1 <= extent <= 16384`, prove:

- for every visible `x`, cells `c = fdiv(2x + 1 - f, 2f)` and, for `f > 1`, `c + 1` are in `need`
- `need` is inside `run`, and for `f > 1` so is `need` widened by `h`
- for `f = 1`, `run` is inside `[0, extent)`
- `need` and `run` are nonempty; for `f > 1`, `need` has at most `ceil(extent / f) + 2` cells; every
  texture extent is at most 16384
- a clamped index is always inside `[0, extent)`

Split on the six factors so that `omega` applies. The driver prints rows for extents
1, 2, 3, 31, 64, 257 and 16384, every factor, `h` in 1, 13 and 24, and boundary positions of
`x0` and `x1`. Lean does not cover floating-point weights, shader execution or lifetime.

**Quint, `lifetime.qnt`.** State: live flag, instance number, next serial, set of outstanding
serials, last result. Use a capacity of 3 and a serial ceiling of 6 in the model; the Odin reducer
takes both as parameters. Actions: draw (success, invisible, encoding failure), retire (current,
repeated, foreign), retire_all, trim, destroy, init. The invariant `safe` requires: outstanding is
within capacity; serials are never reissued within an instance; destroy succeeds only with nothing
outstanding; a refused action changes only the result. Follow `projected/lifetime.qnt` and
`projected/replay/main.odin`.

## Acceptance tests

Run under `-o:none` and `-o:speed` with `-vet`, `MTL_DEBUG_LAYER=1`, bad-memory failure on, and
one test thread.

### Independent oracle

`tests/region_blur/oracle_test.odin` must not call or copy anything from `region_blur`. In f64 it
computes a full-resolution separable Gaussian to 6 sigma with clamped indices, with no downsampling
and no 3 sigma cutoff. Coverage is 16 by 16 point sampling of the true rounded shape. It then applies
the tint and replacement formulas above. Compare the unrounded result with each readback byte.

| Pixels | Tolerance in 8-bit levels | Basis |
| --- | --- | --- |
| Radius 0, full coverage; and all pixels outside the shape | 0 | Exact path |
| `f = 1` | 2 | Worst case for any input: 1.12 from truncation, 0.5 rounding, 0.2 half-float |
| `f > 1` | 4 | Up to 0.73 per step edge per axis, two edges per axis, plus 0.7 |
| Partially covered by a corner | 24 more | Coverage formula differs from true area by up to 0.084 |

The `f > 1` limit holds for content with at most two step edges per axis within three sigma of a
pixel, and for a 1 px checkerboard. It is not a bound for arbitrary input: an adversarial fine
pattern can reach about 13 levels per channel. Keep fixtures inside this class. Do not raise a
tolerance to make a test pass; report the measured maximum instead.

### Device tests

| Test | Expectation |
| --- | --- |
| `radius_zero_exact` | Translucent source over a different destination gives exact source bytes inside and exact destination bytes outside |
| `oracle_1x`, `oracle_2x` | One 96 by 72 pt scene with steps, translucency and a checkerboard; region set in points through `scaled`; radii 0.5, 3, 6, 12, 40 pt; each compared with the oracle at its own device size |
| `oracle_factor_edges` | Radii 8, 8.01, 16.1, 32.1, 64.1, 128.1 and 256 px |
| `edge_clamp` | Left half 0, right half 255, region covering the left edge, radius 12. The oracle value near x = 0 stays dark; wrapping would brighten it. |
| `premultiplied_edges` | Rounded, tinted, half-opaque region over transparent pixels: no color channel exceeds alpha by more than 1 |
| `tint_opacity` | Uniform source, so the blur is the identity. Expected value computed by hand in the test. |
| `draw_order` | Base, blur, then an opaque quad: exact quad bytes inside it, blurred bytes around it. Two overlapping regions follow slice order. |
| `region_shapes` | 0 by 0, 0.4 by 0.4, 1 by 1, fully off-screen on each side, straddling each side, extent 1e30, clip smaller than bounds, corner radius larger than the box |
| `rejects_bad_input` | Each invalid field, NaN included; no encoder opened |
| `stale_and_foreign` | Token before resize, after release, after compositor reinit; source and command of another renderer; destination equal to source; unretained and submitted command. A same-device destination made by another renderer is accepted: Metal textures carry no queue identity. |
| `in_flight_growth` | Encode small frame A, then large frame B. Commit B, then A. Both match the oracle. `destroy` and `trim` are `Busy` until both retire. |
| `ticket_limits` | Ninth frame is `Busy`; retire twice, foreign and zero tickets; abandoned command then normal reuse |
| `scratch_reuse` | Twenty equal frames create textures only in the first. Growth is per axis. `trim` returns to zero. |
| `fault_rollback` | Fail each pipeline, texture and encoder site once. Balanced counts, unchanged state, successful retry. |

The `gputest` fixture owns destinations and readback. Submitted work must always reach a terminal
state before a test returns, including on failure.

### Consumer

`region_blur/consumer/main.odin` imports only `core:*`, `gpu`, `surface`, `gputest` and
`region_blur`. It performs the user journey at 1x and 2x, checks one pixel each in the sharp area,
the blurred area and the later quad, checks that `destroy` is `Busy` before retirement, then prints
`CONSUMER ok=1 outstanding=0 code=0`. `gputest` stands in for the window because it needs no app.

### Mutation controls

Copy `region_blur`, `surface`, `gpu`, `metal`, `gputest` and `tests/region_blur` into
`.raven/<run>/mut/<case>/`. The unchanged copy must pass the named test first. Each edit must match
its anchor exactly once, compile, reach `Finished 1 test`, and fail for the stated reason.

| Control | Edit | Must fail |
| --- | --- | --- |
| Wrapped reads | In `source_at`, replace the clamp with modulo addressing | `edge_clamp` |
| Source-over blend | Use `OneMinusSourceAlpha` for both destination factors | `radius_zero_exact` |
| Shifted upsample | Remove `- 0.5` from `blur_resolve` | `oracle_factor_edges` |
| Straight tint | Skip multiplying tint RGB by alpha | `tint_opacity` |
| Ignored tickets | Skip the outstanding check in `destroy` | `in_flight_growth` |
| Ignored serial | Skip the serial comparison in `surface.borrow` | `stale_and_foreign` |
| Missing Lean row | Delete one row from a copy | `plan_rows`, naming the missing key |
| Corrupt trace | Change one outstanding count in a copied trace | Replay, naming the step and field |

## The `verify:region-blur` task

Add this to `mise.toml`, and add `"verify:region-blur"` to `[tasks.test] depends`:

```toml
[tasks."verify:region-blur"]
description = "Verify in-app region blur: Metal readback against a CPU oracle, lifetime, Lean and Quint replay, consumer and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B region_blur/check.py"
```

Add these lines to `verify:packages`, after the `images` line:

```sh
production_deps region_blur --require gpu --require surface --require region_blur/lifetime --forbid window --forbid ui --forbid bridge --forbid text --forbid scene_paint --forbid gputest
production_deps region_blur/lifetime --forbid gpu --forbid metal --forbid surface
production_deps region_blur/consumer --require region_blur --require surface --forbid window --forbid ui --forbid bridge --forbid scene_paint
```

`check.py` runs these gates in order and stops at the first failure:

1. Tools and versions, `.raven/raven` present, and source hygiene. `region_blur/plan.odin` and
   `region_blur/lifetime` import no Darwin package. The consumer's imports equal the allowed set,
   and its text contains neither `vendor:` nor `core:sys/darwin`.
2. `lean prove` and `lean olean` on `Plan.lean`, then the driver rows. Fail on zero theorems.
3. `quint check`, directed `quint test` traces, then
   `RAVEN_RUNNER=region_blur/replay .raven/raven quint test region_blur/lifetime.qnt safe 100 60 12345`.
   Replay the directed traces with the same runner.
4. For each mode: test `gpu`, `region_blur` and `tests/region_blur`, then build and run the consumer.
   Check the executed test counts and fail on Metal validation messages.
5. Mutation controls.
6. Confirm that tracked sources did not change during the run.

Keep logs, binaries and `manifest.json` in a unique `.raven/region-blur-check.*` directory. Use a
private run directory under `scripts/odin_paths.py` for TMPDIR, TMP and TEMP, and remove only that.
End with `REGION BLUR CHECK PASS` or `REGION BLUR CHECK FAIL: <reason>`. Reuse the structure of
`surface/check.py`; do not import it.

## Implementation instructions

1. Add `gpu/completion.odin` and its test. Cover completed, repeated destroy and nil. If the alias
   of `scoped_autoreleasepool` loses its deferred drain, define an equivalent procedure with
   `@(deferred_out)`.
2. Add `Target.serial`, `surface/source.odin` and `surface/source_test.odin`. Put `#+test` in the
   test file and wrap its contents in `when SURFACE_TEST_HOOKS`, as `surface_test.odin` does. Do not
   duplicate text that `surface/check.py` uses as a mutation anchor. Run `mise run test:surface`.
3. Write `region_blur/plan.odin`: `floor_div`, `factor_for`, `half_taps`, `axis_plan`, `weights`
   and `capacity_for`, all private. Production must call these same procedures.
4. Write `Plan.lean`, `PlanDriver.lean` and `plan_test.odin`. Read the row file from
   `REGION_BLUR_PLAN_ORACLE`; a missing, short or duplicated file fails. Also test that weights sum
   to 1 within 1e-6 and that radius 1e-9 yields a center weight of 1.
5. Write `region_blur/lifetime/lifetime.odin` as a pure ledger with fixed storage, then the Quint
   model and replay. Refuse at the serial ceiling; never wrap.
6. Copy Appendix A to `region_blur/region_blur.metal`. Define the matching 224-byte `Constants`
   with 16-byte alignment and assert its size and offsets.
7. Write `init` and `destroy`. Build six pipelines: `blur_down`, `blur_across_source`,
   `blur_across` and `blur_down_rows` target `RGBA16Float` with blending off. `blur_resolve_source`
   and `blur_resolve` target `metal.PIXEL_FORMAT` with blending on: source factors `One`,
   destination RGB `OneMinusSource1Color`, destination alpha `OneMinusSource1Alpha`. Release
   everything on each failure path. Publish the owner only when complete.
8. Write validation and region preparation in f64. Intersect bounds, clip and target for `cover`;
   its floor and ceiling give the pixel box. Limit each bounds edge to plus or minus 1e7 before
   converting to f32. Derive corners from `bounds`, not from `cover`.
9. Write scratch growth. Textures are private, tracked, `RenderTarget` and `ShaderRead`.
10. Write `draw`. For each visible region in order, with radius above 0: downsample source to A
    (only `f > 1`), horizontal to B, vertical from B to A, then resolve A into the destination.
    With radius 0, only resolve the source. Scratch passes use `DontCare` load, `Store`, and a
    viewport and scissor equal to the used extent at the origin. Open the destination with
    `gpu.begin_preserving` and set its scissor to the pixel box. Wrap the call in an autorelease
    pool. Record the ticket last.
11. Fill `Constants` as follows: `source` is width, height, `f`, `h`; `cells` is `need` x, y, count
    x, count y; `rows` is `run` y, `run` y count, `run` x, `run` x count; `mixing` is limited corner
    radius then opacity; `tint` is premultiplied.
12. Add `hooks.odin` behind `REGION_BLUR_TEST_HOOKS`, following `surface/hooks.odin`. Count
    pipelines, textures, and encoders opened and ended. Fault sites: each pipeline, texture A,
    texture B, scratch encoder and destination encoder.
13. Write the oracle and device tests in `tests/region_blur`, then the consumer.
14. Write `check.py` and the mutation controls. Add the mise task, the `[tasks.test]` dependency and
    the `verify:packages` lines.
15. Add a short README section after "Offscreen surfaces" and a paragraph to `ODIN-PACKAGES.md`:
    who retires tickets, and why the package has no completion callback.
16. Run `test:surface`, `test:scene-paint`, `verify:pass-lifetime`, `verify:projected-pass`,
    `verify:packages` and `verify:region-blur` with `mise run`. Report each exit status and log path.

## Left open

- Bukko's modal state, haze colors, animation and pane wiring. They belong to the application.
- Reusing a blurred result across frames when nothing changed. Bukko can keep its own key and skip
  redrawing; a cached output texture can be added later without changing `draw`.
- A modal that blurs another modal's card. The host must first render that card into a target.
- Lower memory for full-window blurs with a radius of 8 px or less, for example by tiling.
- Performance thresholds, tuned non-Gaussian looks, saturation boosts, and HDR formats.
- Presentation in a visible window. The checks use offscreen readback only.

## Design evidence

A throwaway probe compiled the Appendix A shader and ran it on the local GPU against a 6 sigma f64
oracle, using a 200 by 150 translucent image with steps, a thin bar and a checkerboard. It covered
the whole target with no tint and opacity 1. Largest error in levels:

| Radius | 0 | 0.5 | 3 | 8 | 8.01 | 12 | 16.1 | 32.1 | 64.1 | 128.1 | 256 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Error | 0 | 0.65 | 0.84 | 1.00 | 2.00 | 1.22 | 1.41 | 1.37 | 1.31 | 0.94 | 0.67 |

It also confirmed that dual-source pipelines build for BGRA8 and that commands from the renderer
queue retain their references. The kernel bounds in the tolerance table come from a separate numeric
script, as does the 0.084 coverage figure.

Not checked: the probe with `MTL_DEBUG_LAYER=1` (the command was not permitted), corners, partial
coverage, tint, opacity, smaller regions, and the behavior of the `scoped_pool` alias. No mise task
was run for this design. The probe and script are in the shared notes directory for this slice.

### Measured by the implementation

On the local GPU, under the Metal debug layer, largest error against the independent oracle:
full-coverage pixels 0.87 levels in the 1x and 2x scenes and 1.65 at the factor edges; corner
band 6.8 levels. All are within the table above, which was not changed.

## Appendix A: shader

```metal
#include <metal_stdlib>
using namespace metal;

// Every coordinate is an integer texel index and every fetch is clamped, so no sampler and no
// address mode takes part. Mirrors Constants in region_blur.odin.
struct Constants {
    int4   source;  // source width, height, factor, half taps
    int4   cells;   // first cell x, y and count x, y of the final (need) box
    int4   rows;    // first cell row, row count, first cell column, column count of the pass
    float4 bounds;  // rounded rect: left, top, right, bottom
    float4 cover;   // bounds intersected with clip and target: left, top, right, bottom
    float4 tint;    // premultiplied RGBA
    float4 mixing;  // corner radius, opacity, 0, 0
    float4 weights[7]; // weights[k / 4][k % 4] for k in 0..=24, normalized over -h..=h
};

struct Vertex_Out { float4 position [[position]]; };

vertex Vertex_Out blur_vertex(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    Vertex_Out out;
    out.position = float4(p[vid % 3], 0.0, 1.0);
    return out;
}

static float weight_at(constant Constants& c, int k) { int a = abs(k); return c.weights[a / 4][a % 4]; }

static float4 source_at(texture2d<float, access::read> tex, constant Constants& c, int2 p) {
    return tex.read(uint2(clamp(p, int2(0), c.source.xy - 1)));
}

// Mean of factor x factor clamped source pixels.
fragment float4 blur_down(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                          texture2d<float, access::read> tex [[texture(0)]]) {
    int f = c.source.z;
    int2 origin = (int2(in.position.xy) + int2(c.rows.z, c.rows.x)) * f;
    float4 sum = float4(0.0);
    for (int y = 0; y < f; y++)
        for (int x = 0; x < f; x++) sum += source_at(tex, c, origin + int2(x, y));
    return sum / float(f * f);
}

// Horizontal pass, factor 1: reads the source with clamping.
fragment float4 blur_across_source(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                                   texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(c.cells.x, c.rows.x);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++) sum += weight_at(c, k) * source_at(tex, c, p + int2(k, 0));
    return sum;
}

// Horizontal pass, factor > 1: the downsampled apron holds every tap.
fragment float4 blur_across(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                            texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(c.cells.x - c.rows.z, 0);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++)
        sum += weight_at(c, k) * tex.read(uint2(clamp(p.x + k, 0, c.rows.w - 1), p.y));
    return sum;
}

fragment float4 blur_down_rows(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                               texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(0, c.cells.y - c.rows.x);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++)
        sum += weight_at(c, k) * tex.read(uint2(p.x, clamp(p.y + k, 0, c.rows.y - 1)));
    return sum;
}

struct Dual_Out {
    float4 color  [[color(0), index(0)]]; // m * C
    float4 factor [[color(0), index(1)]]; // m in every channel
};

static float coverage(constant Constants& c, float2 center) {
    float2 span = min(center + 0.5, c.cover.zw) - max(center - 0.5, c.cover.xy);
    span = clamp(span, 0.0, 1.0);
    float area = span.x * span.y;
    float r = c.mixing.x;
    if (r > 0.0) {
        float2 d = max(max(c.bounds.xy + r - center, center - (c.bounds.zw - r)), 0.0);
        if (d.x > 0.0 && d.y > 0.0) area = min(area, clamp(0.5 - (length(d) - r), 0.0, 1.0));
    }
    return area;
}

static Dual_Out resolve(constant Constants& c, float2 center, float4 blurred) {
    float m = coverage(c, center) * c.mixing.y;
    float4 color = c.tint + (1.0 - c.tint.a) * blurred;
    Dual_Out out;
    out.color = m * color;
    out.factor = float4(m);
    return out;
}

fragment Dual_Out blur_resolve_source(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                                      texture2d<float, access::read> tex [[texture(0)]]) {
    return resolve(c, in.position.xy, source_at(tex, c, int2(in.position.xy)));
}

fragment Dual_Out blur_resolve(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                               texture2d<float, access::read> tex [[texture(0)]]) {
    float2 u = in.position.xy / float(c.source.z) - 0.5;
    float2 base = floor(u);
    float2 t = u - base;
    int2 lo = clamp(int2(base) - c.cells.xy, int2(0), c.cells.zw - 1);
    int2 hi = min(lo + 1, c.cells.zw - 1);
    float4 top = mix(tex.read(uint2(lo)), tex.read(uint2(hi.x, lo.y)), t.x);
    float4 bottom = mix(tex.read(uint2(lo.x, hi.y)), tex.read(uint2(hi)), t.x);
    return resolve(c, in.position.xy, mix(top, bottom, t.y));
}
```
