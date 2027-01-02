# controls-gekko: fault controls on request, one limit for parallel work, a time budget

Base commit `629f455`, 2026-12-31. This slice changes test tooling, `mise.toml`, `check-runner.toml` and `AGENTS.md`.
It changes no Odin, Lean or Quint file, nothing under `vendor/`, no `raven.json` and no Raven task.

Two terms:

- **Fault control**: the check breaks a copy of a source, model or proof on purpose and expects its own tests to fail. It tests the check.
- **Input test**: a damaged file, a tampered trace or a wrong argument must be refused. It tests the product or a tool, and stays in every run.

## 1. Current gap

### 1.1 Every run repeats the fault controls

`scripts/check_modes.py:14` knows only `ODIN_CHECK_RELEASE`. Every driver calls its controls without a condition, for example
`atlas/check.py:1113`, `popup/check.py:421`, `scene_paint/check.py:1563`, `gputest/check.py:1378`, `images/check.py:699`,
`pasteboard/check.py:1010`, `pixel_buffer/check.py:1010-1014`, `text/emphasis/check.py:315` and `:650-651`,
`tests/resident_window/check.py:1286`, `tests/check_runner/check.py:152`. Section 6 lists all call sites.
`AGENTS.md:61` already states the rule, but no switch implements it.

### 1.2 Proofs run twice

`verify:formal` (`mise.toml:564`) checks all 123 tracked `.lean` and `.qnt` files. About 25 drivers run `lean prove` or `quint check`
on the same files again, for example `atlas/check.py:548` and `:639`, `layout/check.py:426`, `:737`, `:738`, `gputest/check.py:581`.
`scripts/check_media.py` calls each workflow twice (`prove`, then `verify`). Five of the six repeat both commands in the second stage
(`.riela/workflows/window-fixture/verify.py:54`); only `caret-boundaries` does not.

### 1.3 Private worker counts

`check_runner.parallel` (`scripts/check_runner.py:1334`) starts an extra line only when a machine-wide slot is free. These bypass it:

- `scripts/shared_build.py:13-15`: two children per process, used by `image_codec`, `region_blur`, `text_field` and
  `tests/{consumer_gaps,draw_helpers,motion,gekko_ax,nested_svg,rest_gekko,surface_region,svg_image,text_panes}`.
- Fixed counts: `tests/close_request/check.py:308` (3), `tests/gekko_input/check.py:158` (3), `tests/gekko_side/check.py:137` (3),
  `tests/text_panes/check.py:196` (3), `tests/unattended_window/check.py:395` and `:528` (2), `tests/imports/check_hidden.py:91` (2),
  `tests/check_runner/check.py:147` and `:152` (3).

### 1.4 One task waits for all others

`[tasks.test]` (`mise.toml:195`) has no `run` step, so nothing has to move from there. The serial part is hidden in
`verify:window-text` (`mise.toml:203`): its `wait_for` names every other task, so it runs alone at the end, after the slowest one.
`check-runner.toml` does the same with `exclusive = ["screen", "checkout"]`. The original reason was that the caret verifier itself
started `test:text`. Since `--text-tested` it does not, and other `check_media.py` tasks with the same source snapshot already run beside everything.

### 1.5 No limit is enforced

`Runner.summary` (`scripts/check_runner.py`, after `record`) writes the seconds of each task but judges nothing.
The gate prints tasks above 300 s and does not fail.

### 1.6 Measurements

Source: the log of the last complete run of the Raven update, `notes/ravendone-gekko/verify-7.log`. It used 4 jobs on a machine with
load near 40, not an idle one. It ended with exit 0 after **2546 s**; the tasks add up to **8363 s**, 6048 s without `verify:formal`.
No check, proof or model was run again for this design; only the compiler threads below were measured now.

| Task above 300 s | Seconds |
|---|---:|
| `verify:formal` (148 s in the same log when it could reuse results) | 2315 |
| `test:scene-paint` | 420 |
| `verify:check-modes` | 348 |
| `verify:resident-window` | 336 |
| `verify:window-backdrop` | 307 |

Estimates from log times: fault controls about 1,600 s, repeated proofs about 1,000 s. Without both, about 3,400 s remain beside
`verify:formal`, or roughly 15 minutes with 4 jobs under the same load.

Compiler threads: `odin build -build-mode:test -o:none` of `popup`, `text` and `window` used the same processor time with 2, 4 and all
threads, and took longer with fewer. So this slice adds no `-thread-count`.

## 2. User journey

| Command | Result |
|---|---|
| `mise run verify:popup` | All real tests, then `verify:popup: fault controls left out (N source anchors checked); run ODIN_CHECK_CONTROLS=1 mise run verify:popup` |
| `ODIN_CHECK_CONTROLS=1 mise run verify:popup` | The same tests, then every control, each detected |
| Someone edits a line that a control replaces | The ordinary run fails at once and names control, file and count. No compiler is needed |
| `mise run test:controls` | The whole suite with controls, unoptimized |
| `mise run test:release` | As today: optimized builds, fresh proofs, and the controls |
| `ODIN_CHECK_CONTROLS=yes mise run ...` | Exit 2 with the reason, before the controls and before any runner task |
| `mise run check` | Ends with the tasks above 300 s; exit 1 if one has no written reason |
| `python3 -B scripts/check_runner.py times LOG` | The same rule for the log of a `mise run test` |

## 3. Invariants

- **I1.** Only `scripts/check_modes.py` decides whether controls run. `check_runner.py` validates and forwards the variable, as it does for the release variable.
- **I2.** Every real test, proof, model, replay and input test runs in every ordinary suite run. Models and proofs run once, in `verify:formal`.
- **I3.** The anchors of all controls are checked in every run, also when the controls run.
- **I4.** A driver that has finished no real test fails, with and without controls.
- **I5.** No control is deleted. With controls on, each driver detects at least the faults it detects at the base commit.
- **I6.** A run with controls and one without have different runner keys. Neither is reused for the other.
- **I7.** Extra parallel work inside a check needs a slot of the shared limit. No suite script has its own worker count.
- **I8.** A task that takes longer than the limit without a reason fails the runner's ordinary run.
- **I9.** Each task of `[tasks.test]` stays there.

**Lean and Quint.** Nothing new. The switch has two values and is covered completely by tests. The slot rule keeps its behaviour and is
already modelled in `tests/check_runner/locks.qnt`. The time limit is one comparison.

## 4. Public API

All Python, standard library only. Dependencies: drivers use `fault_controls`, which uses `check_modes`. `check_runner.py` stays
independent, because it is copied alone to other repositories. No Odin package boundary changes.

### 4.1 `scripts/check_modes.py`

```python
CONTROLS_VARIABLE = "ODIN_CHECK_CONTROLS"

def _flag(name, env):
    value = (os.environ if env is None else env).get(name, "")
    if value not in ("", "1"):
        raise ValueError(f"{name} must be 1, empty or unset, not {value!r}")
    return value == "1"

def release(env=None):
    return _flag(VARIABLE, env)

def controls(env=None):
    """Whether a check also runs its fault controls: on request and in the release check."""
    asked = _flag(CONTROLS_VARIABLE, env)  # read first, so a wrong value is an error in the release check too
    return release(env) or asked
```

New command `check_modes.py controls` prints `1` or an empty line. Exit 2 and empty stdout on a wrong value. Add it to the usage text and the docstring.

### 4.2 `scripts/fault_controls.py` (new)

```python
class Anchor(NamedTuple):
    control: str    # name of the control, for the message
    path: str       # relative to the checkout
    text: str       # exact text the control replaces
    count: int = 1  # how often it must occur

class AnchorError(Exception): ...

def check_anchors(anchors, root=ROOT) -> int
def gate(task, real, anchors, body, *, root=ROOT, env=None)
```

- `check_anchors` reads each file once and returns the number of anchors. It raises one `AnchorError` that lists **all** wrong anchors as
  `CONTROL: PATH has the text N times, expected M`. An empty list, empty text, `count < 1`, a missing file or a path outside `root` is also an `AnchorError`.
- `gate` works in this order: (1) `real` is the number of real tests, replays or compared rows the driver has finished; below 1 it raises
  `ValueError`. (2) `check_anchors`. (3) `check_modes.controls(env)`. If true, return `body()`. If false, print the line of section 2 and return `None`.
- `task` is the mise task name, because the printed command must work when pasted.
- It holds no resources and writes no file. Every error leaves the driver as a failure; no driver may catch `AnchorError` and continue.
  Drivers that turn their own `Gate` exception into a report add `AnchorError` and `ValueError` to that handler, so the exit status stays nonzero.

### 4.3 `scripts/check_runner.py`

- `CONTROLS = "ODIN_CHECK_CONTROLS"` beside `RELEASE`. `Context.__init__` validates both. A wrong value is a `ConfigError` (exit 2).
  It forwards `CONTROLS` only when set and `RELEASE` is not set, because the release check includes the controls. The value enters each key through `base_env`.
- `parallel(jobs, width=None)`: `None` means `slot_count()`. Nothing else changes.
- `exclusive(name)` prints `check helper: waited N s for NAME` after a wait of at least one second.
- Config: top-level `task_limit_seconds` (positive integer; absent means no limit, so other repositories are unaffected) and
  per-task `slow_reason` (non-empty text). Other types are a `ConfigError`.
- `over_limit(seconds, config) -> (explained, unexplained)`, a pure function on `{task: seconds}`. Exactly at the limit is allowed. Used by both callers below.
- `summary` prints `above 300 s: TASK SECONDS s: REASON` or `... no written reason`, then load before and after and `sysctl -n vm.swapusage`.
  It stores the list, swap and limit in `summary.json`. An unexplained task gives exit 1. With controls or release on, it prints the list but does
  not fail, because the budget is for the ordinary run. The pass of a slow task stays recorded.
- `times LOG` reads `[TASK] Finished in ...` lines with the units h, m, s and ms. Exit 0, or 1 for an unexplained task, or 2 for a log
  without such a line. The time of the whole run, which has no task prefix, is not a task. It also prints the `waited` lines of slow tasks but does not subtract them.

### 4.4 `scripts/shared_build.py`

Remove `WIDTH`, `SLOTS` and the `threading` use that only they need. Keep `CHILD_SECONDS`, `closure_digest` and `Builds`.

### 4.5 `scripts/check_media.py` and the six `verify.py`

`verify(base, log, prove, ..., formal=True)`. With `formal=False` the function skips `lean prove` and `quint check` and writes
`proofs left to verify:formal` to the log. Everything else stays: snapshots, contract stamp, `quint test`, builds, controls script.
`check_media.py` always passes `formal=False`. The Riela command line keeps the default, so its proof gate still proves.

## 5. Tasks

### 5.1 `verify:check-modes`, exact content

```toml
[tasks."verify:check-modes"]
description = "Check the release and fault control settings, the shared limits and the check drivers, with rejected controls"
run = [
  "python -B tests/check_modes/test_check.py",
  "python -B tests/check_modes/check.py",
  "python -B tests/fault_controls/test_fault_controls.py",
  "python -B scripts/test_gate_verdicts.py",
  "python -B scripts/test_owned_group.py",
  "python -B tests/driver_controls/test_drivers.py",
  "python -B tests/build_once/test_build_once.py",
]
```

It stays in the `depends` of `[tasks.test]`. Its rejection tests use small text fixtures and test the rules on bad input, so they run always.

### 5.2 `test:controls`, exact content

```toml
[tasks."test:controls"]
description = "Run the whole suite with every fault control"
env = { ODIN_CHECK_CONTROLS = "1" }
run = "mise run test"
```

`test:release` keeps its `env` and `run`; it includes the controls through `check_modes.controls()`. Only its description changes.

### 5.3 Order

| Task | Today | New | Reason |
|---|---|---|---|
| `verify:window-text` | waits for all, `checkout` | depends on `build:raven`, `test:text`; no `wait_for`; runner `exclusive = ["screen"]` | `--text-tested` relies on `test:text` |
| `verify:window-capture` | waits for `draw-helpers` | no `wait_for` | the screen lock replaces the order |
| `smoke:motion` | waits for both | depends on `verify:motion` only | a native run is useless when the headless tests fail |
| `smoke:scene-paint` | depends on `test:scene-paint` | unchanged | same reason |
| `test:triangles` | depends on five tasks | unchanged | it runs only the triangle part and relies on the packages below it |
| `verify:copy-stalls` | `exclusive = ["machine"]` | unchanged | it measures time |

`mise run test` does not read `check-runner.toml`. So these scripts take `check_runner.exclusive("screen")` themselves, only around the run of the native program:
`tests/draw_helpers/check.py` (`scenario`), the native run in `tests/window_capture/check.py`, the native scenarios of
`tests/motion/check.py --smoke`, and the `verify` stage of `window-fixture` in `check_media.py`. The runner's `screen` entries stay;
under the runner the lock is already held (`CHECK_HELD`) and the call does nothing.

Rule: never call `parallel` with jobs that take a lock while the caller holds that lock. `exclusive` remembers per thread and would wait for itself.

## 6. Classification of the drivers

"Body" is what `fault_controls.gate` receives. "Always" must run outside it. Lists marked **lift** are inline today and move unchanged to
module level, so that the anchors can be read without running them.

| Driver | Body | Always |
|---|---|---|
| `atlas`, `quad_store`, `layout` | `gate_controls` | replay input tests |
| `popup`, `surface`, `region_blur`, `image_codec` (**lift**) | source mutants in `gate_controls` | missing row, tampered trace; use the ordinary test binary instead of the baseline copy |
| `scene_paint` (**lift**) | mutants, `control_theorem` | `control_itf`, `control_oracle_row` |
| `status_item` (**lift**) | `control_lean`, `control_oracle`, `control_oracle_media`, `control_tooltip`, `control_abort_queue`, `control_second_rep`, `control_stale`, `control_popover` | `control_itf` |
| `text_field` | `CONTROLS` | `control_trace` |
| `images` | `run_mutants` | the rest |
| `pasteboard` (**lift**) | `gate_mutations` | the rest |
| `gputest` | `source_control`, `frame_channel_control`, `observer_control` | `replay_input_controls`, `vectors_input_controls`, `consumer_input_controls` |
| `pixel_buffer` | `decision_mutations`, `vector_mutation`, `native_mutations` | `quint_mutations` (tampered traces), `drain_fault_controls` |
| `pixel_buffer/pass/lifetime` (**lift**) | end mutation in `verify.py`, `stale_control` in `verify_traces.py` | the rest |
| `pixel_buffer/pass/stalls` | source mutants in `test_audit.py` | `run_sandwich_controls`, all other audit tests |
| `text/emphasis` (**lift** the Quint cases) | `check_quint_mutants`, `gate_mutants`, `gate_controls` | the rest |
| `text/boundaries` (**lift**) | `gate_semantic_mutation`, `gate_regression_mutations` | `gate_replay_negative_control` |
| `projected/controls.py` (**lift**) | Lean, production and directed mutants, restored runs | `control_replay`, `control_pixels` |
| `window/backdrop/controls.py` (**lift**) | staged copies, baselines, 8 mutations | vectors, directed and negative replays |
| `window/fixture/controls.py` | `MUTATIONS` and the restored run | vectors, replays |
| `window/retirement/controls.py` (**lift**) | `mutations`, `restored` | inventory, `vectors`, `deps_checks`, `clean_builds`, `directed_trace`, `corrupted_replay` |
| `tests/consumer_gaps` (**lift**) | `gate_controls`, the `PRESS_MUTATIONS` loop | the rest of `gate_press` |
| `tests/draw_helpers` | `gate_controls` | the rest |
| `tests/motion` | `gate_controls`, separately for headless and `--smoke` | the rest |
| `tests/{rest_gekko,gekko_ax,nested_svg,svg_image,surface_region}` | `MUTANTS` | the rest |
| `tests/{text_panes,gekko_side,gekko_input}` | `CONTROLS` | corrupted traces |
| `tests/close_request` | `CONTROLS` | corrupted traces |
| `tests/resident_window` (**lift**) | `control_lean`, `control_production`, `control_consumer_memory`, `control_held_window`, `control_frame_hygiene` | `control_itf`, `control_milestones`, `control_visibility` |
| `tests/resident_unattended` (**lift**) | Lean mutant, `control_mutation` | `witness_controls`, private symbol probe |
| `tests/unattended_window` | Lean mutant and mutants in `gate_controls`, `gate_fact_controls` | corrupted traces |
| `tests/unattended_status_item` | the compile of the staged representation mutant and the popover row-retirement control | pristine staged compile, truncated and corrupted traces |
| `tests/geometry_startup` | `run_control` for `CONTROLS` | the rest |
| `tests/dialogs`, `tests/file_sheet` (**lift**) | Lean mutants, `mutant_replay` | corrupted traces, changed expectation |
| `tests/check_runner` | M1 and following, model refutation | tests |
| `tests/raven_output/test_output.py` | `dialogs_control`, `output_mutant` | the rest |

The status-item stale-token control edits the guard in a staged source tree. It is a
source fault control. Its trace is unchanged.

Rules for all rows:

1. The gate is at the **call site**, after the real tests, never inside `gate_controls`. `tests/driver_controls/test_drivers.py` calls those functions directly.
2. Anchors come from the same list that the control uses. Do not write the text twice. If a list uses `replace(old, new, 1)` with only an
   "in" test (`text/emphasis` Quint cases, `window/retirement` `mutate`, `projected`, `dialogs`), measure the number of occurrences and record it as `count`.
3. A control that finds its site with a regular expression (`scene_paint` `control_theorem`) anchors the fixed text at that site. A model
   refutation anchors the text `val progressControl =` in `tests/check_runner/locks.qnt` (once, line 177).
4. Expected totals split in two: input tests are counted always, controls only when they ran. The sum with controls equals today's number.
   This concerns `popup`, `surface`, `scene_paint`, `status_item`, `region_blur`, `image_codec`, `text_field`, `tests/close_request`,
   `tests/draw_helpers`, `tests/motion`, `tests/consumer_gaps`, and `tests/geometry_startup/check.py:506` (`3 * len(CONTROLS)`).
5. A summary line or manifest never reports a control that did not run.

## 7. Repeated proofs

Remove `lean prove` and `quint check` **of tracked files** from the suite drivers. Keep every call on a mutated copy, `lean olean`,
`lean --run`, `quint test`, `quint simulate`, seeded traces and all replays.

- `lean olean` compiles with warnings as errors, so a driver alone still rejects a false theorem or `sorry`. Only the axiom audit moves to `verify:formal`.
  If a driver has no `olean` or `--run` step of the same file, it relies on `verify:formal` completely; its handoff line says so.
- Where a driver used `prove` to create the `.olean`, call `lean olean` instead.
- Where it read the theorem count from the audit line, count `theorem` declarations in the source with one function in `gate_verdicts.py`.
- Each driver prints `proofs of FILE: verify:formal`, so a single task never claims a proof it did not run.

A removed call must have its file in the list of `raven verify`. Use the saved list `notes/ravendone-gekko/gate7-formal-list.log`, because
`raven verify` must not be run while Raven is repaired.

## 8. Static rules in `tests/check_modes/check.py`

- **R8, extended**: both variables are read only by the helper and the runner, and only `test:release` and `test:controls` set them.
- **R4, extended**: `ASSIGNMENT` also accepts `controls`.
- **R9, extended**: `test:controls` is exactly the task of section 5.2.
- **R13**: a table lists each file of section 6 with its number of `fault_controls.gate(` calls. A different number, a call in an unlisted file,
  or `check_modes.controls` outside `fault_controls.py` fails.
- **R14**: a table lists each remaining `lean prove` or `quint check` call in suite scripts with count and reason ("mutated copy", "Riela proof gate"). Any other number fails.
- **R15**: no `ThreadPoolExecutor`, `BoundedSemaphore` or `max_workers` in suite scripts. Tests of the tools themselves may be listed with a reason.
- **R16**: a `wait_for` in a suite task needs a comment directly above it. No task waits for more than three others.

`test_check.py` takes 191 to 214 s because every rejection scans the whole tree again. Read and parse the tree once per process, keep parsed files by
path and content digest, and re-read only the file a test changed. The loop for R12 checks only `mise.toml`. The number of rejection tests must not fall.

## 9. Files

| Add | Change |
|---|---|
| `scripts/fault_controls.py` | `scripts/{check_modes,check_runner,shared_build,check_media,gate_verdicts,test_media_gate}.py` |
| `tests/fault_controls/test_fault_controls.py` | `tests/check_modes/{check,test_check}.py`, `tests/driver_controls/test_drivers.py` |
| | `tests/check_runner/{check,support,test_runner,test_inputs}.py` |
| | the drivers of section 6, `tests/window_capture/check.py`, `tests/imports/check_hidden.py` |
| | `.riela/workflows/{projected-pass,window-retirement,window-backdrop,copy-stalls,window-fixture,caret-boundaries}/verify.py` and the five `test_verify.py` (`copy-stalls` has none) |
| | `mise.toml`, `check-runner.toml`, `AGENTS.md`, `docs/migration/check-runner.md` |

No tracked file is deleted.

## 10. Acceptance tests

Expectations are written by hand in the test, not computed with the code under test.

**A1, settings.** All nine combinations of unset, `""`, `"1"` for the two variables: `controls()` is true exactly in the five with a `"1"`.
`"0"`, `"yes"`, `" 1"` raise for either variable, also when the other is `"1"`. The shell form gives `1\n`, `\n`, or exit 2 with empty stdout.

**A2, anchors.** A fixture file `a b a\n`: `a` twice passes and once fails with "2 times, expected 1"; `c` fails with 0; two wrong anchors give one error naming both.
Empty list, empty text, count 0, missing file and `../x` fail. A body that records calls runs 0 times without and once with the variable.
`real=0` fails in both cases. A wrong anchor fails in both cases and the body does not run.

**A3, drivers.** `test_drivers.py` runs each listed driver's `main` with a stubbed compiler: without controls it starts no command on a mutated copy
and prints the line; with controls it starts the same control commands as at the base commit.

**A4, one limit.** `setUp` points `ODIN_BUILD_ROOT` to a private directory with `check-runner/slots` set to `2`. `max_live <= 2` must hold for every driver.
A second test with `1` must give `max_live == 1` and finish, which shows that no driver waits for itself.

**A5, runner.** Limit 300: 299.9 and 300 pass, 300.1 fails without and passes with a reason. Reused tasks do not count. With controls on the same data gives exit 0.
A log with `Finished in 5m 1s`, `1h 2m`, `301.5s` and `900ms` gives 301, 3720, 301.5 and 0.9 s. A log without a match gives exit 2.
A pass without controls is not reused with controls, and the reverse. `ODIN_CHECK_CONTROLS=yes` gives exit 2 and starts no task.

**A6, order.** The dependency graph test in `test_drivers.py` (`TextGraph`) now expects caret `text == 1`, `proof == 0`, `check == 0` from the suite,
`proof == 1`, `check == 1` from the Riela proof gate, no `wait_for` on `verify:window-text`, and no `run` in `[tasks.test]`.

**A7, proof that the switch works.** Three tasks of different kinds, each run alone, without and with controls. The numbers come from the mutation lists, counted by hand:

| Task | Kind | Must be detected with controls |
|---|---|---|
| `verify:check-runner` | Python tool and Quint model | the 15 existing mutants, the new ones of this slice, 1 refutation |
| `verify:popup` | library with Lean and Quint replay | 12 in total, input tests included |
| `verify:draw-helpers` | Metal and native window | 14 |

Report seconds, load, processor time (`/usr/bin/time -l`) and swap for the six runs.

**Mutation controls of the new code.** They run in `tests/check_runner/check.py` (runner) and as rejected inputs or patched copies in
`test_fault_controls.py`; each must make the named test fail.

| Control | Change | Test |
|---|---|---|
| F1 | `gate` calls `body()` before `check_anchors` | A2, wrong anchor |
| F2 | `!=` becomes `<` in the count comparison | A2, `a` twice, expected once |
| F3 | `controls()` ignores `release` | A1 |
| M16 | the limit compares with `>=` | A5, exactly 300 |
| M17 | an unexplained slow task returns 0 | A5 |
| M18 | the controls variable is not forwarded | A5, reuse |

F1 to F3 test the shared helper and take no compiler, but they are fault controls. They go through `gate` with the task name `verify:check-modes`.

## 11. Implementation instructions

Do not run `raven verify`, `verify:formal`, `mise run test` or `mise run check` while the owner's Raven stop holds. After every edit run the prebuild typecheck of the brief.

1. Save the baseline first: run `verify:popup`, `verify:draw-helpers` and `verify:check-runner` once at the base commit and keep time and list of detected faults (A7, I5).
2. Change `scripts/check_modes.py` (4.1). Add A1 to `tests/check_modes/test_check.py`.
3. Add `scripts/fault_controls.py` (4.2) and `tests/fault_controls/test_fault_controls.py` with A2 and F1 to F3.
4. Change `scripts/check_runner.py` (4.3). `support.py` removes both variables from the caller's environment. Add A5 and M16 to M18. Gate the mutants and the refutation of `tests/check_runner/check.py`.
   Its test files and mutants use `check_runner.parallel`. Run `python -B tests/check_runner/check.py` with the variable set.
5. Convert `popup` as the pattern: lift the list, split the input tests, gate the call, remove the repeated proofs, adapt the counts. Run it without and with controls and compare with step 1.
6. Convert the other drivers of section 6 in the order of the table. For each: `python -m py_compile`, then run it alone **with** controls. That run includes the real tests, so a second one is not needed; A3 covers the other setting.
   Skip nothing silently: write a driver you could not run into the handoff.
7. In the same edit of each driver, replace private pools by `check_runner.parallel` and delete `with shared_build.SLOTS`. Do not pass a width.
   `parallel` stops at no error: it finishes the jobs and raises the first one. Keep a driver's collected error list where it has one. Remove `WIDTH` and `SLOTS` from `shared_build.py` last.
   In `scene_paint/check.py` delete `WIDTH = 2` and run `background-smoke-contract` (then 144 s, since 2027-01-02 about 14 s) in the first `parallel` beside the random Quint traces and the builds.
8. Change the six `verify.py`, `check_media.py`, their `test_verify.py` and `test_media_gate.py` (4.5). The stubs there accept `formal`.
9. Take the screen lock in the four places of section 5.3, then change `mise.toml` (5.1 to 5.3) and `check-runner.toml`:

   ```toml
   task_limit_seconds = 300
   [tasks."verify:formal"]
   slow_reason = "The first run after a change of Raven or of many proofs checks all of them; later runs reuse results. Owned by the Raven repair."
   ```

   Keep the other keys of `verify:formal`. Add no other reason without a measurement that shows why the time cannot be removed.
10. Add the static rules (section 8) and make `test_check.py` fast. Then adapt `test_drivers.py` (A3, A4, A6).
11. In `AGENTS.md` replace the bullet "Injected faults prove that a check can fail ..." by:

    > - Injected faults (fault controls) prove that a check can fail. Ordinary runs leave them out and only check that the text they replace still exists.
    >   Run a task with `ODIN_CHECK_CONTROLS=1` when you changed that check, its model or the lines its controls replace.
    >   Run `mise run test:controls` before a release; `mise run test:release` includes them. Never delete a control to save time.
    >   A new control goes through `scripts/fault_controls.py`. Tests that refuse bad input are ordinary tests and always run.
    > - Parallel work inside a check goes through `check_runner.parallel`, never through its own worker count.
    > - `mise run check` fails when a task takes over 5 minutes without a `slow_reason` in `check-runner.toml`.

    Update the config table, the helper section and the command list of `docs/migration/check-runner.md`.
12. Run `mise run verify:check-modes`, `mise run verify:check-runner` and `mise run verify:raven-output`, one at a time. `verify:check-modes` must take less than 300 s.
13. Repeat the three tasks of A7 with and without controls and record the table. Compare the detected faults with step 1.
14. Run `git diff --stat 629f455` and confirm: no deleted file, nothing under `vendor/`, no Odin, Lean or Quint file, all tasks of `[tasks.test]` present.
15. Leave these for the gate and say so: complete suite time with 4 jobs, `verify:formal`, `test:controls`, `test:release`. After its run apply `check_runner.py times LOG`.

If the pass is too long, finish whole drivers. Rule R13 lists an unconverted driver with count 0 and the reason "not converted", and the handoff names it. A half converted driver is not acceptable.

## 12. Deliberately open

1. **The 30 minutes for a cold run depend on `verify:formal`.** At 2315 s it alone exceeds them. Its speed and its own `--jobs 2` belong to the Raven repair.
2. **10 minutes without changes apply to `mise run check`.** `mise run test` reuses only the results of `raven verify` and repeats the rest, about 15 minutes by the estimate in 1.6. The gate uses `mise run test`.
   If the owner wants the 10 minutes there too, the gate has to call the runner.
3. `raven verify` and the plain `odin test` lines in `mise.toml` take no slot. The first may not be changed here; the second run one compiler per mise job.
4. `verify:window-backdrop`, `verify:window-retirement`, `verify:resident-window`, `verify:unattended-window` and `test:window` take no screen lock under `mise run test`, as today. Under the runner they do.
5. Some random and directed traces are generated by a driver and again by `verify:formal`. The driver needs the files for its Odin replay.
6. `text/sweep/check.py` and `pixel_buffer/{region,optimization}` and `pixel_buffer/pass/check.py` are in no mise task. Their controls stay unconditional.
7. The slowest tasks after this slice are estimates. If `test:scene-paint`, `verify:resident-window` or `verify:window-backdrop` is still over 300 s on an idle machine, it needs a cut, not a reason written in advance.
8. A busy machine can push a task over the limit. The run then fails; the recorded pass is reused by the next one.

## 13. Gekko gaps

None. This slice needs no primitive that Gekko lacks.

**Duplicated between Emaki and Bukko:** `scripts/check_runner.py` and `scripts/check_modes.py` exist as copies in the repositories.
Sections 4.1 to 4.3 should be copied there unchanged. `fault_controls.py` has no Gekko name in it and can be copied too.
The parallel slice `controls-emaki` needs the same three files; whichever lands second takes the files of the first. The other repositories were not read for this design.
