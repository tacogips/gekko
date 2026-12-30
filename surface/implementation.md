# Offscreen surfaces

See [design](design.md) for ownership and [tests](tests.md) for the accepted verification run.

## Files

| File | Role |
| --- | --- |
| `surface.odin` | Public API: `init destroy ensure size_of_target release begin end_attach discard commit composite probe` and the `Error`, `Compositor`, `Target`, `Producer`, `Completion`, `Clear`, `Pixel` types. |
| `geometry.odin` | The five pure `@(private)` decisions the proofs cover: `extent_valid`, `resize_decision`, `composition_valid`, `probe_valid`, `raw_extent_ok`. Production calls them directly. |
| `hooks.odin` | `SURFACE_TEST_HOOKS` (default false). Counters and one-shot failure injection exist only under `when`; production sees `#force_inline` no-ops. |
| `region.odin`, `region.metal` | `composite_region`, `Open_Frame`, `Region` and the shader for clipped copies or bilinear scaling in a borrowed encoder. |
| `placement/placement.odin`, `placement/Placement.lean`, `placement/PlacementDriver.lean` | Portable snapping, clip intersection and the one-pixel rule, with a rational placement contract and row driver. |
| `../tests/surface_region/` | Placement rows, offscreen readback, completion and refusal tests, and the `verify:surface-region` driver with mutation controls. |
| `composite.metal` | The frozen fullscreen-triangle shader, unchanged in behaviour (`tex.read(min(xy, hi))`, no sampler, no blend). |
| `Geometry.lean`, `GeometryDriver.lean` | Pure proofs (`omega`/`split` only) and the row emitter. |
| `geometry_test.odin`, `surface_test.odin` | `#+test` oracle comparison and real-Metal tests. |
| `producer.qnt`, `replay/main.odin` | Ownership model with 11 directed `run` traces and the replay that drives the real operations. |
| `consumer/main.odin` | External consumer of the public API only (no hooks, no private helper). |
| `check.py` | The fail-closed gate. |

## Decisions

* Package directory `surface`, Odin package name `gekko_surface` (matches `gekko_gpu`, `gekko_metal`). Imports only
  `../gpu`, `../metal`, `placement` and toolchain packages. No window, AppKit, images, scene or application import.
* A `Producer` has a command, encoder and the source target allocation identity. Empty is `(nil, nil)`, painting is both, prepared is a command only. No ledger,
  so there is no second state machine. `commit` is infallible: it only tests that the producer is prepared, clears it,
  commits once and counts. A producer that is not prepared is left untouched rather than committed.
* `Compositor` retains device and queue once each, takes an id from a process-wide atomic high-water mark that is
  never reset or wrapped, and reserves the id last so exhaustion unwinds the pipeline and both retains.
* `Target` records `(owner, owner_id)`. `ensure`, `begin`, `composite` and `probe` require the owner id and device to
  match the live compositor. A destroyed or reinitialized compositor makes the target stale for everything except
  `size_of_target` and `release`, neither of which dereferences the owner. Stale use returns `.Incompatible`
  (`.Invalid_Use` while the compositor is zeroed).
* `ensure` allocates before releasing, so an invalid size or an allocation failure preserves the previous texture and size.
  Texture: tracked, shared, 2D BGRA8Unorm, RenderTarget plus ShaderRead.
* `begin` uses `gpu.check_overlay` and `gpu.begin_overlay` (viewport and scissor); `end_attach` uses `gpu.end_overlay`
  and `gpu.on_complete`; `composite` uses the same for the borrowed command and pass. The pass descriptor and its
  load action are never touched. No wait, blit, CPU copy or extra queue anywhere in rendering.
* `composite` checks everything before an encoder opens: attachment 0 (level, slice, depth plane, `Store`, no resolve),
  color slots 1..7, depth and stencil, raw `NS.UInteger` extents against `MAX_DIM` before any `int` conversion,
  `composition_valid`, render target width and height (zero or equal), array length at most one, no rasterization rate
  map, same queue, `gpu.check_overlay`, and aliasing (`dest == src`, any `parentTexture()` ancestor, `rootResource()`).
  IOSurface-backed and framebuffer-only drawables pass; ShaderRead is never required of the destination.
* `Error` has no strings: `Invalid_Argument`, `Invalid_Use`, `Unavailable`, `Incompatible`, `Allocation`, `Compilation`,
  `Encoding`. Hook counters distinguish producer effects (`Begin`, `End`, `Attach`, `Commit`, `Drop`) from composition
  effects (`Composite_End`, `Composite_Attach`) so the producer model stays free of window state.
* `composite_region` requires a retained-reference frame command and a caller-owned open encoder. It checks all
  arguments before attaching a completion and changing encoder state. Its pipeline is built on first use and
  released with the compositor. A target counts active producers for the current texture allocation.
  Commit, discard and failed attachment clear the producer and subtract from that count for the matching allocation.
* `Drop` counts only a *prepared* command that is discarded. A post-end attachment failure is one end, no attach, no drop.

## Proof and oracle

`Geometry.lean` encodes bool inputs as 0/1 and decisions as Nat codes for case analysis with `split` and `omega`.
Theorems: extent iff; resize reject, reuse and allocate iff, totality, and an invalid request never reuses; composition
iff, pairwise agreement, positive and subtract-safe destination, clamp identity for every in-bounds pixel; probe iff and
representable origin with `x + 1 <= w`; raw extent iff and convertibility. `GeometryDriver.lean` prints 57,730 keyed
rows. `geometry_test.odin` enumerates the same key sets independently (not copied from the driver), compares the
production helper for every key, and fails on unset, unreadable, empty, malformed, duplicate, missing or extra rows.
`check.py` only checks the row *shape* and per-kind counts; it reimplements no decision.

## Replay

`producer.qnt` models comp/generation, target size and generation, producer phase, result code, effect counters and the
prior state. Generations are logical (count of successful inits) and the replay maps real instance ids to them. Random
traces come from `raven quint simulate surface/producer.qnt safe 100 60 12345` (Rust backend); directed traces from
`quint test --backend rust --out-itf`. Raven's `simulate` does not run a replay package and a runner build cannot take
`-define:SURFACE_TEST_HOOKS=true`, so `check.py` builds `surface/replay` itself with the hook define in both modes and
replays the same files. This is a deliberate deviation from the design text that mentions only the command.

## Replacement map for the coordinator

| Frozen | Use |
| --- | --- |
| `host_make_pipeline`, native teardown | `surface.init(&c, renderer)`; after drain `surface.release` each target then `surface.destroy(&c)`. Delete `composite.metal` and `comp_pipe`. |
| `host_target` | `surface.ensure(&c, &target, {w, h})`, `surface.size_of_target`. |
| `fx_produce` | `begin` → painter on the borrowed encoder/texture → `end_attach(&p, producer_block)` → smoke capture → `ticket_submit(t, cmd)` → on success `surface.commit(&p)`; on any earlier failure `surface.discard(&p)`. |
| `fx_present` | `surface.composite(&c, &target, frame.command_buffer, frame.pass, {pixel_w, pixel_h}, present_block)`; on error abandon the frame. |
| `smoke_sample` | `surface.probe(&target, x, y)` per captured coordinate after producer completion; sampled only if every read returned `.None`. |
| `use_completed`, `fx_clear` | `gpu.completed(cmd)` in the existing block; `gpu.encode_quads` with an empty batch and `gpu.Clear_Color`. |

The completion blocks stay application-owned (`NS.Block_createLocalWithParam` with `proc "c" (rawptr, ^gpu.Command)`).
The caller must establish completion of every submitted reader and writer before `ensure` resizes, `release` or `destroy`.
