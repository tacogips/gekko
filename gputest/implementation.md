# gputest implementation

## Status

Round 1 review (`review.md`) rejected the package after a clean gate run
(`.raven/gputest-1x6rt62x`, `GPUTEST CHECK PASSED`) because four design obligations were missing.
This retry repairs all four. **No command could be run here** (`odin`, `mise`, `python3` and
`.raven/raven` all required approval), so everything below is source-level and unexecuted. The
coordinator must run `python3 -B gputest/check.py` at the repo root; expect compile fixes first.

## Repairs for the four blocking findings

### 1. Native and internal leakage

| Was exported | Now |
| --- | --- |
| `Command.staging: ^MTL.Buffer` | `staging: rawptr`; a private `staging_buffer` casts it inside the package. `types.odin` no longer imports `vendor:darwin/Metal`. |
| `PIXEL`, `Fault_Plan`, `inject` | `@(private)`. `Fixture.fault` keeps its private type, so only in-package tests can name or fill it. |
| `MACH_TASK_BASIC_INFO`, `Mach_Time_Value`, `Mach_Task_Basic_Info`, `mach_task_self_`, `task_info` | file-private, including the `foreign` block (`private = "file"`). |
| `objc_disposeClassPair`, `CMD_CLASS_NAME`, `ENC_CLASS_NAME` | file/package-private. |
| unused `Command.ended_ok` | removed. |

`check.py` now fails when any of these is exported again (`check_privacy`).

### 2. Gate 3 oracle and API coverage (consumer)

The consumer gained `paths` and `text` imports (public Gekko APIs; still no native import) and:

- `mixed_observed_pass`: 128 quads + 1 prepared path (filled rectangle) + 1 sprite (8x8 green
  bitmap built by hand and uploaded with `text.upload`). Expected observer result: 1 open and 1
  end, 4 vertex uploads / 4192 bytes (4064 + 32 + 64 + 32), 1 fragment upload / 64 bytes, 4
  draws, 130 instances, and the 11 ordered events Open, Vertex 4064, Draw_Instanced 127, Vertex
  32, Draw_Instanced 1, Vertex 64, Fragment 64, Draw, Vertex 32, Draw, End. This executes
  `enc_fbytes` and `enc_draw`. Each count is also compared with `emit_quads_counted`,
  `paths.Path_Stats` and `text.Sprite_Stats`. The same scene is the `--expect` measurement, so the
  independent JSON oracle now holds `vertex_bytes` 4192 and the 11 events.
- `emit_quads_counted` is the only emission path of the quad scenes and is cross-checked against
  the observed counts in `observed_parity_counts` too.
- `clear_only_and_scale_parity`, `clear_sync_positive`, `gpu_interval`, `unobserved_timing`, and a
  `diagnostic_passes` case that checks the real attachments through `gpu.color_target`,
  `gpu.check_overlay` and `gpu.encode_quads`.
- The observed clear-only route now opens one empty clear pass like the direct route (it used to
  open nothing).

### 3. Observer and owner bugs, and Gate 4 tests

| Bug | Fix |
| --- | --- |
| `enc_end` unlocked between marking the proxy ended and reserving the real end | `end_reserve` (lock held) reserves `ending`, `active_calls`, the encoder and the ordinal in the same critical section that sets `p.ended`; `end_finish` performs the native end and bookkeeping. `end_active` composes both for unwind and proxy failure. |
| `observe` checked `callback == nil` first and registered classes before the eligibility dry run | Order is now owner and phase (`cmd_gate`), then argument (`Bad_Input` outcome), then the eligibility `dry_run`, and only then `ensure_classes`. A rejected request registers nothing. |
| `target` and `diagnostic_pass` followed `fixture` of a released owner; `diagnostic_pass` answered `.Owner` for an unbound command | Both test `rec.live` first; unbound or released owners and empty commands answer `.Phase`, and a foreign fixture `.Owner`. |
| `configure_descriptor` sent native messages without an autorelease pool | wrapped in `NS.scoped_autoreleasepool()`. |
| `clear_sync` could give up while `.Pending` and drop a pinned stack owner | it waits to a terminal status (the native wait is terminal by contract). |

New in-package tests are listed in `tests.md`. `observer_classes_registered()` was added so the
unobserved process can prove that no class was registered.

### 4. `check.py`

Rewritten around the review items; see `tests.md` for the full list. Notable decisions:

- **Real link evidence.** Entry-less `-build-mode:obj` builds drop unreferenced procedures, so
  they proved nothing. The gate builds host probes that call `gpu`, `paths`, `text`, `shapes` and
  `surface`, and the linked consumer is the positive witness for the scanners.
- **Independent Lean correspondence.** Python regenerates the key union and all 15 columns, then
  requires the Lean output to equal it row for row.
- **Controls** run in both optimization modes against hash-recorded baselines; unmodified-binary
  expectation mutations and decode rejections are added to the five source mutants.
- The `lifecycle.qnt` `observedUnwindTest` has an explicit `imb: true` step, and the gate checks it
  in the generated ITF.

## Layout

| Path | Role |
| --- | --- |
| `gputest/lifecycle/` | Pure, import-free state machine `transition(Records, Input) -> (Status, Effects)`, shared by production fixture code and the replay package. Directed `@test`s included. |
| `gputest/*.odin` | Fixture (`init/destroy/renderer`, `make_color/target/release_color`, diagnostic passes), command (`begin/pass/open/end/stage_bgra/commit/wait/take_bgra/discard/close`, `clear_sync`, `emit_quads_counted`, `gpu_interval`), observer (`observe`, `observer_live_blocks`, `observer_classes_registered`), `memory`, `device_name`, `plan_readback`, `read_upload_rgba8` (`upload.odin`, with `upload_test.odin`). Imports only `gpu`, `metal` (private, only for `PIXEL_FORMAT`), `lifecycle`, `core` and `vendor:darwin/Metal`. |
| `gputest/lifecycle.qnt` | Quint model, directed `run`s and random `step`, invariant `safe`. |
| `gputest/replay/` | Independent replay of ITF against `lifecycle` only (no `gpu`, no `metal`). Exit 0/2/3/1. |
| `gputest/Readback.lean` | Proofs of readback bounds/overflow/alignment plus `lean --run` vector table. |
| `gputest/vectors/` | Prints/compares the production `plan_readback` rows against the Lean table. |
| `gputest/consumer/` | Independent executable importing `gputest`, `gpu`, `paths` and `text`; 18 cases, real GPU readback. |
| `gputest/gputest_test.odin` | In-package tests (fault seams, ownership, balance, observer, threads). |
| `gputest/check.py` | Gate. |

## Decisions

- **One decision function.** Every operation does a dry run on scratch copies of the records,
  performs the native effect only if eligible, then applies the real outcome through the same
  `transition`. Check order is Owner, Phase, Busy, Bad_Input, Overflow, outcome. The Quint model and
  the replay driver use the same function.
- **Owners** are caller-stable, zero-initialised, thread-bound structs with a self pointer; a copied
  owner reports `.Owner`. Generations are checked on every child link; cleanup keeps `gen` so stale
  handles are rejected. A released owner is never dereferenced beyond its own identity.
- **No native escape.** Signatures expose only `gpu.*` handles, integers and enums. `Command`
  borrows the real `gpu.Command` through `handle`; `observe` lends a forwarding proxy for the
  duration of a callback only. Native counts are tracked separately from logical effects so tests
  can show they balance.
- **Readback.** `plan_readback(w, h, limit)`: reject non-positive, then width over `(limit-255)/4`
  (add overflow), then height over `limit/stride`. Stride is 256-aligned, so private textures use
  an aligned blit into a staging buffer and `compact_rows` produces tightly packed top-down BGRA.
  Axis cap 1..16384 applied before any arithmetic; native extents are range-checked as `u64`
  before narrowing.
- **Observer.** Two ObjC classes registered once via `sync.Once`, forwarding by
  `forwardingTargetForSelector:` with explicit overrides for render-encoder creation,
  `endEncoding`, vertex/fragment bytes and both draw selectors. A nil forwarding target makes an
  unhandled selector unrecognized, so rejected proxies are only ever queried for the forwarding
  target or sent intercepted selectors, which is also how the tests exercise them. Scope state is
  a C-heap, atomically ref-counted block (`observer_live_blocks` must be 0 after every scope).
  A scope that opens encoders but whose callback fails ends them exactly once and requires discard.
  Nothing is interposed unless `observe` is called.
- **Statistics, scenarios and app state stay outside Gekko**: only additive `Quad_Stats` and raw
  `Counts`/`Event` are returned.

## Unverified assumptions (compile and fix first)

1. `private = "file"` on the `foreign` blocks next to `default_calling_convention`.
2. `intrinsics.objc_send(ObjC.id, ..., "forwardingTargetForSelector:", sel)` and
   `NS.Block_createLocalWithParam` in the new tests.
3. The `paths.prepare`, `text.upload` and `text.emit_draws` call shapes and the hand-built
   `text.Bitmap` (`top = -8` places the sprite top-left at y = 32 for baseline 40).
4. The event sequence of the path and sprite emitters (vertex then fragment bytes, non-instanced
   `drawPrimitives`) was read from `paths/encode.odin` and `text/painter.odin`, not measured.
5. Odin `-vet` on the new tests (shadowing, unused values).
6. `quint simulate` writing `.raven/traces*`; replay linking no Foundation or libobjc.

## Commands not run

All of them: `odin test/build` (every package, `-vet`, `-o:none`, `-o:speed`),
`.raven/raven lean prove`, `lean --run`, `quint check/test/run`, `.raven/raven quint simulate`,
replay, GPU runs with `MTL_DEBUG_LAYER=1`, `deps.py`, `nm`/`otool`/`strings` scans, the link
probes, negative controls and `python3 -B gputest/check.py` itself (not even a syntax check).

## Coordinator migration map

Use `gpu.Renderer`, `gpu.Device`, `gpu.Target`, `gpu.Command`, `gpu.Pass`, `gpu.Encoder`,
`gpu.Clear_Color`, `gpu.Rect`, `gpu.Quad` where frozen sources name implementation types. Pass
`gpu.borrow_device(gputest.renderer(&f))` to caches. Store `gputest.Fixture` where a renderer was
stored; use the borrowed renderer pointer at existing call sites. No consumer calls native lifecycle.

| Frozen consumer | Port |
| --- | --- |
| Bukko bench_interleave/main.odin | `make_target` -> `make_color` (device-only); `reset_target_sync` -> `clear_sync`; `readback_texture` -> `stage_bgra`, `commit`, `wait`, `take_bgra`, `close`. Two independent colors. In `verify_scene_parity` pass the borrowed (real or observed) command to `encode_route` only. Timed samples: take `handle(&k)` before CPU ticks, stop after encode, `commit` without readback, then `gpu_interval`. Keep AB/BA, filtering, ms conversion local. Use `memory` at pre-encode / encoded / post-drain / post-destroy and `device_name`. |
| bench_interleave/scenes.odin | `metal.Quad/Rect` -> `gpu.Quad/Rect`. |
| bench_interleave/observer.odin | `obs_wrap_cmd` and shared counts -> `observe(&k, callback, user, events)`; the callback receives the proxy `gpu.Command` and runs `gpu.overlay_pass/begin_overlay/end_overlay/restore_full/emit_quads`, `text.encode`, `paths.emit_paths`. Unsubmitted diagnostic uses `emit_quads_counted` plus stats, then `discard`. `Track_Alloc` and upload equations stay outside. The consumer's `mixed_observed_pass` is a working example of quads + path + sprite in one observed pass. |
| reader_window/gpu_test.odin | Sampled shared color (`make_color(..., .Shared, sampled=true)`), magenta clear/store via `open(.Clear, ...)`, real `handle` into `win.Frame`; `commit`, advance, `wait`, tick, `take_bgra`. |
| pdf_reader_integration/main.odin | Shared color, transparent clear `open`, `ticket_encode`, `end`, `ticket_submit` on `handle`. Flush registry before `commit`; `wait` and retire before indexing packed BGRA. |
| Emaki pdf_reader helpers/tests | `pass_begin` -> `make_color(.Private)` + `begin` + `open`. Lend the same encoder to host quads and ticket encoding; register `ticket_submit` while `.Encoding`, before `pass_finish` -> `end`, `stage_bgra`, `commit`, `wait`, `take_bgra`, `close`. If staging fails still submit and wait the ticket. `pass_discard` -> `end`, `discard`, `release_color`. BGRA to RGBA conversion stays in the consumer. |
| Emaki bento_view painter tests | Fixture + diagnostic passes (`make_diagnostic_pass` kinds Missing, RGBA, Sample_Only, BGRA) supply wrong format/size/usage/empty passes before a valid retry; `discard` never-submitted commands. |
| Emaki render_consumer | Private color, `stage_bgra` before `replace_before_commit`, `commit`/`wait`, local RGBA conversion. Cost tests reuse one color across closed commands, omit staging and observation, and require zero root/temp allocator calls over the whole loop. |

The coordinator must scan ported trees for residual `vendor:darwin/Metal`, `metal` imports and
native messages, and run its own parity suites. No port belongs in Gekko.

## Retry 6 repairs (attempt-5 failures from `.raven/gputest-pso4o75n`)

Shell access for `odin`, `mise`, `python3` and `.raven/raven` needed approval in this retry, so none
of the following was compiled or run. The coordinator must run `python3 -B gputest/check.py` from the
repository root.

- `gputest_test.odin` `fwd_target`: replaced `intrinsics.objc_send(..., (^NS.Object)(proxy), ...)`
  with a plain `ObjC.objc_msgSend` cast. `odin build -build-mode:obj` (used by `deps.py`, which
  also compiles `*_test.odin`) rejected the `objc_send` receiver (`deps-gputest`, `deps-consumer`,
  `deps-vectors` failures) while `odin test` accepted it. The new form is mode-independent.
- `check.py` replay negative check: it searched nm for `gputest.`, which Odin never emits (symbols
  are `_gputest::[file]::name`), so it could not fail. It now uses `linked_package(nm, "gputest")`,
  the same detector the consumer positive witness uses. The probe and consumer detectors were
  already switched to `linked_package` before this retry (the attempt-5 run used the older
  detector, which is why it reported the probes and consumer as unlinked).
- Expected effect: deps checks pass, probes and consumer are detected as linked, the baseline
  becomes clean and the Gate 6 controls run for the first time. Expect control-script issues next.

## Retry 7 repair (attempt-6 failures from `.raven/gputest-b5rfyx07`)

Shell access for `odin`, `mise` and `python3` needed approval and was not granted in this retry, so
nothing below was compiled or run.

- Cause of the 5 baseline failures (`deps-consumer`, `deps-vectors`, `test-gputest-{none,speed}`,
  `build-gputest-{vectors,consumer}-{none,speed}`): `gputest_test.odin` used
  `ObjC.objc_msgSend`, which `core:sys/darwin/ObjectiveC` does not declare (only
  `objc_msgSendSuper` is). Because `deps.py` and every `odin build` of an importer compile the
  package's `*_test.odin` files, this one error failed all of them.
- Retry 7 fix (superseded below): a file-private foreign binding of `objc_msgSend`.
- Everything else in the attempt-6 log passed (Lean, Quint check/directed/random/simulate, replay
  in both modes, probes, lifecycle tests), so the baseline should become clean and the Gate 6
  controls run for the first time. Expect control-script issues next.
- Coordinator: run `python3 -B gputest/check.py` at the repo root.

## Retry 8 repair (attempt-7 failures from `.raven/gputest-0ol3_tmb`)

Shell access for `odin`, `mise` and `python3` needed approval and was not granted, so nothing was
compiled or run in this retry. The coordinator must run `python3 -B gputest/check.py`.

- Cause of the same 5 baseline failures (`deps-consumer`, `deps-vectors`, `test-gputest-*`,
  `build-gputest-{vectors,consumer}-*`): the retry-7 foreign binding in `gputest_test.odin` was
  invalid. `@(private = "file")` is not an allowed attribute on `foreign import`, and a second
  foreign declaration named `objc_msgSend` conflicts with the one already declared by
  `base:runtime` (`Redeclaration of foreign procedure 'objc_msgSend'`). Test files are compiled
  into every importer, so the one error failed every build of the package.
- Fix: the foreign import and binding are removed. `fwd_target` now uses the compiler intrinsic
  `intrinsics.objc_send(ObjC.id, proxy, "forwardingTargetForSelector:", sel)`, which declares no
  foreign symbol and cannot conflict. No production code changed and no new export was added.
- All other attempt-7 checks passed (Lean, Quint, replay in both modes, probes, lifecycle tests).
  Control-script issues may surface once the baseline is clean.

## Retry 9 (tester)

`.raven/gputest-pso4o75n/deps-gputest.log` shows `objc_send` rejects an `ObjC.id`
receiver ("expected a named type with the attribute @(obj_class=...), got type
objc_object"). `fwd_target` in `gputest_test.odin` now uses a `^NS.Object` receiver and
return type, the form `pasteboard/pasteboard.odin` already compiles. Not compiled or run:
the shell required approval for `python3 -B gputest/check.py`. The now-unused `ObjC` import
was removed from the test file.
