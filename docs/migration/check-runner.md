# Shared check runner

`scripts/check_runner.py` (Python standard library, no repository names in it) runs the tasks of
`mise.toml` concurrently, reuses a pass whose inputs are unchanged, and compiles a test binary once.
Repository facts live in `check-runner.toml`.

## Commands

```
mise run check                     # the suite: reuse what is proven, run the rest
mise run check -- verify:popup     # selected tasks and what they need
mise run check -- --affected       # what would run and which input changed; runs nothing
mise run check -- --force          # ignore recorded passes
ODIN_CHECK_RELEASE=1 mise run check -- --all --force    # release check: suite plus `extra`, nothing reused
ODIN_CHECK_CONTROLS=1 mise run check -- verify:popup
mise run test:controls             # full suite with deliberate faults
mise run check -- --jobs 3
python3 -B scripts/check_runner.py inputs verify:popup    # the derived inputs of one task
python3 -B scripts/check_runner.py times LOG              # task budget for a mise test log
```

`mise run test` runs the suite without the runner's pass store. The runner exits 0 when the
tasks and time budget pass. It exits 1 on a failed, timed-out, blocked or stopped task, or on an
unexplained over-budget ordinary task. Invalid arguments, configuration or task definitions
give exit 2. Signal n gives exit 128+n. Logs and `summary.json` are in `check-runner/<run>/` below
the Odin build directory.

## Behaviour

* Each task starts once, after its dependencies, longest recorded chain first.
* One pool of slots for the whole machine: `flock` files under `$ODIN_BUILD_ROOT/check-runner/locks`.
  The size is the integer in `check-runner/slots`, otherwise `max(2, cores // 2)`. The kernel frees
  the lock of a dead holder.
* Each task has a supervisor in its own session with a private `TMPDIR`. It stops the task's
  processes on exit, timeout, interrupt, or when the runner dies.
* A task runs in `sandbox-exec` with only its derived inputs readable under the checkout. Reading
  any other file kills it, so a wrong guess fails the task and never reuses a stale pass.
  The runner tests use the project Python through the fixture mise tool directory. For a
  deliberately disallowed read, the fixture asks macOS about the installed profile with
  `sandbox_check` before opening the file. It verifies the denial and the fatal rule in the
  generated profile. A separate test kills its own child shell and checks that the runner
  reports the signal and records no pass. This avoids creating macOS crash reports on
  successful test runs. Production tasks still run with the original fatal policy.
* A pass is recorded only for a complete run whose inputs were the same before and after. The key
  holds the files, directory listings, submodule state, command, environment, tool versions, the
  Odin executable, the macOS build and SDK, producer keys, the runner and the task's config entry.
  Failures are never reused and delete the record of the same key.
* `ODIN_CHECK_RELEASE=1` also compiles optimized builds. The runner passes it to every task, so it
  is part of each key and a default pass is never a release pass. Unset and empty are the same; any
  other value exits 2 before a task starts.
* `ODIN_CHECK_CONTROLS=1` requests deliberate faults. It also enters each key. Release includes
  controls automatically and uses the same release key when both flags are set.
* `task_limit_seconds` checks each task actually run. A task at the limit passes. The runner records
  elapsed time, the before and after load averages, swap and any written reason in `summary.json`.
  An over-budget pass remains available for reuse. Controls and release runs report overruns
  without failing on time. For a plain mise run, `times LOG` prints overruns and recorded lock waits.
  It exits 2 if the log contains no task timings.

## Config

Top level: `project` (name in the shared store), `suite` (task whose `depends` are the suite),
`extra` (added by `--all`), `producers` (tasks that leave files every dependant uses; never reused),
`containers` (directory names that, written in a script, do not mean their whole tree),
`timeout_minutes`, `store_gib`, and optional positive integer `task_limit_seconds`.

Per task, `[tasks."name"]`:

| Key | Meaning |
|---|---|
| `exclusive` | `screen` or another name: a machine-wide lock. `machine`: no other slot holder anywhere. `checkout`: nothing else of this checkout |
| `reads` | more inputs; `["."]` is the whole tree and runs without the sandbox |
| `ignore` | words in scripts that are not paths. It cannot cause a false reuse: reading an ignored file kills the task |
| `after` | order only |
| `timeout_minutes`, `pass_env` | process timeout and caller variables passed through |
| `slow_reason` | Non-empty explanation for a task exceeding the elapsed-time budget |

## Helper for check scripts

```python
sys.path.insert(0, str(REPO / "scripts")); import check_runner
binary = check_runner.odin_binary("pkg", test=True, mode="none", defines=[...], flags=["-vet"])
check_runner.run_tests(binary, ["pkg.name"])            # or count=N
check_runner.parallel([(label, callable), ...])         # results in job order
with check_runner.exclusive("screen"): ...
```

* `parallel` uses the shared machine slots for every extra child. Its default width is the slot
  count. The first job stays on the calling thread so it can own signals. For waits of at least
  one second, `ensure_slot` reports machine-slot wait time in standalone checks and `exclusive`
  reports named-resource wait time. A worker that needs a named resource must acquire it itself
  when its caller runs workers in parallel.
* `fault_controls.gate(task, real, anchors, body)` requires a completed real test count and checks
  exact source anchors before it decides whether to run the fault body. Bad-input rejections are
  ordinary tests. Changing a mutation site or the check that detects it calls for a run with
  `ODIN_CHECK_CONTROLS=1`.
* A copied (mutated) source passes `scratch=DIR`; without it the helper raises. It never reads or
  writes the store. So does a build whose own flags are under test.
* `run_tests` requires exactly the named tests to have run; a wrong or repeated name fails.
  `ODIN_TEST_NAMES` in defines is rejected.
* A test binary that rewrites `os.args` must leave flags alone, or `-tests:` never arrives.
  `status_item/detached_replay_test.odin` needed that one-line change.
* `binary.log` holds the compiler output, also when reused. The stored file is read-only and is
  named `binary`; copy it if the process name or a signature matters.

## Compiled programs during `mise run test`

Ordinary linked programs and test commands use `bin/raven builds odin` inline or
through `scripts/odin_build.py`. Raven owns the program store and uses
`RAVEN_COMPILE_SLOTS=4` for those builds. The test executable runs on every task
invocation. Tests that need a binary path, exported dependencies or a
`-build-mode:test` build can use `check_runner.odin_binary` and `run_tests`.
This compiled test store already works under `mise run test`. The stores use
separate paths and keep staged mutations private.

Emaki and Bukko can adopt compile reuse in their normal test tasks first.
Use Raven for ordinary linked programs or `odin_binary` when the checker
needs the binary path. Adopt task pass reuse once the tasks declare narrow inputs.

## Adopting in another repository

1. Copy `scripts/check_runner.py` unchanged. Write `check-runner.toml` (`project`, `producers`,
   `containers`). Add a `check` task: `run = "python -B scripts/check_runner.py run"`.
2. Set `exclusive = ["screen"]` on tasks that order a window or a menu bar item, `["machine"]` on
   timing measurements.
3. Run every task once with `mise run check`. For a task killed by the sandbox, add `reads` with a
   comment saying who reads it. In Gekko this was needed for tree scans
   (`darwin_imports.py .`), control copies that link every top directory, and one Lean model above
   its verifier.
4. The runner handles `ODIN_CHECK_RELEASE` and `ODIN_CHECK_CONTROLS` directly. Leave both out of `pass_env`.
5. Move slow scripts to the helper: thread-safe command log, one unmodified copy and binary per
   gate for all controls, `-tests:` instead of `ODIN_TEST_NAMES`, `parallel` for independent parts.

Collections named in `flags` (`-collection:NAME=DIR`) are resolved, and their Odin and foreign
sources are part of the binary's key, including those under `vendor/` (`raven` here; `gekko` in Emaki
and Bukko). A binary with a source the helper could not hash (an unknown collection, a computed
`#load` name) is returned to its caller and not stored.

## Git

A task whose command or executed script calls `git show`, `cat-file` or `submodule` has `HEAD` and
the index in its key, so it runs again after a commit. Any other Git subcommand puts the task on the
whole tree. In Gekko today only tasks that are already on the whole tree reach such a call, so no
bounded task pays this cost. A shell call with `-C ../name` reads a sibling repository, which is
outside the checkout and not an input. A script that is an input only because its directory is named
is not scanned.

## Limits

* A path a script computes at run time and finds absent is not an input.
* `mise.toml`, `.gitmodules` and `.git` are readable by every task. A script that reads the first two
  without naming them is not noticed, nor is a Git call built at run time or written as a shell
  string inside Python with another subcommand (`"git log"`).
* Outside the checkout, only tool versions and the macOS build are inputs. Raven's build directory holds outputs;
  list a kept file in `reads`.
* The checkout path and `HOME` are not in the key.
* If the runner and a supervisor are both killed with `kill -9` before cleanup, the task's processes
  keep running while its slot is free. No pass is recorded.
* A child in its own session that lost its parent and is a protected system binary is not found.
* Work started without the runner or the helper takes no slot.

`ODIN_CHECK_RELEASE=1 mise run check -- --all --force` removes the reuse limits from a release decision.

## Gekko adoption

Popup, layout, scene paint, status item, atlas and quad store use the shared compile or
parallel helpers. When controls are enabled, popup runs 10 source controls and 2 input
tests, scene paint runs 9 source controls and 2 input tests, and status item runs 8 source
controls and one input test. The input tests also run with controls disabled. `gputest` reads
the trace directory that `quint simulate` reports.

Tasks on the whole tree rerun after any change, including to `check-runner.toml`:
`test:scene-paint` (an unknown Odin collection in `bench/quads`), `verify:consumer-gaps`,
`verify:pixel-buffer` and other scanners, and the tasks with `reads = ["."]`. Many other bounded
tasks have 300 to 500 input files because a script names top directories. Narrowing these is open.

### Measurements (2026-12-25, Apple 10 cores, shared machine, 3 workers)

| Run | Wall | Task time | Load average |
|---|---|---|---|
| Earlier serial suite, 42 tasks | 68 min | 68 min | not recorded |
| Cold store, 44 tasks, 7 of them killed for undeclared reads | 97 min | 229 min | 37 to 40 |
| Rerun of those 7 and `verify:dialogs` after `reads` | 21 min | 43 min | 41 to 46 |
| Warm, no change, 23 reusable tasks | 6.9 s | 0 | 27 |
| `verify:popup` before the helper, serial gate | 281 s | | about 55 |
| `verify:popup` with the helper, cold store | 150 s | | about 54 |
| `verify:popup --force`, warm store (11 compiled, 5 reused) | 67 s | | 27 |

Cold gate times in the full run, with other tasks beside them: layout 795 s, scene_paint 1035 s,
status_item 795 s, atlas 464 s, quad_store 565 s. These are not comparable with the serial times
(271, 429, 279, 162 s): the load was about four times the core count. A warm, unchanged gate is
reused and takes no time. Warm-store forced runs of the other five gates were not measured, and a
quiet-machine comparison of the whole suite was not made. A single warm run of the whole suite with
all 42 tasks reused was not measured.

After a comment edit in `popup/owner.odin`, `--affected` selects `verify:popup` among the bounded
tasks, plus the whole-tree tasks.

### Not passing

`verify:dialogs` (in `extra`, not in the suite) failed `fixture-validation-debug`: the fixture's
window was not key and the application not active. It was not run outside the runner, because that
check needs focus. The other `extra` tasks were not run.

## Repeated work

| Repeat | Evidence | Status |
|---|---|---|
| `verify:window-text` ran all of `test:text` again | `.riela/workflows/caret-boundaries/verify.py` | `test:text` is a dependency and runs once. Window fixture native checks take the screen lock. |
| `check_media.py` runs the `prove` and `verify` stages, which repeat the Lean and Quint checks, for six workflows | `scripts/check_media.py` | The suite passes `formal=False` for both stages. They preserve the contract stamp and native checks. Riela runs the proofs through the default entry point. |
| `test_media_gate.py` runs in two suite tasks | `mise.toml`, `verify:projected-pass` and `verify:window-text` | keep one |
| 12 seeded random simulations and replays in task drivers | `docs/migration/faster-gekko.md` | `verify:formal` runs the 1000-sample profiles and replays every trace. Drivers fail admission if their model or replay is missing, skipped or weaker. |
| Second GPU lifecycle simulation and individual pixel-buffer witness processes | `gputest/check.py`, `pixel_buffer/check.py`, `pixel_buffer/pass/lifetime/verify_traces.py` | Retained the original coverage check and merged the witness processes after comparing every trace. |
| Gates run `lean prove` then `lean olean` on the same file | `popup/check.py`, `layout/check.py` | The drivers compile oleans and compare results. `verify:formal` supplies the axiom audit. |

## Verification

Raven exhaustively checks `safe` and `progress` in `tests/check_runner/locks.qnt`
through `mise run verify:formal`. Run `mise run verify:check-runner` for the
53 tests on small repositories and with the real compiler. Set `ODIN_CHECK_CONTROLS=1`
to include 18 runner mutants and the progress refutation.

The runner allows reads from configured tool directories such as `bin` when a
task produces those tools or depends on a producer. Layout reference archives in Raven's output directory
are verified against their recorded digests when the layout task runs. The
runner cannot detect when a reference copy appears outside the checkout.
