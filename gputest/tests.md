# gputest tests

## Status

The last executed gate run is `.raven/gputest-1x6rt62x` (`.raven/gputest-check.log`): `GPUTEST CHECK
PASSED`, exit 0. It covered the previous source. The review of that run (`review.md`) rejected the
package for four gaps, and this retry changed sources, tests and the gate. **The shell in this
retry required approval for `odin`, `mise`, `python3` and `.raven/raven`, so none of the changes
below has been compiled or run.** They are unverified until the coordinator runs

    python3 -B gputest/check.py

from the repository root and reads `GPUTEST CHECK PASSED` with exit 0 and the new
`.raven/gputest-*/summary.json`. Expect compile fixes first, since every edit was made blind.

## What the gate checks

Gate 1, imports, privacy and linkage:

- Local imports per package match an allow-list (the consumer may import `..`, `gpu`, `paths`,
  `text`). Consumer, vectors and replay import no `vendor:darwin*`, `core:sys/darwin*` or `metal`
  and mention no `MTL.`, `NS.`, `objc` or `ObjC.` symbol. No exported `gputest` proc names a
  native type.
- `check_privacy`: `PIXEL`, `Fault_Plan`, `inject`, the Mach declarations, `objc_disposeClassPair`
  and both class-name constants must carry `@(private...)` (or sit in a private foreign block);
  `types.odin` mentions no `MTL.` and keeps `staging` opaque.
- Production packages `atlas bridge gpu ime layout metal pasteboard paths quad_store shapes
  surface text ui window images` never import `gputest`, by a source scan and by `deps.py`
  closures. `layout` has its own compile errors; the gate records that as a warning and keeps the
  source scan.
- `check_production_probes`: one real host executable per `gpu`, `paths`, `text`, `shapes` and
  `surface` calls the package entry points so the linker keeps them (built under
  `.raven/linkprobe-*`, a directory whose name does not contain the package under test). `nm -m`,
  `otool -L` and `strings -a` must show the package linked and neither `gputest` nor the observer
  class names. The linked consumer is the positive witness: it must show both class names, a
  `gputest.` symbol and Metal/Foundation. The linked replay must show no Metal, Foundation,
  libobjc, AppKit, `gputest.` symbol or class name.

Gate 2, Lean and the unobserved process:

- `lean prove`, then the Lean vector table is compared with an **independently regenerated** key
  union (8 small limits x widths -1..193 x heights -1..5, then the M grid, width neighbors and
  heights around `M / stride`, in first-seen order) and **all 15 columns** of a Python oracle,
  including `axis_ok`, the `Height` `row`/`stride`, the last offsets, the four fit columns and the
  `-1` absent sentinels. The production `vectors` binary must reproduce the same rows from the
  Python keys.
- `consumer-unobserved-{none,speed}`: a fresh process with `MTL_DEBUG_LAYER=0` running only
  `unobserved_timing`. It must print `UNOBSERVED registered=false blocks=0 intervals=20`: no
  observer class registration, no control block, 20 valid GPU intervals.

Gate 3, real GPU oracle (consumer, 18 cases, debug layer on and off):

- Existing: clear channels, shared/private parity, overlap order, quad count parity, invisible
  draws, scope rules, invalid inputs, allocation retry, diagnostic passes, reuse, concurrent
  observation, zero allocation, balance.
- New: `mixed_observed_pass` (128 quads + 1 prepared path + 1 sprite on one encoder: 1 open/end,
  4 vertex uploads / 4192 bytes, 1 fragment upload / 64 bytes, 4 draws, 130 instances, 11 ordered
  events, direct versus observed pixel parity, path and sprite pixels, and a cross-check of every
  count against `emit_quads_counted`, `paths.Path_Stats` and `text.Sprite_Stats`);
  `clear_only_and_scale_parity` (observed empty clear equals direct and the oracle, and 1x versus
  2x emission); `clear_sync_positive`; `gpu_interval` (invalid before the wait, valid after,
  invalid after close and for nil); `unobserved_timing`; `diagnostic_passes` now checks
  `gpu.color_target`, `gpu.check_overlay` for all four kinds, the wrong size and a nil target,
  and `gpu.encode_quads` rejection for `.Missing` and `.RGBA` with no encoder opened.

Gate 4, in-package tests (`gputest_test.odin`, `upload_test.odin`, `lifecycle/`):

- Observer: command proxy failure (`fault.proxy = 1`), encoder proxy failure after a real open
  (`fault.proxy = 2`, one real end, `.Observation` + `Discard_Required`), unended encoder unwind
  after the nested pool drained, overlapping open, duplicate `endEncoding`, use after end through
  an intercepted selector, balanced failure after one pass (`.Ok` + `Discard_Required`),
  forwarding target of both proxies queried directly (open on the owner thread non-nil; off-thread,
  ended and closed nil), a retained proxy released on a worker thread after the fixture was
  destroyed with `observer_live_blocks() == 0`, and owner/phase checked before a nil callback.
- Threads: `test_command_rejects_off_thread_and_after_close` really spawns a thread and requires
  `.Owner` from every owner operation, nil from `handle`/`renderer`/`target`, and unchanged state.
- `handle` in `.Encoding` and `.Sealed` with a real completion handler (`gpu.on_complete`) that
  fires exactly once; descriptor reuse across `.Clear` and `.Load` passes (one descriptor
  allocated); `gpu_interval` with synthetic NaN, infinite, zero, negative and non-increasing
  spans and after a failed wait; `clear_sync` success and each failure (command, encoder, wait
  error, pending, wrong size); `diagnostic_pass` on unbound and released owners; `target` after
  release and after destroy.

Gate 5, Quint: directed and random ITF replayed through the real lifecycle; `observedUnwindTest`
now contains an explicit `imb: true` witness and the gate requires it in the trace;
`quint simulate` traces are copied from `.raven/traces*` into `<run>/quint/simulate/` and the gate
fails if none exist.

Gate 6, controls, each in `-o:none` and `-o:speed` against SHA-256-recorded baseline binaries
(re-hashed after all controls; the summary lists the hashes):

- Source mutations, each rebuilt and compared with the unmodified baseline first: stride
  alignment, height bound, add bound, removed `Not_Staged` guard, observer vertex-byte undercount
  (expects `vertex_bytes expected 4192 actual 2096`). A mutant that does not compile is a failure.
- Unmodified-binary controls: `replay --itf` with `k[0].ph` set to Sealed after the first `begin`
  (exit 2 naming the step and `k[0].phase`), a truncated trace (exit 3); `vectors --expect` with
  `(M,65,1)` stride 512 -> 256 (exit 2 naming the key and `field=stride`), and decode rejections
  for a short row, an extra field, a duplicate key, a missing key, an extra key and a bad
  decision (exit 3); `consumer --expect` with `vertex_bytes` 4193, swapped `events[1]`/`events[2]`
  and `pixel[0]` = 1 (exit 2 with the exact diagnostic), plus malformed JSON, an extra top-level
  field, an extra event field and an unknown event kind (exit 3). Each program also re-runs its
  untouched input and must exit 0. `--only` is not passed with `--expect`, where it has no effect.

## Individual commands (the gate runs the same ones)

    .raven/raven lean prove gputest/Readback.lean
    mise exec -- lean --run gputest/Readback.lean
    .raven/raven quint check gputest/lifecycle.qnt
    mise exec -- quint test gputest/lifecycle.qnt --backend rust --seed 47 --max-samples 1 --out-itf '<dir>/{test}.itf.json'
    mise exec -- quint run gputest/lifecycle.qnt --backend rust --init init --step step --invariant safe --seed 47 --n-traces 100 --max-steps 50 --out-itf '<dir>/{seq}.itf.json'
    MTL_DEBUG_LAYER=1 mise exec -- odin test gputest -vet -o:none  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
    MTL_DEBUG_LAYER=1 mise exec -- odin test gputest -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
    (same for gputest/lifecycle; build gputest/{consumer,vectors,replay} with -vet at both -o levels)

## Known risks of the unexecuted changes

- Odin attributes: `private = "file"` combined with `default_calling_convention` on the two
  `foreign` blocks (`sample.odin`, `observe.odin`) is assumed valid. If the compiler rejects it,
  put `@(private)` on each foreign declaration instead; `check_privacy` accepts either form only
  when the attribute line contains `private`.
- `intrinsics.objc_send(ObjC.id, ObjC.id(proxy), "forwardingTargetForSelector:", sel)` in the
  forwarding test and `NS.Block_createLocalWithParam` in the completion test copy existing
  patterns but have not been compiled here.
- Real GPU numbers that could differ on other hardware: sprite and path interior pixels are
  checked with a tolerance of 1; `gpu_interval` requires `end > start > 0` for a 256x256 clear.
- `quint simulate` traces: the gate assumes new `.raven/traces*` entries. If the tool writes
  elsewhere the gate fails with a clear message instead of passing silently.
- The replay executable must link neither Foundation nor libobjc. If core:os pulls Foundation on
  this Odin build, the gate reports it and the requirement needs a decision.
