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
unexplained over-budget ordinary task after an idle start. The separate `times LOG` command
judges overruns strictly. Invalid arguments, configuration or task definitions
give exit 2. Signal n gives exit 128+n. Logs and `summary.json` are in `check-runner/<run>/` below
the Odin build directory.

## Behaviour

* Each task starts once, after its dependencies, longest recorded chain first.
* One pool of slots for the whole machine: `flock` files under `$ODIN_BUILD_ROOT/check-runner/locks`.
  The size is the integer in `check-runner/slots`, otherwise `max(2, cores // 2)`. The kernel frees
  the lock of a dead holder.
* Each task has a supervisor in its own session with a private `TMPDIR`. It stops the task's
  processes on exit, timeout, interrupt, or when the runner dies.
* Reusable tasks run under `sandbox-exec`. Bounded tasks can read their derived inputs and approved
  products. The profile grants metadata access to visible direct child directories of listed
  folders, including the checkout root, so Odin and Raven can stat package entries. An undeclared
  checkout read kills a bounded task. Whole-tree tasks can read the visible
  checkout and have the same outside and Git policy. Host reads and outbound connections are denied
  by default, with the exceptions below.
  The runner tests use the project Python through the fixture mise tool directory. For a
  deliberately disallowed read, the fixture asks macOS about the installed profile with
  `sandbox_check` before opening the file. It verifies the denial and the fatal rule in the
  generated profile. A separate test kills its own child shell and checks that the runner
  reports the signal and records no pass. This avoids creating macOS crash reports on
  successful test runs. Production tasks still run with the original fatal policy.
* Pass records include the input policy version, file contents, actual directory entries and kinds,
  absent declared paths, tool inventories, environment digests, dependency keys and product
  digests. The runner compares a fresh snapshot before publishing a record and checks every reused
  pass again before success. A late difference reports the task and item, then exits 1. An unchanged
  earlier record can still be used if its inputs return. After an interrupt, completed passes
  can still be published if their inputs and products match a fresh snapshot. Failed, timed-out and stopped tasks delete
  the record for the key they tried.
* Tasks with `always` or `nested_sandbox` run on every invocation that includes them. Dependants
  inherit that decision. A missing working sandbox or an incomplete input snapshot also prevents
  recording. Run `--affected` to see the reason without executing the tasks.
* `ODIN_CHECK_RELEASE=1` also compiles optimized builds. The runner passes it to every task, so it
  is part of each key and a default pass is never a release pass. Unset and empty are the same; any
  other value exits 2 before a task starts.
* `ODIN_CHECK_CONTROLS=1` requests deliberate faults. It also enters each key. Release includes
  controls automatically and uses the same release key when both flags are set.
* `task_limit_seconds` checks each task actually run. The runner subtracts the union of the
  helper's waits within the task's lifetime. A missing or damaged record gives no deduction.
  The helper appends its waits to the task's `<task>.waits` file in the run log directory.
  The file stays outside the task's inputs, products and pass record. Overlapping waits count
  once. A lane's wait is also deducted when another lane is working. A task at the limit passes.
  Displayed times, stored scheduling times and process timeouts still use wall time.
* An unexplained overrun affects the exit status of an ordinary run when the one-minute load
  at runner initialization was at most half the CPU count. After a busy start, the runner
  reports the overrun with the starting load and the idle threshold. Controls and release runs
  also report overruns without failing on time. An over-budget pass remains available for reuse.
  `summary.json` includes `idle_at_start` and `idle_load_limit` alongside the load averages and swap.
  Tasks have `waited_seconds` and `waits` (seconds by name). Slow-task entries have wall `seconds`,
  `waited_seconds`, `charged_seconds`, `reason` and `judged`.
* For a plain mise run, `times LOG` prints overruns and lock waits mentioned in the log.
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
| `reads` | Extra checkout-relative inputs, including absent optional paths. `["."]` selects the whole tree |
| `retained` | Files or directories below `$raven/` or `$build/` needed from an earlier run. Presence and contents are inputs |
| `git` | Reason an indirect Git caller needs repository metadata |
| `always`, `nested_sandbox` | Non-empty reason to run every time. A nested task needs its own profile |
| `localhost` | Reason a task needs to connect to a loopback service it starts and controls |
| `ignore` | words in scripts that are not paths. It cannot cause a false reuse: reading an ignored file kills the task |
| `after` | order only |
| `timeout_minutes`, `pass_env` | process timeout and caller variables passed through |
| `slow_reason` | Non-empty explanation for a task exceeding the time budget after wait deductions |

Top-level `shared` adds reads to every task. `not_paths` suppresses words in static input scanning.
`submodule_outputs` gives checkout-relative generated paths to exclude from source snapshots and
refuse in reusable tasks. `switches` gives allowed values for caller variables passed to every task.
`env_values` maps exact mise `[env]` templates to explicit values. Environment values in pass
records are digests. The runner fixes the Git and mise settings that affect discovery. Each task
gets a private mise cache directory, state directory, and empty global configuration under its
`TMPDIR`. A task whose command or followed script mentions `mise` records `mise.toml` as a file input.

The checkout path is keyed by default. `relocatable = "reason"` opts into cross-checkout reuse and
normalizes checkout-local PATH entries. `--root DIR` before the subcommand lets another project
run a pinned copy in a submodule.

### Outside the checkout

| Setting | Meaning |
|---|---|
| `[outside] keyed` | Paths whose state is keyed, including absence and symlink chains |
| `[outside.stores]` | Paths of caches whose own keys govern reuse, with a reason for each grant |
| `[outside.listed]` | Folder listings allowed by literal path, with a reason for each grant |
| `[outside] mise_tools` | Additional installations specified as `NAME@VERSION` |

The profile includes system paths under the macOS and Xcode identity, the keyed mise installations
and program, and the task's private temporary directory. Host items cover the time zone, selected
preferences, fonts, hosts file and Xcode version files. Tasks with the screen lock also key display
information. The checkout's build and Raven folders allow fresh outputs. An entry left by an
earlier run is refused unless it is a product, a keyed retained input or a named store. The runner's
pass and timing stores are refused. Raven's `audit` scratch parent is a named store because each
`raven lean olean` invocation creates and reads its own randomly named directory there.
For a binary that a task builds and immediately runs, use `bin/raven builds run` and put both
commands in the same private Raven run. A binary at a fixed Raven path can outlive the task and
enters the product comparison when a later command reads it.

`$raven` is the Raven output location, `$build` is the checkout build directory, and `$checks`
covers shared compiled tests, slots and locks. `$parents` expands to the checkout's ancestors
other than `/`. Ancestors ordinarily get metadata access. Gekko allows listing `$parents` for
Odin's relative path resolution and `$raven` for its private run-directory setup. The entries
in these two listings are outside the key.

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
  When the runner supplies `CHECK_WAIT_LOG`, `ensure_slot` records machine-slot waits,
  `exclusive` records named-resource waits, and `parallel` records extra lanes' slot waits.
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

The runner grants Git metadata only when scanning finds a Git call or a task declares
`git = "reason"`. It records HEAD, the current loose branch, the index, configuration files,
packed refs and the corresponding submodule metadata. A linked worktree has its own HEAD. The
allowlist admits individual files, metadata for their parent directories, and Git's object store
with configured alternates. It refuses loose refs of other branches, reflogs and worktree lists.
Git commands such as `reflog` can succeed with empty output under this policy.

## Limits

* A computed path in an otherwise unobserved folder can be absent without leaving an input.
  Declare a path whose presence determines a verdict in `reads`, `retained` or `outside.keyed`.
* System caches, content-addressed Git objects, metadata of outside ancestors, and the explicitly
  listed `$parents` and `$raven` names are covered by the policy's documented exceptions.
* Mark a task `always` when its verdict depends on measured time, uncontrolled randomness,
  a live service, or a retained store without independently verified keys.
* Files created concurrently by another task are outside dependency ordering unless the task
  declares the producer. Use dependencies for products and `after` for order alone.
* The compiled test store relies on Odin source dependencies. Linker discovery of outside
  libraries and compile-time `#exists` checks remain open.
* Killing both the runner and its supervisor can leave child processes. Work started outside
  the runner or helper does not take a shared machine slot.

A release check forces task execution with `ODIN_CHECK_RELEASE=1 mise run check -- --all --force`.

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

Raven checks the scheduler invariants in `tests/check_runner/locks.qnt` and the reuse invariant
in `tests/check_runner/reuse.qnt` through `mise run verify:formal`. Use
`mise run verify:check-runner` for existing runner, compiler-store and scheduling tests and
`mise run test:check-runner` for tests of the time budget, input invalidation and the outside profile.
Set `ODIN_CHECK_CONTROLS=1` to include each part's source mutants and Quint refutations.

The layout task keys Raven's `layout-reference` directory and the
`GEKKO_REQUIRE_LAYOUT_REFERENCES` switch. The runner sees a reference directory appear,
disappear or change before reusing an earlier layout pass.

After Bukko pins the updated runner, its adapter can drop the root assignment, config and
environment loaders, tree and scanner overrides, submodule state override, context and inventory
overrides, input and record overrides, sandbox launch overrides, and final flush and summary
overrides. The migration design maps each override to its shared replacement. Bukko's seed checks
and repository-specific configuration still live in Bukko.
