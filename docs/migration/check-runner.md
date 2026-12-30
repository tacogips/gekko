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
mise run check -- --jobs 3
python3 -B scripts/check_runner.py inputs verify:popup    # the derived inputs of one task
```

`mise run test` is unchanged and is the plain path without reuse. Exit status: 0 all passed or
reused; 1 a task failed, timed out, was blocked or stopped; 2 bad arguments, config or task
definition; 128+n stopped by signal n. Logs and `summary.json` are in `check-runner/<run>/` below the Odin build directory.

## Behaviour

* Each task starts once, after its dependencies, longest recorded chain first.
* One pool of slots for the whole machine: `flock` files under `$ODIN_BUILD_ROOT/check-runner/locks`.
  The size is the integer in `check-runner/slots`, otherwise `max(2, cores // 2)`. The kernel frees
  the lock of a dead holder.
* Each task has a supervisor in its own session with a private `TMPDIR`. It stops the task's
  processes on exit, timeout, interrupt, or when the runner dies.
* A task runs in `sandbox-exec` with only its derived inputs readable under the checkout. Reading
  any other file kills it, so a wrong guess fails the task and never reuses a stale pass.
* A pass is recorded only for a complete run whose inputs were the same before and after. The key
  holds the files, directory listings, submodule state, command, environment, tool versions, the
  Odin executable, the macOS build and SDK, producer keys, the runner and the task's config entry.
  Failures are never reused and delete the record of the same key.
* `ODIN_CHECK_RELEASE=1` also compiles optimized builds. The runner passes it to every task, so it
  is part of each key and a default pass is never a release pass. Unset and empty are the same; any
  other value exits 2 before a task starts.

## Config

Top level: `project` (name in the shared store), `suite` (task whose `depends` are the suite),
`extra` (added by `--all`), `producers` (tasks that leave files every dependant uses; never reused),
`containers` (directory names that, written in a script, do not mean their whole tree),
`timeout_minutes`, `store_gib`.

Per task, `[tasks."name"]`:

| Key | Meaning |
|---|---|
| `exclusive` | `screen` or another name: a machine-wide lock. `machine`: no other slot holder anywhere. `checkout`: nothing else of this checkout |
| `reads` | more inputs; `["."]` is the whole tree and runs without the sandbox |
| `ignore` | words in scripts that are not paths. It cannot cause a false reuse: reading an ignored file kills the task |
| `after` | order only |
| `timeout_minutes`, `pass_env` | limit; caller variables passed through |

## Helper for check scripts

```python
sys.path.insert(0, str(REPO / "scripts")); import check_runner
binary = check_runner.odin_binary("pkg", test=True, mode="none", defines=[...], flags=["-vet"])
check_runner.run_tests(binary, ["pkg.name"])            # or count=N
check_runner.parallel([(label, callable), ...])         # results in job order
with check_runner.exclusive("screen"): ...
```

* A copied (mutated) source passes `scratch=DIR`; without it the helper raises. It never reads or
  writes the store. So does a build whose own flags are under test.
* `run_tests` requires exactly the named tests to have run; a wrong or repeated name fails.
  `ODIN_TEST_NAMES` in defines is rejected.
* A test binary that rewrites `os.args` must leave flags alone, or `-tests:` never arrives.
  `status_item/detached_replay_test.odin` needed that one-line change.
* `binary.log` holds the compiler output, also when reused. The stored file is read-only and is
  named `binary`; copy it if the process name or a signature matters.

## Adopting in another repository

1. Copy `scripts/check_runner.py` unchanged. Write `check-runner.toml` (`project`, `producers`,
   `containers`). Add a `check` task: `run = "python -B scripts/check_runner.py run"`.
2. Set `exclusive = ["screen"]` on tasks that order a window or a menu bar item, `["machine"]` on
   timing measurements.
3. Run every task once with `mise run check`. For a task killed by the sandbox, add `reads` with a
   comment saying who reads it. In Gekko this was needed for tree scans
   (`darwin_imports.py .`), control copies that link every top directory, and one Lean model above
   its verifier.
4. `ODIN_CHECK_RELEASE` needs no setting; do not list it in `pass_env`.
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

Gates using the helper: popup, layout, scene_paint, status_item, atlas, quad_store. Each builds one
unmodified copy for all its controls and runs independent parts concurrently. Control counts are
still asserted (12 popup, 11 scene_paint, 9 status_item, and the `MUTANTS` lists). Popup's coverage
manifest is equal to one from before the change; the other five were not compared with a base
manifest. `gputest` now takes the trace directory that `quint simulate` reports.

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

## True repeats (proposals only; nothing removed)

| Repeat | Evidence | Proposal |
|---|---|---|
| `verify:window-text` ran all of `test:text` again | `.riela/workflows/caret-boundaries/verify.py` | done: it depends on `test:text`; `test` lists both directly in one dependency graph, so it runs once, and `verify:window-text` waits for the other checks |
| `check_media.py` runs the `prove` and `verify` stages, which repeat the Lean and Quint checks, for six workflows | `scripts/check_media.py` | second stage checks the contract stamp only (done for `caret-boundaries`: the stamp names the design files and tools) |
| `test_media_gate.py` runs in two suite tasks | `mise.toml`, `verify:projected-pass` and `verify:window-text` | keep one |
| Gates run `lean prove` then `lean olean` on the same file | `popup/check.py`, `layout/check.py` | first confirm that `olean` does the same audit |

## Verification

Raven exhaustively checks `safe` and `progress` in `tests/check_runner/locks.qnt`
through `mise run verify:formal`. Run `mise run verify:check-runner` for the
lock model's refutation control, 45 tests on small repositories and with the
real compiler, and 15 mutation controls.

The runner allows reads from configured tool directories such as `bin` when a
task produces those tools or depends on a producer. Layout reference archives in Raven's output directory
are verified against their recorded digests when the layout task runs. The
runner cannot detect when a reference copy appears outside the checkout.
