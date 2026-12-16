# pixel_buffer test-stage evidence

The [independent review](review.md) records the final successful run after these development notes. Run `mise run verify:pixel-buffer` on a Metal-capable Mac to repeat it.

## Independent retry (2026-12-16)

The full gate remains **unverified**. From the checkout, I set `ODIN_BUILD_ROOT=/private/tmp`,
resolved `root=$(python3 -B scripts/odin_paths.py)`, created a private `run.*` directory under
that root, and set `TMPDIR`, `TMP`, `TEMP` and `MISE_CACHE_DIR` inside it. The foreground command
`mise exec -- python3 -B pixel_buffer/check.py` exited **1**. Its complete outer log, including
the final status, is `.raven/pixel-buffer-test-check.log`; the gate's complete log and manifest
are `.raven/pixel-buffer-20261216-082100-65378/check.log` and
`.raven/pixel-buffer-20261216-082100-65378/manifest.json`. Odin, Lean, Quint and SDK version
checks exited 0, then `sysctl -n hw.model` exited 1 with `Operation not permitted`. All subsequent
stages were skipped by the fail-closed gate and are not passing evidence for this retry.

`mise run build:raven` also exited **1** in this sandbox, both with the default build root
(`.raven/pixel-buffer-test-raven-build.log`) and with the private temporary environment above
(`.raven/pixel-buffer-test-raven-build-retry.log`): Odin could not create its temporary
directory. Attempting the configured `$ODIN_BUILD_ROOT` root failed to create
the private run directory due to sandbox permissions. No production files were modified.

The implementer's targeted Quint mutation log `.raven/pixel-buffer-targeted/result.log` reports
a clean replay and the two predicted divergences, but it is not a substitute for the complete
gate. The previous coordinator log `.raven/pixel-buffer-check.log` predates that fix and stopped
at the Quint mutation stage. The coordinator must rerun `mise run build:raven`, the full
`mise exec -- python3 -B pixel_buffer/check.py`, and `mise run test` after integration on a host
that permits the required `sysctl` and Metal operations. Preserve each complete log and final
exit status. No new tests or gate changes were validated in this retry.

> **Round 2 note.** The sections below are historical records of earlier rounds. The current test and gate
> inventory is in `implementation.md` ("Round 2: response to review.md"). In round 2 `check.py` was rewritten
> (own log under the artifact directory, exact closures and otool allowlists, Metal validation class evidence,
> widened vectors, guided Quint replay with edge counters, five new mutation controls, per-path benchmark counts)
> and ten native tests were added. None of it has been executed by the author; the coordinator's `check.py` run is
> the first evidence.

## Update (round 5 test pass): consumer fixture fix reviewed statically, nothing executed by me

**Not run by me.** `mise exec -- python -B pixel_buffer/check.py` and plain `python3 -B pixel_buffer/check.py`
were both refused for approval. I have no exit status or log of my own. I changed no production file and no gate.

**Log evidence (command node, run `pixel-buffer-20261216-075936-33016`, `.raven/pixel-buffer-check.log`, `exit 1`).**
Static, Lean, vectors, Quint, replay and `probe-debug` passed. `consumer-debug` exited -5 (trap) at 0.4s, after
`CASE reject_nonplanar_non_bgra FAIL status=Input`. The `TRACE` markers ended at `negative`, so the crash was in the
negative group. Cases before it (`copy_*`, `lifetime_*`, `unsubmitted_frame_cancel`, `reject_nil_source`,
`reject_planar_420`, `reject_double_draw`, `reject_bad_alpha*`) all printed PASS.

**Static review of the fix** (`consumer/source.odin:132-142`, `consumer/main.odin:442-445`).
- `make_other_format` tries 32RGBA (0x52474241) and 32ARGB (32) IOSurface-backed, then plain
  `CVPixelBufferCreate` of 32ARGB with nil attributes. All three are nonplanar and not BGRA, so the format gate
  must answer `Format` before any surface decision (same reasoning as `decisions.odin:79`).
- The case now asserts `created == true` in the same `report`, so a fixture failure shows as FAIL with
  `created=false` instead of a nil `CFRelease` trap. The release is guarded by a nil check. This is the correct shape.
- Weak spot: the same fixture limitation (this host will not create 32RGBA) was already seen in
  `source_test.odin`, where round 4 added the same plain-create fallback. The fallback buffer is not IOSurface-backed,
  so this case no longer proves "IOSurface-backed non-BGRA is rejected"; it proves only that the fourcc gate precedes
  the surface check. That is acceptable but should be stated in any review.
- Not confirmed: that `CVPixelBufferCreate` is declared in the consumer's foreign block with the arity used here
  (allocator, w, h, format, attrs, out). A compile error would fail `deps-consumer`/`build-consumer` first.

**Still unproven.** The cases after `reject_nonplanar_non_bgra` (`reject_wrong_owner_ticket`,
`reject_invalid_index`, `reject_copied_pool`, `destroy_busy_while_live`, then cache pressure, counts, allocator,
teardown) have never run since the trap. `consumer-speed`/release builds, `bench-counts` and every mutation control
have not passed in any run. Also unconfirmed: whether `test-pixel_buffer-debug` still passes 17/17 with the round-4
`source_test.odin` fallback (the last log reached the consumer, so the debug and speed package tests passed there).

**Next action for the coordinator:** `mise exec -- python -B pixel_buffer/check.py`; read the first failing stage in
`<artifacts>/check.log` and `<artifacts>/consumer-debug.log` (the last `TRACE` line and the last `CASE` line name the
case); then `mise run test`. Nothing in this section is a pass.

## Update (round 4 test pass): the round-3 fixture fix did NOT work; fixture widened, nothing executed by me

**Not run by me.** `mise exec -- python3 -B pixel_buffer/check.py` was refused for approval. No exit status of my own.

**Correction to the previous notes.** `.raven/pixel-buffer-check.log` is now run `pixel-buffer-20261216-075750-30729`
(started 07:57:50, `exit 1`). `source_test.odin` was last written at 07:56:36, so this run **includes** the
`CVPixelBufferCreateWithBytes` fallback. It still fails identically: `test_non_bgra_formats_rejected`,
"could not create a synthetic buffer of format 0x52474241", `Finished 17 tests ... 1 test failed`
(16 pass, under `MTLDebugDevice`/`MTLDebugCommandBuffer`). The earlier claim that the log "predates the fix" was wrong.
So this host's CoreVideo refuses 32RGBA both IOSurface-backed and bytes-backed (cause not confirmed).

**Change I made (test fixtures only, no production, no gate):**
- `source_test.odin` `make_format_buffer`: after the IOSurface create fails, it now tries plain
  `CVPixelBufferCreate` with nil attributes, then the bytes fallback. The format gate runs before any surface decision,
  so a plain buffer is sufficient to prove the rejection.
- `pool_test.odin` `test_non_bgra_formats_rejected`: formats are now 32RGBA, 32ARGB (0x20), 24RGB (0x18), 8-bit luma
  (0x4C303038) and 64RGBAHalf (0x52476841). Unavailable formats are skipped, every created one must return `Format`,
  and `created >= 2` is asserted, so the test cannot pass vacuously.

**Unverified.** Compile (shadowing/unused under `-vet -strict-style`: `rc` is still used) and runtime. Expected: ARGB and
at least one more format are creatable. If `created` is below 2, the message prints the count. Every stage after
`test-pixel_buffer-debug` remains unrun against current code.

**Next action:** `mise exec -- python -B pixel_buffer/check.py`, read the first failure in the new log, then `mise run test`.

## Update (round 3 test pass): format-fixture fix reviewed statically, nothing executed by me

**Not run by me.** `mise exec -- python3 -B pixel_buffer/check.py` was refused for approval, so I have no
exit status or log of my own. I changed no production file and no gate this pass.

**Log evidence (command node, run `pixel-buffer-20261216-075602-29036`, 3302-byte
`.raven/pixel-buffer-check.log`, `exit 1`).** `test-pixel_buffer-debug` ran under "Metal API Validation
Enabled": `Finished 17 tests ... 1 test failed`, the failure being `test_non_bgra_formats_rejected`
(`pool_test.odin:553`, "could not create a synthetic buffer of format 0x52474241"). That is a fixture
failure, not an importer verdict: `CVPixelBufferCreate` was never asked for anything the OS refused in the
importer. The other 16 tests passed.

**Static review of the fix (`source_test.odin:95-113`).**
- `CVPixelBufferCreateWithBytes` is declared at `source_test.odin:16` with the correct arity (allocator,
  w, h, format, base, pitch, release, refcon, attributes, out).
- The fallback uses a `@(static)` 16 KiB scratch array (64x64x4), guards `w, h <= 64`, and passes pitch
  `w*4`. Both formats (0x52474241 RGBA, 0x20 ARGB) are 4 bytes per pixel, so the pitch is valid. The
  test's 4x4 buffers fit.
- The test releases each buffer inside the loop, so the shared scratch is never aliased by two live
  buffers. The release callback is nil, which is correct for static storage.
- The expected status stays `Format`. `decisions.odin:79` rejects on fourcc before any surface or layout
  decision, so a non-IOSurface buffer cannot change the verdict. The test therefore still proves the gate
  rather than a different rejection. Caveat: it no longer proves "IOSurface-backed RGBA is rejected";
  a bytes-backed buffer reaches `Format` only because the format gate runs first. If the adapter ever
  reads the surface before the fourcc, this test would report `Layout` and fail, which is the desired
  tripwire.

**Unproven, fails closed:** speed-mode tests, deps/otool gates, Lean (`failPrefix`/`failStatus`), vectors,
Quint (`step`), replay, consumer under validation, the 16 mutation controls and the benchmark. Expected
first-contact risks are the ones in `implementation.md` (Metal selector names in
`test_target_aliasing_rules`, Quint random `step` syntax, mutation-control failure-line text).

**Next action for the coordinator:** `mise exec -- python -B pixel_buffer/check.py`, then read
`<artifacts>/check.log` (stdout carries the same lines) and `mise run test`. Nothing here is a pass.

## Update (round 2 test pass): nothing executed by me, Round 2 changes are unverified

**Not run by me.** `python3 -B pixel_buffer/check.py` and every other toolchain command was refused for
approval. I have no exit status or log of my own. I changed no production file and no gate this pass.

**Last evidence is stale.** `.raven/pixel-buffer-check.log` (13834 bytes, 07:33, artifacts in
`.raven/pixel-buffer-20261216-072754-87152`) ends `pixel_buffer check: PASS`, `exit 0`, with the 11 round-1
mutation controls each clean then killed (for example `owner-first` killed by `test_rejection_precedence`).
`check.py` was rewritten at 07:53, after that log, so the PASS does not cover Round 2: the new log location
(`<artifacts>/check.log`), the 10 new native tests, MTLDebug class evidence, the widened vectors, guided Quint
`step`, EDGES counters, the five new mutation controls and the per-path bench counts.

**Static check not completed.** I could not confirm the Metal selectors that `test_target_aliasing_rules` uses
(`pool_test.odin:658-669`: `newTextureViewWithPixelFormat`, `newBufferWithLength`, `Buffer.newTextureWithDescriptor`).
Only `newTextureWithDescriptor` on the device is used in production (`pool.odin:309`). My search of the Odin Metal
bindings was blocked by the sandbox. A compile error there would fail `odin-test` first.

**Next action for the coordinator:** run `python3 -B pixel_buffer/check.py`, read `<artifacts>/check.log` (stdout
carries the same lines), then `mise run test`. If `odin-test` fails at `pool_test.odin:658-669`, fix the selector
names against the bindings. Treat Round 2 as unproven until that run passes.

## Status (round 1 record): static review and gate strengthening only — nothing was executed

In this session every shell command that runs a toolchain (`odin`, `python3`, `lean`, `quint`,
`otool`) was refused for approval, and the harness offers no other way to run them. I therefore
could not reproduce any pass or fail. No claim below is a measured result. Every item under
"Not run" is for the coordinator to run. Nothing was run to completion, so there is no log path or
exit status to cite. `.raven/pixel-buffer-check.log` did not exist.

No production source was modified (`api.odin`, `cv.odin`, `draw.*`, `pool.odin`,
`decisions/decisions.odin`, `Decisions.lean`, `lifecycle.qnt`, `replay/`, `vectors/`, `consumer/`,
`probe/` are untouched). I changed two things: the gate `check.py` and one new test file.

## Update (seventeenth test pass): Retry 17 (bench wording gate) checked against a real log, gate not re-run by me

**Not run by me.** `python3 -B pixel_buffer/check.py` was refused for approval, so I have no exit status or
log of my own for the full gate. I changed no production file and no gate this pass.

**Log evidence (command node, run `pixel-buffer-20261216-072122-76575`, predates Retry 17).** Every stage
through `consumer` exited 0: odin-test, deps, builds, otool, visibility (positive 0, four negatives 1 as
intended), `lean-prove` (53.5s), `vectors-odin`/`vectors-lean`, `quint-check`, eight `quint-test-*`,
`quint-run-0`, `replay-directed`, `replay-random`, `probe`, and `consumer`. `consumer.log` ends with
`CONSUMER cases=39 passed=39 failed=0 leaks=0`, so Retries 13 and 14 held. `bench-speed` exited 0 and then
the gate failed on its own wording check.

**Retry 17 checked against that log.** `bench-speed.log:16` reads
`Finished 1 test in 2.879984s. The test was successful.` The new condition at `check.py:451` needs
`Finished 1 test\b` and either success sentence, so it matches this line. The log also has the four
`BENCH path=` rows (direct and copy, 1024x1024 and 1920x1080), `SAMPLES` and `HARDWARE` lines
(`device=Apple M4 unified=true`, `counters=false`), and no `leaked` or `bad free` text. So every other
`bench_stage` check for `bench-speed` is satisfied by the existing log. Zero or many tests still fail.

**Observations, no assertion added.** Direct median total is 0.68 ms at 1024x1024 and 0.99 ms at 1920x1080
against Copy 1.91 ms and 3.07 ms, with large outliers (p95 up to 36 ms) from a laptop under load. The gate
correctly asserts no speedup. Samples are from one run on one machine, so treat them as context only.

**Still unproven.** `bench-counts` (counters build: locks equal unlocks, nonzero mapping attempts, upload
calls, bytes and flushes) and the 11 mutation controls have never executed. Expect first-contact failures.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read `.raven/pixel-buffer-check.log`
and the newest `.raven/pixel-buffer-*/bench-counts.log`, then `mise run test`. Nothing here is a full pass.

## Update (fourteenth test pass): Retry 14 (three consumer cases) reviewed statically, nothing executed by me

**Not run by me.** `python3 -B pixel_buffer/check.py` was refused for approval. I have no exit status or log
of my own. I changed no production file and no gate this pass.

**Log evidence (command node, not mine).** `.raven/pixel-buffer-check.log` shows the consumer ran to the end
under "Metal API Validation Enabled": `CONSUMER cases=39 passed=36 failed=3 leaks=1`, exit 1. Retry 13
therefore removed the SIGSEGV. The failing cases were `lifetime_reuse_generation`, `counts_balanced`
(`cache=0/1 device=0/1 pipelines=0/2 state=0/1`) and `odin_allocator_clean` (leaks=1). The bench and mutation
stages have never run.

**Static review of Retry 14 (`consumer/main.odin`).**
- `lifetime_reuse_generation` (line 306) now asserts the new generation is greater than the previous ticket's
  generation in the same slot. That is correct for a monotonic generation and weaker than the old exact
  value. Exact generation values stay covered by the Odin unit tests and the Lean and Quint models.
- `counts_balanced`: `pb.reset_counters()` (line 423) now runs before `env_start`, so pool-lifetime made-counts
  (cache, device, pipelines, state) are counted together with their destroy-time releases. The predicate
  (lines 448-451) is unchanged and still fails on a real imbalance. The reset must stay before `env_start`.
  A reset after init reproduces the logged 0/1 pattern.
- `odin_allocator_clean`: the unused `failures` array was removed. That is an inference. The count was 1 and I
  could not confirm the array was the only allocation. If `leaks=1` returns, print the `location` of the
  tracking allocator's `allocation_map` entry in the failure message to name the site.

**Still unproven.** Whether the three cases now pass, the bench stage and the 11 mutation controls.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read `.raven/pixel-buffer-check.log`
and the newest `.raven/pixel-buffer-*/consumer.log`, then `mise run test`. Nothing in this section is a pass.

## Update (twelfth test pass): Retry 13 (`consumer` SIGSEGV) reviewed statically, nothing executed by me

**Not run by me.** `python3 -B pixel_buffer/check.py` was refused for approval, so I have no exit
status or log of my own. The only log is `.raven/pixel-buffer-check.log`, run
`pixel-buffer-20261216-070739-59275`, written by the command node before Retry 13. I changed no
production file and no gate this pass.

**Log evidence (command node, not mine).** Every stage through `replay-random` exited 0: static,
`odin-test` (debug and speed, both packages), `deps`, builds, `otool`, visibility positive and the four
negatives (exit 1, as intended), `lean-prove` (52.3s), `vectors-odin`/`vectors-lean`, `quint-check`, all
eight `quint-test-*`, `quint-run-0`, `replay-directed` and `replay-random`. So Retry 12 held. `probe`
exited 0. `consumer` exited -11 after 0.4s with only "Metal API Validation Enabled" in its log. The gate
failed closed.

**Static review of `consumer/source.odin` after Retry 13.**
- `dict_create` (lines 59-65) passes `nil` key callbacks and a stack `Value_Callbacks` with retain and
  release set. The layout (version, retain, release, describe, equal) matches `CFDictionaryValueCallBacks`.
  The retain and release procs are `proc "c"` and take `(allocator, value)`, which matches the CF
  signatures. It mirrors `cv.odin:89`, which the passing in-package tests already exercise.
- `create_with_attrs` releases `empty` after `CVPixelBufferCreate`. With a retaining dictionary this is
  now safe even though CoreVideo keeps the attributes. The old nil-callback version would leave a
  dangling inner dictionary. This is a plausible cause of the crash, not a confirmed one.
- The crash happened before any `CASE` line. Redirected stdout is buffered and lost on SIGSEGV, so the
  crash could be in any case, not only the first. The `TRACE` markers in `consumer/main.odin:422-436` go
  to stderr, which is unbuffered, so the next failure will name its case in `consumer.log`.
- Gap in the markers: they cover direct_exact, alpha, scaling, copy, lifetime, unsubmitted, negative and
  cache_pressure. The names I checked are not a complete list of the 14 required cases, so a crash in an
  untraced case would be attributed to the previous marker.

**Still unproven.** The Metal-validated consumer, bench and the 11 mutation controls have never run.
If the consumer still faults, read the last `TRACE` line in `consumer.log`, then run the binary under
`lldb` from the repository root.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read
`.raven/pixel-buffer-check.log` and the newest `.raven/pixel-buffer-*/consumer.log`, then
`mise run test`. Nothing in this section is a pass.

## Update (tenth test pass): Retry 11 (`quint-run` ENOENT) reviewed, gate hardened, nothing executed by me

**My own commands:** `python3 -B pixel_buffer/check.py` (plain and with `$?`) was refused for approval.
Reading the Quint package under `~/.builds/odin/...` was blocked by the session's directory limit. I have
no exit status or log of my own. No production file was edited.

**Newest log on disk** (`.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-065356-34466`, the
command node's result, predates Retry 11): everything through `quint-check` and all eight
`quint-test-*` passed (exit 0). `quint-run` exited 1 after 12.0s with ENOENT opening
`.raven/<run>/quint/random.{}.itf.json`.
The `quint/` directory of that run holds only the eight literal `<name>.{}.itf.json` directed traces,
so `{}` is not a Quint placeholder (it stays literal), and no random trace was written.

**Reading of the error:** the opened path is the requested one with a `0` inserted before the first `.`
of the whole path, here the dot in `/gekko/.raven`. That is a Quint 0.35 Rust-reader path bug (inference
from the error text alone, not from Quint source). Retry 11's relative `random.{}.itf.json` removes the
dotted directory from the path, but the first dot is then inside the file name, so the reader might open
`random0.{}.itf.json`, which the old `random.*.itf.json` glob would not have matched, or might work.
I cannot tell which.

**Strengthening I made (`check.py` only, `quint_stage`):** `quint run` now goes through a ladder of
`--out-itf` templates: `random.{}.itf.json`, then `random_{seq}.itf.json`, then `random.itf.json`.
Each attempt is a separately logged stage (`quint-run-0/1/2`). Stale `random*itf.json` files are deleted
before each attempt. The stage passes only if an attempt exits 0 **and** leaves at least 100 files
matching `random*itf.json`. Exit 1 is tolerated per attempt so the next template can run, but if no
attempt succeeds the stage fails. An invariant violation (also exit 1) therefore cannot pass, since a
pass requires exit 0. The downstream replay coverage assertions are unchanged. This is unverified;
a syntax slip in the edit is possible because I could not run Python.

**Still never executed:** the replay of directed and random traces, the consumer under Metal validation,
benchmarks and mutation controls. If every template fails, read `quint-run-0.log` to see which path
Quint opened.

**Commands for the coordinator, in order:**
1. `python3 -B pixel_buffer/check.py`, then read `.raven/pixel-buffer-check.log` and
   `.raven/pixel-buffer-<stamp>/quint-run-*.log`.
2. `mise run test`.

## Update (ninth test pass): Retry 10 (`quint-check` QNT101) reviewed statically, nothing executed by me

**My own commands:** `python3 -B pixel_buffer/check.py` was refused ("requires approval"), as was a
variant that captured `$?`. I have no exit status or log of my own. No production file and no gate was
edited this pass.

**Newest log on disk** (`.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-065012-30136`,
command node's result, predates Retry 10): every stage up to and including `lean-prove` (exit 0, 46.2s),
`vectors-odin` and `vectors-lean` (exit 0, 16.1s) passed. So Retry 9 fixed the row-2155 mismatch.
`quint-check` then exited 1 with `QNT101 Built-in name 'put' is redefined` at `lifecycle.qnt:61`.

**Static check of Retry 10:**
- `lifecycle.qnt` has no remaining `put` identifier. `setSlot` is defined at line 61 and used at
  lines 119, 130, 141, 143, 156, 160 (and one more call site per the retry notes).
- I listed every top-level `def`, `val`, `action`, `run`, `var` and `type` name in the module and
  compared them with Quint's built-in operator names I know (`put`, `get`, `keys`, `set`, `size`,
  `length`, `append`, `concat`, `slice`, `select`, `head`, `tail`, `indices`, `map`, `filter`,
  `range`, `nth`, `replaceAt`, `fields`, `items`, `union`, `contains`, ...). I found no other
  collision. This is from memory of the builtin list, not from the Quint parser, so it is not proof.

**Risk to watch, not verified:** the Quint stage has never parsed past line 61. Type errors, unbound
names, or `run` tests that fail (`pressureTest`, `failedImportTest`, `readyCancelTest`,
`terminalErrorTest`, `fastTerminalTest`, `epochGapTest`, `exhaustionTest`, `saturationTest`) are all
possible on first contact. The replay, consumer under Metal validation, benchmarks and mutation
controls have still never executed.

**Commands for the coordinator, in order:**
1. `python3 -B pixel_buffer/check.py`, then read `.raven/pixel-buffer-check.log` and
   `.raven/pixel-buffer-<stamp>/quint-check.log`.
2. `mise run test`.

## Update (eighth test pass): Retry 9 (`vectors-lean` row 2155) reviewed statically, nothing executed by me

**My own commands:** `python3 -B pixel_buffer/check.py` (and the `mise exec` form) was refused for
approval. I have no exit status or log of my own. No production file was edited and I did not change
`check.py` this pass.

**Newest log on disk** (`.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-064615-25665`,
predates Retry 9; these are the command node's results, not mine): static, `odin-test` (debug and
speed, `decisions` and `pixel_buffer`), `deps`, builds, `otool`, visibility positive and negative,
`lean-prove` and `vectors-odin` and `vectors-lean` all exited 0 or as expected. The run then failed at
`row 2155: lean and odin differ`. Lean returned a rejection with slot state; Odin closed the pool.

**Reading of `gen_keys` (`check.py:265-302`) after Retry 9:** transition keys now use cap 0 with both
slots vacant when `owner == 0`, and cap 1..2 otherwise, with slots at or above the capacity vacant.
This removes the unreachable "closed pool with slot 1 occupied" shape that made Lean's
two-slot `doDestroy` and Odin's capacity-bounded `apply_destroy` disagree. Layout keys are unchanged.

**Risk to watch, not verified:** the Retry 9 change narrows the sampled state space. If the model
disagreement was not only that shape, the next mismatch row will show it. The comparison fails closed.
A weaker point: because unreachable states are no longer sampled, a divergence that only appears in
them is no longer exercised. That is intentional and should be stated in the review.

**Commands for the coordinator, in order:**
1. `python3 -B pixel_buffer/check.py`, then read `.raven/pixel-buffer-check.log` and the per-run
   directory `.raven/pixel-buffer-<stamp>/vectors-lean.log`.
2. `mise run test`.

Quint replay, the Metal-validated consumer, benchmarks and mutation controls have still never executed.

## Update (seventh test pass): Retry 8 (`lean-prove`) reviewed statically, nothing executed by me

**My own commands:** `python3 -B pixel_buffer/check.py` was refused ("requires approval") again, so I have
no exit status or log of my own. The newest log on disk, `.raven/pixel-buffer-check.log` (last written
06:43, before Retry 8), ends with `FAIL: lean-prove exited 1`. That is the failure Retry 8 targeted,
and it is not a result for the repaired file. No production file and no gate was edited this pass.

**Read-through of `Decisions.lean` after Retry 8** (lines 378-524 and 788-805), checked against the
definitions of `doInit`, `doAcquire` and `pick` (lines 272-306):

- `grep` finds no `split_ifs`, `ns@[`, `sorry`, `axiom` or `native_decide` in the file.
- `init_fresh`, `init_exhausted` and `acquire_gen` rewrite with `if_pos`/`if_neg` on conditions that
  match the `if` conditions in `doInit`/`doAcquire` token for token. They include
  `r.capArg < 1 ∨ 16 < r.capArg ∨ r.ready = 0`, `s.owner ≠ 0` and `pick s = 2`. That is the
  property the `rw` needs.
- `have h' : (n : Nat) = 0 := h` relies on `(rej s n).st` reducing to `n` by definitional unfolding.
  This should work, but I cannot confirm it without Lean. It is the most likely spot for a first-run
  error, together with `repeat' split at h` followed by `omega` in `gate_ok` and in the
  `failStatus`/`afStatus` cases.
- `layoutRow` and `transRow` now use plain list patterns of 10 and 25 cells. The row width matches the
  anonymous constructors for the layout input, `St` and `Req`, so a width mismatch would only show up as a
  `none` row at vector-generation time.
- `init_fresh` declares `hb` but does not use it in the proof. This is at most a linter warning.

**Still unverified, and fails closed if wrong:** the Lean elaboration, the Lean-vs-Odin vector
comparison, Quint replay, the Metal-validated consumer, the benchmark and the mutation controls.
`check.py` treats a missing, skipped or timed-out stage as a failure, so none of these can pass silently.

**Commands for the coordinator, in order:**
1. `python3 -B pixel_buffer/check.py`, then read `.raven/pixel-buffer-check.log` and the per-run
   directory `.raven/pixel-buffer-<stamp>/lean-prove.log`.
2. `mise run test`.

## Update (sixth test pass): Retry 7 (`deps-vectors`) reviewed statically, nothing executed by me

**My own commands:** `python3 -B pixel_buffer/check.py` was refused for approval, as in every
earlier pass. I have no exit status or log of my own. No production file and no gate was edited this
pass.

**Evidence from the command node's log** (`.raven/pixel-buffer-check.log`, run
`pixel-buffer-20261216-062519-64637`, predates Retry 7). These are not my results.

| Step | Exit | Time |
|---|---|---|
| static (5 steps) | 0 | under 2s each |
| `test-pixel_buffer-decisions-debug` / `-debug` | 0 / 0 | 3.0s / 3.9s |
| `test-pixel_buffer-decisions-speed` / `-speed` | 0 / 0 | 44.5s / 59.2s |
| `deps-pixel_buffer` | 0 | 2.1s |
| `deps-consumer` | 0 | 1.9s |
| `deps-vectors` | 1 | 1.0s, `forbidden pixel_buffer` |

**Review of the Retry 7 fix** (`check.py:185-198`, read against `deps.py`):

- Cause confirmed by reading `deps.py:62-68`. `--forbid DIR` fails when any closure directory
  `is_relative_to(DIR)`. `pixel_buffer/decisions` is relative to `pixel_buffer`, so
  `--forbid pixel_buffer` can never pass for a package that must import `decisions`.
- The new code drops `--forbid` for vectors and replay. It requires `pixel_buffer/decisions` and then
  tests `PKG in c`. `c` is the set of stripped printed directory lines, so this is an exact match and
  rejects only the facade directory itself. The semantics are what the design wanted (the
  generators must not link the production facade). One side effect: the facade check now depends on
  `closure()` filtering, which drops lines starting with `[`, `ok` or `OK`. No directory name in
  this repo starts with those, so it is safe today.
- Residual gap: a closure containing `pixel_buffer/consumer` or `pixel_buffer/probe` would not be
  rejected for vectors and replay. The old rule did not reject them either, and neither package
  imports them, so I left it.
- The change cannot be confirmed until `deps-vectors` and `deps-replay` run. Expected outcome:
  closure is `pixel_buffer/vectors` plus `pixel_buffer/decisions` (plus any core dirs outside the
  repo, which `deps.py` does not print).

**What is still unestablished.** After `deps-replay` the gate proceeds to the `build-*` and
`otool-*` steps, then the lean, quint, consumer, bench and mutation stages. None of those has ever
run to completion. Expect first-contact failures there. Nothing in this pass is a pass of those
stages.

**Next action for the coordinator** (repository root, foreground):

```
python3 -B pixel_buffer/check.py
mise run test
```

Read `.raven/pixel-buffer-check.log` and the new run's `manifest.json`; the per-step logs are under
`.raven/pixel-buffer-<stamp>-<pid>/`. A missing, skipped or timed-out required stage must show as
`FAIL`, not `PASS`.

## Update (fifth test pass): speed tests passed in the log, deps fix reviewed, two gate fixes

**Evidence from the command node's log** (`.raven/pixel-buffer-check.log`, run
`pixel-buffer-20261216-061704-48000`, predates the `#+test` fix):

| Step | Exit | Time |
|---|---|---|
| static (5 version/SDK/submodule steps) | 0 | under 2s each |
| `test-pixel_buffer-decisions-debug` | 0 | 2.7s |
| `test-pixel_buffer-debug` | 0 | 5.0s |
| `test-pixel_buffer-decisions-speed` | 0 | 50.1s |
| `test-pixel_buffer-speed` | 0 | 64.4s |
| `deps-pixel_buffer` | 1 | 1.5s, five `*_test.odin` files reported as "test source in production" |

So all four Odin test runs passed their count, leak and summary checks, which also confirms the
`All tests were successful` / `Finished N tests` patterns match this toolchain's runner. This is the
first measured evidence for those stages. I did not produce it.

**Deps failure.** `deps.py` prints that message for every `*_test.odin` the compiler lists for a
non-test `odin build`. All five files now start with `#+test` (checked by `head -1`), the same tag as
`layout/layout_test.odin`. That should drop them from the production closure. It is unverified: my
`mise exec -- python -B pixel_buffer/check.py` was refused for approval, so I have no run of my own.

**Gate defects fixed in `check.py` (no production file touched):**

1. `--no-mutation` skipped a required stage and still printed `PASS` with exit 0. A skipped required
   stage now ends in `FAIL`, so the flag is diagnostic only.
2. The combined log was appended across runs, so stale failures (as in the duplicated tail of the
   old log) mixed with current ones. It is now truncated at the start of each run.

Neither edit has been executed. Both are two-line changes. Run `python3 -B pixel_buffer/check.py` and
confirm `deps-pixel_buffer` now exits 0. Stages lean, quint, consumer, bench and mutation have still
never run, so nothing beyond the Odin test stage is established.

## Update (second test pass): partial log evidence, still no tester-run results

`.raven/pixel-buffer-check.log` now exists (written by the command node, not by me). It shows
`mise run build:raven` exit 0, then `check.py` run id `pixel-buffer-20261216-060930-39918`:

| Stage / step | Exit | Note |
|---|---|---|
| static: odin-version, lean-version, quint-version, sdk, submodules | 0 | all five passed |
| odin-test: `test-pixel_buffer-decisions-debug` | 0 | decisions package compiled and passed under `-vet -strict-style -warnings-as-errors` (so the two property tests I added compile) |
| odin-test: `test-pixel_buffer-debug` | 1 | parse error, `pool_test.odin:260-262`, `foreign` is an Odin keyword |
| every later stage | not run | the gate stops at the first failure |

The implementer renamed that variable to `other_owner`. I confirmed by grep that no `foreign`
identifier remains in `pixel_buffer/pool_test.odin` (only the legitimate `foreign import` and
`foreign` block in `source_test.odin`). I also grepped the test files for other keyword-named
declarations and found none. That is all a read can show: **the fix and everything after the
parse error are unverified.** In this session `python3 -B pixel_buffer/check.py` and
`.raven/raven version` were both refused for approval, so I ran no toolchain command and have no
log or exit status of my own to cite. The gate did correctly fail closed on the real failure,
which is the one piece of evidence that the "missing/failed stage fails" requirement works.

Next action for the coordinator: re-run `python3 -B pixel_buffer/check.py` and read
`.raven/pixel-buffer-<stamp>-<pid>/manifest.json`. Expect further compile errors in
`pool_test.odin`, `source_test.odin` and `benchmark_test.odin` (never compiled), and then in
Lean/Quint, since none of those stages has executed yet.

## Update (third test pass): retry-2 fixes reviewed statically, still unexecuted

The log tail in `.raven/pixel-buffer-check.log` is from run `pixel-buffer-20261216-061052-41832`.
It predates the retry-2 fixes. It shows exit 1 for `test-pixel_buffer-debug` with four compile
errors (`dec` field/import clash, duplicate `kCFTypeDictionary*CallBacks`, `transmute` on a
pointer-like value). I ran no command this pass: `odin check`, `mise exec`, `python3` and
compound `grep` commands were all refused for approval. There is no exit status or log of my own.

Static findings from reading `pool.odin` and `cv.odin` (no production edit made):

- The `dec` clash is fixed: the field is `ledger` (`pool.odin:31`) and every state use goes
  through `n.ledger`. The `dec` import alias is untouched.
- The duplicate foreign symbols are gone from `cv.odin`. The private `CF_Value_Callbacks` struct
  has the CoreFoundation layout (CFIndex version, then retain, release, copyDescription, equal).
  Both callbacks are `proc "c"`.
- `make_texture_attributes` passes `nil` for the key callbacks and the private table for values. It
  releases its own `CFNumber` after the dictionary retains it. That is correct if the retain
  callback runs, which cannot be confirmed without a run. **Residual risk:** a wrong table layout
  would give a dangling value or a crash on the first Direct import. The consumer's Direct cases
  are the only coverage.
- The constant `CF_NUMBER_SINT64` now holds 15 (`kCFNumberNSIntegerType`). The name is misleading
  and should be `CF_NUMBER_NSINTEGER`. This is cosmetic, so I did not change it.
- `pool.odin:239` is `rawptr(tex->iosurface())`. It compiles only if `iosurface()` returns a
  pointer type. I could not read the Foundation binding this pass, so that is unconfirmed.
- Nothing in the gates changed, so the 11 mutation controls and the stage list from the first
  pass still apply.

Run this next (coordinator, repository root). Read `manifest.json` and the per-step logs in the new
run directory, not just the tail of the combined log:

```
python3 -B pixel_buffer/check.py
mise run test
```

Expect new failures in the stages after `odin-test`, because none of them has ever run.
Nothing here is a pass.

## Update (fourth test pass): retry-3 fix reviewed by grep, still unexecuted

Latest log: `.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-061320-44326`. It predates
the retry-3 fix. In it `test-pixel_buffer-decisions-debug` passed (exit 0, 3.7s) and
`test-pixel_buffer-debug` failed (exit 1, 0.6s) with `Undeclared name: kCFTypeDictionaryKeyCallBacks`
and the Value twin at `source_test.odin:98` and `:101`. The gate stopped there, so no later stage
has ever run.

This pass I ran `python3 -B pixel_buffer/check.py` (also with output redirected). Both were refused
for approval. I have no exit status or log of my own. A grep of `pixel_buffer/*.odin` and
`pixel_buffer/*/*.odin` shows:

- `source_test.odin` now calls `cf_dict_create` at lines 37, 40, 98 and 101, and has no `kCFType*`
  reference. The helper is defined at `cv.odin:89`. The only other mention in `cv.odin` is a comment
  at line 63.
- `consumer/source.odin:28-29` declares its own `kCFTypeDictionary*CallBacks` foreign symbols. It
  is a separate package, so this is not the same clash. It would only break if that file also
  imported `core:sys/darwin`. I did not confirm that. The consumer has never compiled.
- That is all a grep can show. It does not show that `source_test.odin` compiles now. The earlier
  static findings (residual risk in the private retaining value-callback table, the
  `rawptr(tex->iosurface())` type) still stand.

No production file was edited. No gate was changed this pass.

Next action for the coordinator is unchanged:

```
python3 -B pixel_buffer/check.py
mise run test
```

Read the new run directory's `manifest.json` and per-step logs. Expect first-contact failures in
the pool tests and in every later stage. Nothing here is a pass.

The sections below remain as written in the first pass and are static analysis only.

## Defects found in the gates (by reading `check.py` against the sources)

1. **Test-count regex could never match.** It required a digit before "successful", but the Odin
   runner prints `Finished N tests in T. All tests were successful.` Stage 2 would have failed on
   a correct tree. It now requires the success sentence, rejects `K tests failed`, and requires
   the runner's N to equal the number of `@(test)` procedures declared in that package.
   This is from my recollection of the runner's output and is unconfirmed on this toolchain.
2. **Wrong package name in the benchmark selector.** `ODIN_TEST_NAMES=pixel_buffer.test_...` but the
   package is `gekko_pixel_buffer`. That would select zero tests, and the old check would not
   notice. Fixed, and the stage now requires `Finished 1 test` plus the success sentence, at least
   four `BENCH` rows and a `COUNTS` row per size.
3. **Vacuous consumer-case check.** `... or c in text.lower()` accepted `CASE x FAIL`. It now
   requires `CASE <name> PASS` for 14 named cases (exact, padded, alpha, scaling, copy and
   opt-in, lifetime, stale, unsubmitted, negative, wrong owner, pressure, allocator, teardown),
   fails on any `CASE ... FAIL`, needs at least 30 passing cases, and requires `COUNTERS` and
   `MEM stage=` evidence lines.
4. **Negative visibility probe could pass for the wrong reason.** A compile failure from any cause
   counted. It now has a positive control that must compile, then four private symbols
   (`CVPixelBufferGetWidth`, `CFRelease`, `CVMetalTextureCacheCreate`, `IOSurfaceGetID`), and the
   diagnostic must name the symbol.
5. **Only one mutation control**, with a clean pass on a different tree and flags than the mutant, and
   "any non-zero exit" as the divergence (a compile error would have counted). Now 11 controls
   (below), each in a private copy under `.raven`. The clean control runs the identical command on
   the identical unmodified copy first, the mutant must not contain `) Error:` compile
   diagnostics, and the predicted test names must be the reported failures.
6. **Replay coverage was thin.** Directed replay now also requires stale-ticket, duplicate-release,
   successful-cancel (abandonment) and GPU-error witnesses. I checked each against
   `lifecycle.qnt`'s directed runs. Random replay requires at least 1000 steps, at least 8 histogram
   classes and a completed acquire.
7. Bench-speed now sets `ODIN_TEST_TRACK_MEMORY=false`, one test thread and `MTL_DEBUG_LAYER=0`, so
   timing is not perturbed by validation or tracking. The counts build asserts locks equal unlocks,
   and that Direct mapping attempts, Copy upload calls, upload bytes and flushes are all nonzero.
   It cannot separate Direct from Copy counters: `COUNTS` aggregates both paths in one window.

## Mutation controls (stage 8)

All edit only `decisions/decisions.odin` in a copy. The predicted failures come from reading the
tests, not from running them.

| Control | Mutation | Predicted failing test(s) |
|---|---|---|
| layout-span | `data_size + 1 < span` | exact_span_boundary, wide_oracle |
| layout-pitch-floor | `pitch + 1 < row` | overflow_and_pitch, wide_oracle |
| layout-overflow-guard | quotient `+ 1` | wide_oracle (h=2, pitch=i64 max) |
| generation-saturation | drop `gen < max(u64)` | generation_saturation_and_exhaustion |
| stale-ticket-gate | `generation > gen` | ledger_through_lifecycle |
| bound-cancel | `cmd == .Completed` | bound_cancel_requires_not_enqueued |
| command-release | poll skips `cmd_rel` | ledger_through_lifecycle, seeded_walk |
| epoch-burn | failed init keeps epoch | failed_init_burns_epoch |
| direct-flush | flush on Copy | bound_cancel_requires_not_enqueued |
| destroy-busy | busy only for In_Flight | slot_scan_wide_capacity |
| owner-first | skip owner check | rejection_precedence |

Each anchor occurs exactly once in `decisions.odin` (checked by reading it, and enforced at run
time by `orig.count(old) == 1`). A control that is not killed fails the stage.

Not mutated, so these gates remain unproven: the Odin adapters (`pool.odin`, `cv.odin`), the Lean
file, the Quint spec, the replay driver and `check.py`'s own comparison logic.

## Tests added: `decisions/decisions_property_test.odin`

- `test_layout_matches_wide_oracle`: about 48,000 layouts (widths and heights around the 16384
  axis limit, pitches around the row width and the i64 limit, sizes at span-1/span/span+1/max,
  all surface/policy/extended combinations) compared with a `u128` re-derivation that has no
  overflow guards. This is the independent overflow oracle that stage 4's Python check only
  approximates, and it runs in debug and speed builds with leak tracking.
- `test_seeded_walk_preserves_contracts`: 30,000 seeded random steps through the real `apply`.
  After every step it asserts:
  - a rejection leaves state unchanged, except a failed `Init`, which changes only `last_epoch`;
  - the epoch and slot generations never move backwards within one owner;
  - a stale, foreign or duplicate ticket never releases a slot;
  - `ledger_balanced` and `invariant` hold.
  Afterwards it requires ten statuses to have occurred (Ok, Full, Stale, Duplicate, Phase,
  Pending, GPU_Error, Busy, Owner, Closed). It then drains the pool and requires all four
  obligation ledgers to return to zero.

Both are compiled with `-vet -strict-style -warnings-as-errors` by stage 2. I wrote them avoiding
shadowing and unused variables, but they have never been compiled. A compile error here fails
the whole decisions test stage. `check.py` requires both names.

## Not run (coordinator, from the repository root)

```
python3 -B pixel_buffer/check.py        # all stages, writes .raven/pixel-buffer-<stamp>-<pid>/manifest.json
odin test pixel_buffer/decisions -collection:gekko=. -vet -strict-style -warnings-as-errors -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=true
odin test pixel_buffer -collection:gekko=. -vet -strict-style -warnings-as-errors -o:speed -define:ODIN_TEST_THREADS=1   # MTL_DEBUG_LAYER=1
.raven/raven lean prove pixel_buffer/Decisions.lean
mise run test
```

Expected: 12 decisions tests and 7 package tests finish with `All tests were successful.` The
count is 7 because the benchmark test returns immediately without `PIXEL_BUFFER_BENCH=true`.
Failures that would still be gate defects, not production bugs: the runner's summary wording
differing from what `check.py` expects, the failing-test name not appearing in mutant output
(the gate then falls back to a failure summary), and the consumer or benchmark line formats
(these I read from the sources).

## Unreviewed risks and recommended follow-ups

- Lean and Quint models cover two slots. Capacities 3 to 16 are exercised only by
  `test_slot_scan_wide_capacity` and the new walk, which uses capacities 1 to 3 plus out-of-range
  values.
- `T` vector rows have no independent oracle. Lean and Odin agreeing could hide a shared
  misreading of the design. The seeded walk is a partial substitute.
- Direct zero-copy evidence is only the aggregate counter check plus consumer pixel checks.
  Splitting `COUNTS` per path would make "no lock, upload or copy on Direct" a direct assertion.
- No `MEM after destroy` sample and no MTLDebug validation-class check exist, so there is no
  evidence yet that validation errors fail the consumer.
- `mise.toml` still needs a task that runs `python3 -B pixel_buffer/check.py`.
- I read `Decisions.lean` and `lifecycle.qnt` only enough to confirm the directed-run witnesses. I
  did not audit the Lean proofs, so their soundness is unreviewed.

## Update (fourth test pass): retry-4 fix reviewed statically, still unexecuted by the tester

I tried `mise exec -- python3 -B pixel_buffer/check.py` and then plain `python3 -B pixel_buffer/check.py`.
Both were refused for approval, so I have no exit status or log of my own. The only log is
`.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-061513-46462`. It shows
`test-pixel_buffer-debug` exit 1: 6 of 7 tests passed and `test_acquire_faults_roll_back` failed.

Reading `pool_test.odin:56-80` and `:315-354` against that failure:

- Cause confirmed. `balanced()` checks cache, device, pipelines and state, which stay at 1, 1, 2, 1
  while the pool is alive. The assertion was wrong, not the pool.
- The new `leases_balanced()` checks the six per-lease pairs: input, wrapper, upload, command,
  lock/unlock, encoder. Both fault loops (`:331`, `:342`) use it.
- The assertion is not weakened. After `destroy`, `:353` still calls the full `balanced()`, so the
  pool-lifetime counters must reach zero. A leak of the cache, device, pipelines or state would
  still fail there.
- The per-lease check still catches the faults this test injects: a leaked wrapper, upload texture,
  input retain, command buffer or unmatched lock would fail the loop.

Verdict: the fix is correct as read. It is unverified until the gate runs. The stages after
`test-pixel_buffer-debug` (speed tests, Lean, Quint, consumer under Metal validation, benchmarks,
mutation controls) have never executed, so the earlier "Unreviewed risks" list still stands.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read
`.raven/pixel-buffer-check.log` and the newest `.raven/pixel-buffer-*/manifest.json`, then run
`mise run test`. No production file was modified in this pass.

## Update (sixth test pass): retry-6 consumer fix reviewed statically, still unexecuted by the tester

**Log evidence.** `.raven/pixel-buffer-check.log`, run `pixel-buffer-20261216-062118-61723`
(written by the command node):

| Step | Exit | Time |
|---|---|---|
| static (odin, lean, quint, sdk, submodules) | 0 | under 3s each |
| `test-pixel_buffer-decisions-debug` | 0 | 3.5s |
| `test-pixel_buffer-debug` | 0 | 4.4s |
| `test-pixel_buffer-decisions-speed` | 0 | 54.8s |
| `test-pixel_buffer-speed` | 0 | 50.1s |
| `deps-pixel_buffer` | 0 | 0.8s |
| `deps-consumer` | 1 | 0.6s, duplicate foreign `kCFTypeDictionary{Key,Value}CallBacks` |

The `#+test` tags fixed `deps-pixel_buffer`. The consumer failure predates the retry-6 edit.

**Not run by me.** `python3 -B pixel_buffer/check.py` was refused for approval, with and without
redirection. I have no exit status or log of my own, and no production file was modified.

**Static review of `consumer/source.odin`** (grep and read):

- Both `kCFTypeDictionary*CallBacks` declarations are gone. Lines 27 and 44 pass `nil` for the key
  and value callbacks, so the duplicate-symbol error cannot recur from this file.
- Nil callbacks are safe here. The keys are the CoreVideo constants and `kCFBooleanTrue`, which live
  for the whole process. `empty` is released only after `CVPixelBufferCreate` has returned, and
  CoreVideo copies the attribute dictionary, so `empty` stays valid while it is used.
- The consumer's `CFDictionaryCreate` is declared with `rawptr` callbacks in a `foreign` block. A
  grep finds no `core:sys/darwin` import in this file. The error message said the core package was
  in the closure, so the same symbol-clash class may reappear for other names. Look for it in the
  next log.
- This does not show the consumer compiles. It has never been built.

**Still unproven.** Lean, Quint, the Metal-validated consumer, benchmarks and the 11 mutation
controls have never run. Expect first-contact failures there.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read
`.raven/pixel-buffer-check.log` and the newest `.raven/pixel-buffer-*/manifest.json`, then
`mise run test`. Nothing in this section is a pass.

## Update (eleventh test pass): Retry 12 (`replay-random` cmd range) reviewed statically, nothing executed by me

**Not run by me.** `python3 -B pixel_buffer/check.py` was refused for approval, with and without
`cd`. I have no exit status or log of my own. I modified no production file.

**Last log evidence** (`.raven/pixel-buffer-20261216-070150-52251`, `.raven/pixel-buffer-check.log`,
read before the retry-12 edit): odin-test, deps, builds, otool, visibility negatives, `lean-prove`,
`vectors-odin`/`vectors-lean`, `quint-check`, all 8 `quint-test-*`, `quint-run-0` and
`replay-directed` exited 0. `replay-random` exited 1 with `act/cmd out of range` at random0 step 3.

**Static review of the fix.** `lifecycle.qnt:239` is now `nondet cm = 0.to(4).oneOf()`. The
decoder (`replay/main.odin:162`) accepts cmd 0..4. I checked every other `step` draw against the
decoder at `replay/main.odin:140-168`:

| field | qnt range | decoder range | fits |
|---|---|---|---|
| cmd | 0..4 | 0..4 | yes |
| failAt | {0,1,3,4,5} | 0..5 | yes |
| layStatus | {0,7,9} | 0..22 | yes |
| layPath | 1..2 | 0..2 | yes |
| afail | 0..5 | 0..5 | yes |
| dfail | 0..5 | 0..5 | yes |
| capArg | {0,1,2,17} | >= 0 | yes |
| tSlot | 0..2 | 0..u32 max | yes |
| tOwner, tGen | owner+1, gen-1 only when gen > 0 | u64 | yes |

So the decoder range failure should not recur. The decoder correctly stayed strict. This does not
show that random traces replay: `random0` may still diverge on a real transition mismatch, and
`replay-random` coverage assertions have never evaluated.

**Still unproven.** Replay of the seeded random traces, the coverage assertions, the
Metal-validated consumer, the benchmarks and the 11 mutation controls have never run. Expect
first-contact failures there.

Next action for the coordinator: run `python3 -B pixel_buffer/check.py`, read
`.raven/pixel-buffer-check.log` and the newest `.raven/pixel-buffer-*/manifest.json`, then
`mise run test`. Nothing in this section is a pass.
