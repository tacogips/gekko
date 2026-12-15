# Scene painter implementation record

Status: source, proofs, model, replay, consumer, smoke, bench, probes and `check.py` are written
against the approved `design.md`. (Historical first-handoff status; later retries and runs are recorded below,
and the latest section is unverified for the same reason.) **Nothing had been compiled or executed by the implementer.** The
worker shell denied `odin`, `mise`, `python3`, `quint` and `lean` (every probe returned "requires
approval"), so per AGENTS.md all work was done with Read/Write/Edit/Glob/Grep and every command
below is *unchecked*; the coordinator must run them. See "Unchecked commands" at the end.

## Layout

| File | Role |
| --- | --- |
| `decide.odin` | Pure decisions: `Error`, `Facts`/`first_failure`, `generation_decide`, `list_fits`, `layout_for`, `capture_axis`, `plan_storage`, `clip_rect`, `pen_ok`, key canonicalization. No Metal, no allocator. The Lean oracle compares these. |
| `paint.odin` | Public types, `init`/`destroy`/`release`/`draw`, ordered admission (`admit`), binding, sprite cache, shared encode path. |
| `native.odin` | Draw native prevalidation (`native_check`, `extent_check`) and `capture`. |
| `host.odin` | `Host` and `hooks()`; the only place that casts the `window.run` context. |
| `hooks.odin` | Test instrumentation, entirely under `when SCENE_PAINT_TEST_HOOKS` (private flag, default false). |
| `Contract.lean`, `ContractDriver.lean`, `contract_test.odin` | Independent theorems, oracle rows, comparison against production decisions. |
| `painter.qnt`, `replay/` | Quint model and strict ITF replay against real transitions. |
| `*_test.odin` | Native tests; every file carries `#+test` so the object build excludes them. |
| `consumer/`, `smoke/`, `bench/`, `probes/` | External consumer, window smoke, benchmark, visibility compile probes. |
| `check.py` | The gate. |

## Decisions

1. **One backing block.** `init` plans offsets with checked arithmetic (`plan_storage`, header, quads,
   draws, 2*max_labels slots, four int arrays, each 16-aligned) and makes exactly one allocation with
   the caller's allocator through `mem.alloc`. `Painter.state` points at the `State` at offset 0.
   Overflow gives `.Capacity`, allocation failure `.Allocation`, and a failed init leaves the zero
   value. Sprite key strings and capture outputs are separate allocations with the same allocator.
2. **Admission is staged evaluation of one selector.** `admit` fills a `Facts` record stage by stage and
   calls `first_failure` after every stage, so no later fact is computed after an earlier failure.
   The Lean spec and the Odin oracle compare `first_failure` over all single faults and pairs. Native
   and label scans carry their own already-ordered error class in `Facts.native`/`Facts.labels`.
   Labels are validated per label in slice order: tint, clip, scaled pen (`Bad_Input`) then size,
   family, text (`Text`); the first failing label decides. This is my reading of "in slice order"; the
   alternative (all Bad_Input scans before any Text scan) is not implemented.
3. **Zero-area clips** are validated and their sprite is cached but no `txt.Draw` is emitted.
4. **Cache.** Slots are `2*max_labels`; the active list holds unique keys in first-use order. Lookup
   searches active then staged keys by hash then full key (bytes, size, tint, both scales, all
   canonicalized -0 to +0). `commit_stage` frees displaced owners once using a per-transaction mark.
   Failure frees only staged owners. `txt.upload` is used on unified memory; discrete memory uses a
   fresh `.Managed` shader-read texture populated by `replaceRegion` (unexercised here, see below).
5. **Binding.** Adapter init and first direct draw borrow the renderer, retain device and queue
   once each (+1) before pipeline creation and release both after pipeline destruction. Capture owns a
   private `metal.Renderer`. Any failed *cold* operation calls `unbind`, which returns to `Unbound` with
   no generation, extent or sprites. An adapter binding is never rolled back by a later draw failure.
6. **Capture.** Target (`.Private`, `{.RenderTarget}`, `.Tracked`) and buffer (`staging_bytes`, grow
   only) are staged and only swapped after the command completed and the rows were copied; the output
   is allocated before commit; the command is committed once and waited on here only; failure after
   commit always retires first. A command that was created but never committed is counted as `Drop`.
7. **Adapter.** `host_init` binds before `on_init`; any rejection unbinds only this attempt and no
   session is recorded. Accepted sessions record `(Host, window)`; `draw` forwards only for that pair;
   `close` consumes the pair once, calls `on_close`, then destroys the painter.
8. **Hooks** are counters and one-shot faults at acquisition sites (`Renderer`, `Pipeline`, `Upload`,
   `Target`, `Buffer`, `Command`, `Encode`, `Blit`, `Completion`). In-package tests read private state
   directly. The disabled branch keeps private same-named enums only so call sites compile.
9. **Gate.** `check.py` indexes every command log in `.raven/scene-paint-check.log` (running ->
   finished/COMPLETE with run identity and exit), keeps all evidence under
   `.raven/scene-paint-check.<id>/`, runs debug (`-debug -o:none`) and speed (`-o:speed`) with `-vet`,
   Metal validation, tracked memory, bad memory fatal and one test thread, and applies eleven
   single-edit controls to private copies after a clean baseline.

## Test, proof and model inventory

* Lean (`Contract.lean`): layout, capacity, generation, dyadic clip coverage and first-failure
  theorems; `ContractDriver.lean` emits 1631 keyed rows (counts in `oracle_counts.json`); `contract_test.odin`
  enumerates the key sets independently and compares them with `layout_for`, `list_fits`,
  `generation_decide`, `clip_rect` + `text.plan_draw`, and `first_failure`. The real-to-integer step
  of the clip theorem is argued in a comment, not proved; float rounding, shaping and GPU are out of scope.
* Quint (`painter.qnt`): 14 directed runs and the `safe` invariant; `replay/` replays real init,
  capture, release, destroy and draw (hand-built `window.Frame` over a real fixture) and compares the
  tuple after every step. The adapter is covered by `adapter_test.odin` with the fake backend, not by replay.
* Native tests: admission rows, lifecycle, cache, allocator sweeps, fault injection, adapter, real
  pixel evidence (raw BGRA pairs + JSON under `SCENE_PAINT_EVIDENCE`), stability, hit-test edges.
* `consumer/` (no native imports), `smoke/` (`activate=false`, frontmost PID sampling, `NSApp.isActive`
  observer), `bench/` (plain and counted), `probes/` (one compile probe per private symbol).
* Known soft spots for the first compile: `setRenderTarget*` setters used by `native_check_rows`, raw
  `objc_send` NSWorkspace calls in smoke, Quint spread/`replaceAt` syntax, Lean `omega`/`simp` steps,
  and `defer if` forms in `execute_draw`/`capture`.

## Missing or unverified evidence (state of this handoff)

* No compilation, test, proof, model, replay, smoke or benchmark result exists. Every claim above about
  behavior is by inspection only.
* Discrete-GPU upload path (`upload_sprite` managed branch) cannot be exercised on this hardware.
* Window smoke proves execution and completion, not visibility.
* Hardware memory architecture is recorded by the bench and manifest only when the gate runs.

## Unchecked commands (for the coordinator)

```
mise exec -- python -B scene_paint/check.py
.raven/raven lean prove scene_paint/Contract.lean
odin build scene_paint -build-mode:obj -no-entry-point -vet -o:speed -out:.raven/sp.o
odin test scene_paint -vet -debug -o:none -define:SCENE_PAINT_TEST_HOOKS=true \
  -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
```

## Retry 1 (check run scene-paint-check.nim1sjra)

Failure: `lean-prove` exit 1, log `.raven/scene-paint-check.nim1sjra/logs/005-lean-prove.log`. It listed only
linter/deprecation errors, with no failed proofs: five unused hypothesis names (`hw`, `h0`, `hy0`, `hw`, `hc`)
and deprecated `if_neg`/`if_pos`.

Repairs in `Contract.lean`:
* The five unused hypotheses are now `_`-prefixed. `omega` still uses them implicitly.
* `gen_next_rejected` and `gen_next_accepted` use `simp [hne]` and `simp [hok]` instead of the deprecated lemmas.

Repair in `paint.odin`: the nested `mix` parameter `h` shadowed the enclosing local in `key_hash`. It is now `acc`,
which removes a possible `-vet` shadowing failure.

Not re-run: this shell denied `.raven/raven`, `python3`, `sed` and `odin`, so the edits were made with Edit only. The
check stopped at step 5, so Quint, Odin build/test, smoke and bench have never run. The coordinator must re-run
`mise exec -- python -B scene_paint/check.py` and read `.raven/scene-paint-check.log`. Later stages may reveal
further blockers.

## Retry 2 (check run scene-paint-check.a2zs73_7)

Progress since retry 1: Lean prove, Lean olean, Lean driver, Quint typecheck, directed `quint test` and random
`quint run` all exited 0. `build-package-debug` exited 0 as well.

Failure: `package-debug: local closure [...] adds ['paths']`, a gate failure in `check.py` and not a production
defect. No production file imports `paths`. Odin parses the `_test.odin` files of imported packages when building a
non-test target, and `text/interleave_test.odin` imports `../paths`. The `-export-dependencies` output therefore lists
the `paths` sources. The same parse-only effect would apply to any package that a dependency's test file imports.

Repair, `check.py` only: `check_closure` now accepts an extra directory only if every importer is a `_test.odin` file
in a reviewed dependency package. That importer cannot be in the root package under test, and it cannot be a
production file. The importers are found by scanning the closure directories for relative imports of that directory.
Accepted directories go to the manifest as `parse_only_dirs`. A production import of `paths`, or one from the
`scene_paint` test files, still fails the gate. Scene_paint's own import allow-list is checked separately, so a real
dependency cannot slip in this way.

Not re-run: this shell refused `mise exec -- python -B scene_paint/check.py`, so the repair is unverified. The
earlier stages passed, but the Odin test, speed, consumer, smoke, bench, replay and negative-control stages have not
run. The coordinator must re-run the check and read `.raven/scene-paint-check.log`. Later stages may show more
blockers.

## Retry 3 repair

Failure: `consumer-test-debug` exited 1 (log `.raven/scene-paint-check.71i5kfpj/logs/016-consumer-test-debug.log`).
Odin reported `lifecycle_test.odin(211:49) Syntax Error: Expected 1 expression`. The cause was a bare composite
literal, `!= [4]int{0, 0, 0, 255} {`, in an `if` header, which is ambiguous with the block brace. This is a test
source defect, not a production one. Test files of the package under test are parsed when the consumer test builds.

Repair: the literal is now parenthesised, `!= ([4]int{0, 0, 0, 255}) {`. No assertion changed, so the test stays
independent. I grepped every `if`, `for` and `switch` header in `scene_paint/**/*.odin` for the same pattern. The
other composite literals sit inside call arguments or parentheses, which Odin accepts.

Not re-run: this session denied `mise exec -- python -B scene_paint/check.py`. Checks 001-015 (Lean, Quint,
package and consumer builds, otool) passed in the failed run. Everything from 016 on has no evidence from this
attempt: consumer test, package tests in debug and speed, replay, smoke, bench and negative controls. The
coordinator must re-run the check and read `.raven/scene-paint-check.log`.

## Retry 4 repair

Failure: `consumer-test-debug` exited 1 (log `.raven/scene-paint-check.6ir3ewr7/logs/016-consumer-test-debug.log`).
Odin reported `c2_support_test.odin(103:2) Error: Direct shadowing of the named return value 'px'`.
`c2_cap_raw` declared `px, err := capture(...)` in the top scope of a proc whose return value is named `px`.
This is a test source defect. No production code changed.

Repair: `err` is declared first (`err: Error`) and the call assigns with `px, err = capture(...)`. No assertion changed,
so the test stays independent. I read every named-return proc in `scene_paint/**/*_test.odin`, `bench/` and `consumer/`
for the same pattern. None of the others redeclares a named return in its top scope.

Not re-run: this session requires approval for `mise exec -- python -B scene_paint/check.py` and for direct `odin`
commands, so neither ran. Checks 001-015 (Lean, Quint, package and consumer builds, otool) passed in the failed run.
Everything from 016 on has no evidence from this attempt: consumer test, package tests in debug and speed, replay,
smoke, bench and negative controls. The coordinator must re-run the check and read `.raven/scene-paint-check.log`.

## Retry 6: unit-debug failures (fault_sites_warm_capture, hit_edges_before_after_paint)

Log: `.raven/scene-paint-check.log` -> run `scene-paint-check.jlcba5ut`, `047-unit-debug.log`.
Everything before the unit step passed (Lean, Quint typecheck/directed/random, builds,
consumer, dependency, reverse-dependency and probe controls).

Root cause was one test defect, not a production defect:

- `fault_sites_warm_capture` ran the `Target` case (64x48) before the `Buffer` case. The staging
  buffer only grows, so the `Buffer` case at 64x48 never reached the acquisition site. The capture
  succeeded (`site Buffer: None`), the test's `px` was then overwritten by the retry without
  `release` (the 12 KiB leak at `native.odin` `capture()` output allocation), and the armed
  `Buffer` fault stayed armed in the global hook state.
- The stale armed fault was consumed by the next test that created a staging buffer,
  `hit_edges_before_after_paint`, which reported `err == .Metal` from `c2_cap_raw`.

Fix (test only, `alloc_test.odin`):

- The `Buffer` case now uses a 128x96 extent, strictly larger than every earlier case.
- Each case asserts `hooks_armed() == .None` after the capture (an unreached site is now a direct
  failure, not a cross-test leak) and then disarms.
- `px` is released after the first (failing) capture before the retry reassigns it.

Production code is unchanged. Not re-run by this worker (shell unavailable); the coordinator
must re-run `mise exec -- python -B scene_paint/check.py` to confirm unit-debug, unit-speed,
smoke, bench and negative-control steps, which had not yet executed after the unit-debug failure.

## Retry 7: replay-directed-debug failure (modeConflictTest step 7)

Log: `.raven/scene-paint-check.log` -> run `scene-paint-check.07e04ik8`, `050-replay-directed-debug.log`.
Checks 001-049 passed (Lean, Quint, builds, consumer, dependency and probe controls, unit-debug, replay build).

Root cause was a replay harness defect, not a production defect. `do_capture` in `replay/main.odin` failed with
"capture must not touch a pending draw command" whenever `has_pending` was true after the call. In
`modeConflictTest` a capture is rejected with `Not_Ready` while a draw is legitimately pending, and the model
expects `pending == 1` afterwards.

Fix (replay only): `do_capture` records `pending_before := s.has_pending` and fails only if the pending state
changed across the capture. The model's own `pending` comparison in `finish` is untouched, so the independent
oracle is unchanged. Production code is unchanged.

Not re-run: this session denies `mise exec -- python -B scene_paint/check.py`. Evidence from `replay-directed-debug`
onward (remaining directed traces, random replay, unit-speed, smoke, bench, negative controls) has not executed.
The coordinator must re-run the check and read `.raven/scene-paint-check.log`.

## Retry 8 (bench counted build)

- Log: `.raven/scene-paint-check.log`, run `scene-paint-check.yetv5axh`, `COMPLETE exit=1 commands=87`. Steps 001-086 exited as expected
  (Lean, Quint, unit and replay in debug and speed, 11+ probes, negative controls, smoke, uninstrumented bench). Step 087
  `build-bench-counted-speed` failed: `bench/main.odin(242:3) Redeclaration of 'c'`. Two `when BENCH_COUNTS {}` blocks in
  `run_scale` both declared `c :=` and `when` opens no scope.
- Fix: the capture-phase block now uses `cc`. Test-only change in `scene_paint/bench/main.odin`; no production, model, proof or
  check.py change, and no assertion weakened.
- NOT RUN: the coordinator shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"). Unverified: the counted bench
  build and run (`bench-counted-run`, expects `BENCH_DONE counted=1`) and whatever follows it in check.py. Treat the gate as passing
  only when the log ends with `COMPLETE run=<id> exit=0`.

## Retry 9 (negative-control baseline)

- Log: `.raven/scene-paint-check.log`, run `scene-paint-check.dic9fiom`, `COMPLETE exit=1 commands=89`. Steps 001-088 passed (Lean, Quint,
  unit/replay/smoke in debug and speed, probes, uninstrumented and counted bench). Step 089 `control-layout-guard-baseline` failed
  with a build error, not a test failure: `text/interleave_test.odin` imports `"../paths"`, and the mutation copy symlinked
  `text` but not `paths`.
- Fix: `mutation_copy` in `scene_paint/check.py` also symlinks the read-only sibling `paths` into the copy. Test harness only; no
  production, model, proof or assertion change. Mutations still apply only to the copied `scene_paint`.
- NOT RUN: the shell denied `mise exec -- python -B scene_paint/check.py` ("requires approval"). Unverified: every negative control
  (baseline then mutant) after step 088. The gate passes only when the log ends with `COMPLETE run=<id> exit=0`.

## Retry 10 (ineffective control: reverse-labels)

- Log: `.raven/scene-paint-check.log`, run `scene-paint-check.hvzm4gdm`, `COMPLETE exit=1 commands=100`. Steps 001-099 passed, including every
  other negative control. Step 100 `control-reverse-labels-mutant` exited 0 (expected failure): the control was ineffective.
- Root cause: `pixels_label_order` only compared `[p,q]` against `[q,p]` and required them to differ. Reversing the draw array inside the
  painter swaps both captures, so the pair still differs and the test passed under the mutant. This was a test weakness, not a production defect.
- Fix (test only, `scene_paint/pixels_test.odin`): added an absolute order assertion. At pixels where both solo images have ink, the
  `[p,q]` composite must be nearer q's solo pixel than p's (majority), and `[q,p]` nearer p's. The reversed-draw mutant inverts both
  majorities and now fails; the unmutated painter draws in slice order and satisfies them. check.py, production, model and proofs unchanged;
  no assertion weakened.
- NOT RUN: this shell refuses `odin test` and `mise exec -- python -B scene_paint/check.py` ("requires approval"). Unverified: the new
  assertion against the real baseline (a majority-distance heuristic on blended text edges) and the controls after step 099. The gate
  passes only when the log ends with `COMPLETE run=<id> exit=0`.

## Retry 11 (reverse-labels control still ineffective)

- Log: `.raven/scene-paint-check.log`, run `scene-paint-check.65kfyrbr`, `COMPLETE exit=1 commands=100`. Only failure: `control-reverse-labels-mutant`
  exited 0 although the baseline passed and the Retry 10 absolute-order assertion was present.
- Root cause: the mutation reversed `st.draws` after `build_draws` in `paint.odin` (the window draw path) only. `pixels_label_order` captures through
  `native.odin` (offscreen), which has its own `build_draws` call site, so the mutant never altered the captured pixels. The test was sound; the control
  edit hit the wrong site.
- Fix (check.py only): the mutation now reverses the array inside `build_draws` itself (single shared helper used by both draw and capture), so both
  paths are mutated. No production, test, model or proof change.
- NOT RUN: the shell refuses `mise exec -- python -B scene_paint/check.py` ("requires approval"). Unverified: the mutant now fails inside
  `pixels_label_order`, and the gate end to end. Pass only when the log ends with `COMPLETE run=<id> exit=0`.

## Retry 12 (ineffective control: bypass-cache-key)

- Log: `.raven/scene-paint-check.log`, run `scene-paint-check.3vsqjvsj`, `COMPLETE exit=1 commands=102`. Steps 001-101 passed, including the
  reverse-labels control. Only failure: step 102 `control-bypass-cache-key-mutant` exited 0 (expected failure).
- Root cause: `key_equal` begins with `a.hash == b.hash`, and `key_hash` mixes the tint. Removing `a.tint ==` alone therefore changes nothing,
  because differing tints already differ in hash. The test (`cache_key_tint_change_misses`) was sound; the mutation was too weak.
- Fix (check.py only): the control now applies two matched edits, dropping `a.tint` from `key_equal` and the tint loop from `key_hash`, so
  white and half-alpha labels alias to one key and the test's hit/miss counts diverge. No production, test, model or proof change.
- NOT RUN: this shell refuses `mise exec -- python -B scene_paint/check.py` ("requires approval"). Unverified: the mutant now fails inside
  `cache_key_tint_change_misses` and the gate end to end. Pass only when the log ends with `COMPLETE run=<id> exit=0`.

## Review repair (review.md B1-B4 and cleanups; run `scene-paint-check.n5ib19kt` passed 110/110 but was not approved)

Status of this section: **written with Read/Write/Edit only; nothing below was compiled or run** (this shell asks for
approval for `odin`, `mise`, `python3`, `sed`, heredocs and pipes). The earlier "nothing has been compiled" header is
historical; runs `n5ib19kt` and earlier did compile and execute the previous revision. Everything changed here is unchecked.

- **B1 allocation evidence.** `Event.Scratch` is deleted from both branches of `hooks.odin` (it was never incremented) and from
  `alloc_test.odin`/`bench`. `bench/main.odin` in the counted build (`-define:SCENE_PAINT_TEST_HOOKS=true`) installs one
  `mem.Tracking_Allocator` as `context.allocator`, so the painter allocator is that tracker. Around the unchanged warm loops it asserts
  draw: 0 allocations and 0 frees; capture: exactly `iters` allocations and `iters` frees (one owned pixel slice each, released), then
  0 leaks and 0 bad frees at exit (exit 1 otherwise). The plain speed build is not wrapped, so its timings carry no tracker cost.
  `alloc_warm_paths_tracked` repeats the same accounting as a unit test with an explicit tracked painter allocator.
  `smoke/main.odin` wraps the whole run in a tracking allocator and exits 3 on any leak or bad free.
- **B2 machine and device identity.** `check.py` sets `BENCH_MACHINE` from `sysctl -n hw.model`, `platform.machine()` and the macOS
  version and rejects any row with an empty or `unknown` machine. Bench rows now carry `device` (Metal device name) and `unified_memory`;
  the gate requires them and requires all rows to agree. `manifest.json` gains top-level `device_memory_architecture` and
  `unexercised_hardware_paths` (the managed-texture sprite upload branch when the device is unified, otherwise the shared branch;
  plus multi/external GPU renderer mismatch). A missing record fails the gate.
- **B3 coverage.** `batch_test.odin`: `batch_boundary_quads` (127/128/129 opaque non-overlapping fills, every fill's pixel and its
  clear neighbour verified, capture == borrowed-frame draw) and `batch_boundary_labels` (127/128/129 labels with unique cache keys,
  ink required inside every clip incl. the overflow batch, and the sum of per-clip changed pixels must equal all changed pixels).
  `text.SPRITE_BATCH_CAP` is private to `text`, so the test mirrors `127` and pins `metal.QUAD_BATCH_CAPACITY` with `#assert`.
  `native_check_rows` gains: nil attachment-0 texture (`Bad_Input`), `renderTargetHeight` mismatch, `.Memoryless`, multisample and
  2D-array textures (`Metal`). Multisample uses sample count 4, the count Apple GPUs build (the repo's text and gputest probes use it);
  any count other than 1 takes the same rejected branch. Construction failure fails the test, it does not skip. Probes added for
  `hooks_armed`, `Mode_Observed` and `Key_Observed` (`expect.json` updated); `check.py` REQUIRED_TESTS names the new tests.
- **B4 index corruption.** `check.py` detects `os.path.samefile(stdout, LOG_INDEX)`. When stdout is the index, the `RUN/DIR/MANIFEST/
  STARTED/STATUS/LOG/COMPLETE` lines go only through flushed stdout (no second descriptor, no truncation); otherwise they are written
  to the index file directly. A clean copy is always written to `<evidence>/index.log`.
- **Cleanups.** `encode_scene` (paint.odin, `@(private)`) is the single build-draws + encode + count routine used by `execute_draw` and
  `capture`; `native.odin` no longer imports `text` (reviewed import set in `check.py` updated). Capture readback buffer uses
  `MTL.ResourceOptions{.HazardTrackingModeTracked}` (Shared storage is the zero value). The theorem control regex now matches a
  single-line `theorem <name> ... := by` header, so `broken_theorem` names the theorem that was actually broken.
- **Unchecked, highest risk first:** (1) `MTL.ResourceOptions{.HazardTrackingModeTracked}` enum member name has no precedent in this repo;
  if it fails to compile, revert to `MTL.ResourceOptions{}`. (2) `batch_boundary_labels` assumes 129 unique sprites fit the text atlas/cache
  and the 256-label painter capacity. (3) The smoke leak check assumes `window.run` frees everything it allocates through
  `context.allocator`. (4) Memoryless texture creation on this device. (5) `alloc_warm_paths_tracked` assumes a warm draw never allocates.
  (6) The whole gate, `-vet` shadowing/unused rules for the new code, and the Lean/Quint/replay steps (untouched by this change).
  Run: `mise exec -- python -B scene_paint/check.py > .raven/scene-paint-check.log 2>&1`, then read the log and the per-command logs.
