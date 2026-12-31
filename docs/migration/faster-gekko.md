# Faster checks of equal strength (`faster-gekko`)

Base commit `5d7f7f3f1de5007cfd4f03bbb8f0d4903d5308a5`. This records the approved
design and the implementation's coverage correction. Measurements use the
shared 10-core machine. "Extra" marks a task outside `test`.

## 1. Result in short

| Brief item | Decision |
| --- | --- |
| 1. Repeated Lean and Quint work | `scripts/formal_part.py` guards the 12 delegated random replay sets and eight directed window-capture witnesses. Seven separate typechecks, one repeated simulation and two loops of processes also go. |
| 2. `raven builds odin` | A shared `scripts/odin_build.py`, one line in each driver's command function, and the inline commands in `mise.toml`. |
| 3. Jobs of `verify:formal` | Drop `--jobs 2`. Raven already chooses the number of cores, at most 4. |
| 4. `bin/raven` | Build with `-o:size`. |
| 5. Fresh release check | Already done: `test:release` sets `RAVEN_VERIFY_FRESH = "1"` (`mise.toml:562`) and R9 enforces it. Do not change it. |
| 6. Tasks above 300 s | Two model changes reduce formal work. Gate attempt 5 measured 1019 s cold for `verify:formal`. Four other tasks exceeded 300 s in the shared run. The helper now reports machine-slot wait duration. |

Not in one pass: section 11.

## 2. Verified current gap

### Formal work done twice

These steps generate 100 traces of 60 steps with seed 12345 and replay them.
Their only verdict is "100 traces replayed". `verify:formal` simulates the same
model and replays it through the same replay package.

| Task step | Model | Replay |
| --- | --- | --- |
| `popup/check.py:222` | `popup/owner.qnt` | `popup/replay` |
| `region_blur/check.py:204` | `region_blur/lifetime.qnt` | `region_blur/replay` |
| `tests/close_request/check.py:164` | `tests/close_request/close.qnt` | `tests/close_request/replay` |
| `text_field/check.py:179` | `text_field/slot.qnt` | `text_field/replay` |
| `text/sweep/check.py:380` | `text/sweep/sweep.qnt` | `text/sweep/replay` |
| `tests/ime_multiline/check.py:78` | `ime/multiline.qnt` | `ime/multiline_replay` |
| `tests/text_panes/check.py:158` | `text_panes/panes.qnt` | `text_panes/replay` |
| `.riela/workflows/projected-pass/verify.py:79` | `projected/lifetime.qnt` | `projected/replay` |
| `.riela/workflows/window-retirement/verify.py:82` | `window/retirement/lifetime.qnt` | `window/retirement/replay` |
| `.riela/workflows/window-backdrop/verify.py:106` | `window/backdrop/appearance.qnt` | `window/backdrop/replay` |
| `.riela/workflows/window-fixture/verify.py:82` | `window/fixture/scale.qnt` | `window/fixture/replay` |
| `.riela/workflows/caret-boundaries/verify.py:176` | `text/boundaries/boundary.qnt` | `text/boundaries/replay` |

`bin/raven verify --list` contains all 12 model and replay pairs. `scripts/check_media.py` runs the five Riela files with `formal=False`.

Further repetition:

- `gputest/check.py:730-748` calls `raven quint simulate ... 100 50 47` directly
  after the `quint run` with those numbers. The 100 traces are the same set, and
  the second set is only copied into the evidence.
- A `quint typecheck` directly precedes a `quint run` or `quint test` of the same
  file, which parses and typechecks it again: `status_item/check.py:1146`,
  `tests/dialogs/check.py:379`, `tests/file_sheet/check.py:499`,
  `tests/resident_window/check.py:589`, `tests/unattended_status_item/check.py:330`,
  `tests/unattended_window/check.py:318`, `tests/resident_unattended/check.py:328` (extra).
- `pixel_buffer/check.py:601-608` starts `quint test` eight times and
  `pixel_buffer/pass/lifetime/verify_traces.py:52-59` four times, once per name.

### Slow models

- `gputest/lifecycle.qnt:432` evaluates `isEnabled` for all 224 candidate tuples
  at every step, though `mkGood` depends on only 60 different ones.
- `scene_paint/painter.qnt:373-411` has fault steps without an enabling guard.
  The simulator then tries up to 14,400 choices to learn that none is enabled.
  This is why `raven.json:8` lowers it to 100 samples, a tenth of the default.
  Even so it took 97.5 s in the last whole run and 110 s in an unchanged run.

### Builds

- `mise.toml` has direct `odin test` or `odin build` commands at lines 39-43,
  50-51, 212, 223-225, 241, 251-252, 263-264, 277, 323-324, 365, 428, 430,
  476-477, 485, 487, 504, 507 and 519-522. They compile on every run and share
  no compile slots.
- About 40 drivers call `["odin", "build" | "test", ...]` through their own
  `run`, `run_cmd`, `execute` or `command` function.
- `mise.toml:34` builds Raven with `-o:none`; `mise.toml:569` passes `--jobs 2`.

### Production read

`window/fake.odin:169` reads `w.capture.phase` without an atomic load. The
native backend uses `sync.atomic_load` for that field (`window/backend.odin:561`).

## 3. User journey

1. A developer changes one package and runs its task. Unchanged programs are not
   compiled again; every test still runs.
2. They run `mise run check`. Each model and replay runs in `verify:formal` and
   nowhere else, unless a task needs a different set for its own verdict.
3. If someone skips a model, lowers its samples or removes `verify:formal` from
   `test`, the task that relied on it fails and names the part and the numbers.
4. Before a release, `mise run test:release` reuses no formal result and runs the
   fault controls.

## 4. Invariants

1. The consolidated replay retains every legacy trace. Section 7 describes the coverage check.
2. A driver may drop a formal step only if `formal_part` passes at the same place.
3. Tests run every time. Only compilation is reused.
4. A mutant, a staged copy or an expected failure never uses the shared program
   store and never goes through `odin_build.shared` as a shared build.
5. A command whose compiler output is judged stays direct: a reused build prints
   no warnings.
6. `-o:size` occurs exactly once in `mise.toml`, in `build:raven`.
7. `verify:formal` is exactly `bin/raven verify`.
8. Fault controls run only with `ODIN_CHECK_CONTROLS=1`.
9. `vendor/` does not change.

## 5. Packages and exact API

No Odin package boundary or public Odin API changes.

### `scripts/formal_part.py`

```python
class Missing(Exception): ...

def proved(path: str) -> None
def modelled(path: str, *, samples=1000, steps=60, traces=100, seed=12345, runs=0) -> None
def replayed(model: str, replay: str, *, samples=100, steps=60, traces=100,
             seed=12345, flags=()) -> None
```

Paths are relative to the checkout. Each function returns nothing or raises
`Missing` with one line that names the part, what was required and what was found.
`replayed` first applies `modelled`. All of them check, in this order:

1. The file or directory exists and is tracked by the checkout.
2. It is not under `skip` in `raven.json`.
3. It is in the plan printed by `bin/raven verify --list`. The lines look like
   `model        popup/owner.qnt (simulate 1000x60, 9 runs)` and
   `replay       popup/replay (popup/owner.qnt)`. `replayed` requires the model
   between the parentheses. The run count is optional and can be singular:
   `model        text/sweep/sweep.qnt (simulate 1000x60)` and `..., 1 run)`.
   The list also contains `build`, `check`, `refute` and `would run ...` lines.
   Ignore those; only a `model`, `replay` or `proof` line at the start counts.
4. Samples, steps and traces are at least the required numbers and the seed is
   equal. The list shows neither traces nor seed, so read `raven.json` and apply
   Raven's defaults: 1000 samples, 60 steps, 100 traces, seed 12345
   (`vendor/raven/formal/discover.odin:153-156`). Samples and steps from the list
   must agree with the values read. A consolidated 1000-trace profile also
   requires the trace and sample counts to match.
5. Every flag in `flags` is in the replay's `flags`. With `runs=N` the model line
   shows at least N runs, and `raven.json` sets no `runs` pattern for the model.
6. `verify:formal` is in `tasks.test.depends` and its `run` is `bin/raven verify`.

An unreadable list, a nonzero exit or an unknown line format raises `Missing`; it
never passes. The list is read once per process (`functools.lru_cache`). It costs
about 1.1 to 1.5 s with the `-o:size` Raven. For tests, one internal function
takes the plan text, the parsed `raven.json`, the parsed `mise.toml` and the root.

`formal_part` proves that the part is *planned at full strength*, not that it
passed. A task run alone therefore no longer replays the random set. The verdict
comes from `verify:formal` in `test`. Say this in the module's docstring.

### `scripts/odin_build.py`

```python
def shared(argv, cwd=ROOT) -> list[str]
```

It returns `argv` as strings, unchanged or rewritten. It starts no process.

- Accepted prefix: `odin build PKG` or `odin test PKG`, optionally after
  `mise exec --`. The result starts with `ROOT/bin/raven builds odin build|test`.
- For `test`: drop `-out:`; turn the defines `ODIN_TEST_NAMES`,
  `ODIN_TEST_THREADS` and `ODIN_TEST_RANDOM_SEED` into `-tests:`, `-threads:` and
  `-seed:` after `--`. Keep every other flag in order.
- For `build`: keep `-out:`, which must lie outside the program store.
- Return `argv` unchanged when the package or `cwd` is not lexically below
  `ROOT`; when a flag is `-build-mode:*`, `-overlay*`, `-export-*`, `-show-*`,
  `-keep-*` or `-print-linker-flags`; and for `check`, `run`, `version`, `root`.
  Use `os.path.abspath`, never `resolve()`: mutant trees contain symlinks into
  the checkout, and resolving them would send a mutant to the shared store.
- An `odin test` without a selected name must not gain one. Raven fails on a name
  that matches no test, so a wrong selection cannot pass.

Callers opt out by not calling it: expected build failures, and builds whose
output is judged (`tests/motion/check.py:186-200`).

## 6. Ownership and failure paths

- Raven owns the program store, its locks and its 2 GiB limit. `check_runner.py`
  keeps its own store for binaries that need `-build-mode:test` or a dependency
  list. The two stores never share a file.
- `RAVEN_COMPILE_SLOTS = "4"` in `[env]` of `mise.toml` bounds shared builds. It
  is a limit, not a cache key. Private builds are not counted by it (section 11).
- A failed compilation is not stored, and its exit code and output pass through.
  A failed test fails the task even when its program was reused.
- If `bin/raven` is missing, the command fails. There is no fallback to `odin`.
  Every task that uses the helper must therefore depend on `build:raven`.
- `formal_part` only reads. `bin/raven verify --list` runs as a foreground child.
- The atomic load in `window/fake.odin` changes no ownership. The renderer still
  owns the capture, and `release` only observes its phase.

## 7. Removed runs and the check that remains

| Removed | What finds the same defect |
| --- | --- |
| The 12 random run-and-replay steps | `verify:formal`: 1000 samples against `safe`, all 1000 traces replayed by the same package |
| `raven quint simulate` in gputest | The `quint run` directly before it: the 100 traces were equal sets |
| Seven typechecks | The next `quint run` or `quint test` of that file, and `quint check` in `verify:formal` |
| Eight `quint test` processes in `tests/window_capture/check.py`, whose only verdict was exit 0 | `verify:formal`: the same eight runs of `window/capture/lifecycle.qnt` in one process, one trace required for each. The driver still compares the declared names with its list |
| 8 + 4 `quint test` processes | The same names in one process; every name must still produce its trace |

**Trace coverage.** A Raven profile of 1000 samples and 101 traces does not
include the last trace of the legacy 100-sample run. Using 1000 traces with
1000 samples retains that trace. We compared each legacy 100-trace set at seed
12345, 60 steps, with the corresponding Raven output. All 1200 legacy state
sequences are present and all 12 Raven replays passed. The guard requires a
trace for every sample for these consolidated profiles.

**These stay**, because their verdict is more than a count:

- Directed traces (`--step NAME`, `quint test`): exact sets of names, independent
  expectations, and the originals for the tampered traces.
- Random sets with coverage checks or other seeds: atlas, quad_store, layout,
  pasteboard, pixel_buffer, scene_paint, surface, status_item, dialogs,
  file_sheet, resident_window, the unattended tasks, emphasis, the pass lifetime
  (seeds 41 and 73), gputest (seed 47), and popup (seeds 17, 101 and 2026).
- The five-trace sets of boundaries and sweep that serve as tamper originals.
- Lean `olean` builds and driver runs whose rows are compared with Odin.

## 8. What the models must establish

No new Lean theorem or Quint model is warranted: no new state machine exists.
Two models get cheaper evaluation.

### `gputest/lifecycle.qnt`: same candidates, same order

`mkGood` reads the third field only for `begin` and the fourth only for
`make_color`. Evaluate the 60 canonical tuples and select from `ALL` as before.

```quint
  pure def canon(t: (str, int, int, int)): (str, int, int, int) =
    (t._1, t._2, if (t._1 == "begin") t._3 else 0, if (t._1 == "make_color") t._4 else 1)
  pure val CANON: Set[(str, int, int, int)] = ALL.map(t => canon(t))
  // in step, replacing line 432:
    val on = CANON.filter(u => isEnabled(cur, u))
    val live = ALL.filter(u => on.contains(canon(u)))
  // at the end of the module:
  val canonOk: bool = ALL.forall(t => mkGood(cur, t) == mkGood(cur, canon(t)))
  run canonicalCandidatesTest =
    init.expect(CANON.size() == 60 and ALL.size() == 224 and canonOk)
```

Extend the run by a few steps after `init`, so that `canonOk` is also tested with
generations that differ. The run adds one directed trace; `gputest/check.py:700`
requires a superset of names, so it accepts this.

Measured: 60 samples of 60 steps, seed 12345, load 7.5: **60 of 60 traces equal**.
9.89 s wall and 11.03 CPU seconds became 6.38 and 8.02.

### `scene_paint/painter.qnt`: exact enabling guards

Rename each body to `NAMEPick` and add `action NAME = all { GUARD, NAMEPick }`:

| Step | Guard |
| --- | --- |
| `stepDraw` | `cur.pending == 0` |
| `stepDrawFault` | `cur.pending == 0`, `cur.live == 1`, `cur.mode != "Capture"` |
| `stepCapture` | `cur.outs.nth(0).held == 0 or cur.outs.nth(1).held == 0` |
| `stepCaptureFault` | the guard of `stepCapture`, `cur.live == 1`, `cur.mode != "Draw"` |

The transition relation is the same by inspection: when a guard is false every
choice was disabled, and when it is true at least one is enabled. This is an
argument from the source, not a machine-checked proof. The random draws differ,
so **the traces are not equal to the old ones**. Both versions reached the same
22 (operation, result) pairs in 30 samples of 60 steps, with different counts.

Measured: 14.9 s wall and 16.0 CPU seconds became 2.8 and 4.0 (30x60). With the
guards, 1000x60 took 17.4 s wall and 18.2 CPU seconds without a violation, and
all 14 directed runs passed. So `"samples": 100` can go: the model is checked
with ten times as many samples in a fraction of the time.

## 9. Files

| File | Change |
| --- | --- |
| `scripts/formal_part.py`, `tests/formal_part/test_formal_part.py` | new |
| `scripts/odin_build.py`, `tests/odin_build/test_odin_build.py` | new |
| `mise.toml` | `build:raven`, `verify:formal`, `[env]`, inline commands, `verify:check-modes` |
| `raven.json` | painter samples removed, `"traces": 1000` for the 12 models |
| `gputest/lifecycle.qnt`, `scene_paint/painter.qnt` | section 8 |
| `gputest/check.py`, the 12 files and 7 typecheck files of section 2 | steps removed |
| `pixel_buffer/check.py`, `pixel_buffer/pass/lifetime/verify_traces.py` | merged processes |
| The four `test_verify.py` of projected-pass, window-retirement, window-fixture, window-backdrop, and that of caret-boundaries | expectations for `formal=False` |
| Drivers of tasks in `test` that build in the checkout | one line each |
| `tests/driver_controls/test_drivers.py`, `scripts/test_gate_verdicts.py` | accept the Raven form of a command |
| `tests/check_modes/check.py`, `test_check.py` | R1 exemption, R17, R18 |
| `window/fake.odin` | atomic load |
| `tests/window_capture/check.py` | full-set guard for all eight declared directed witnesses |
| `scripts/check_runner.py`, `tests/check_runner/test_runner.py` | report time spent waiting for a machine slot and test both occupied and free slots |
| `check-runner.toml` | cold formal timing and largest parts in `slow_reason` |
| `docs/migration/check-runner.md` | which store is for what |

### `verify:check-modes`

The task exists and is already in `tasks.test.depends`. Keep that. Its content
becomes exactly:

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
  "python -B tests/formal_part/test_formal_part.py",
  "python -B tests/odin_build/test_odin_build.py",
]
```

The two new tests use fixture text and a fake root. They need neither
`bin/raven` nor a compiler, so the task needs no new dependency.

New rules in `tests/check_modes/check.py`:

- **R1**: accept `-o:size` only in `build:raven`, exactly once, and require it.
- **R17**: in tasks reachable from `test`, an inline `odin build` or `odin test`
  is written `bin/raven builds odin ...`, and that task depends on `build:raven`.
  Exempt `build:raven` itself. Benchmarks are not reachable from `test`.
- **R18**: `verify:formal` runs exactly `bin/raven verify`.

R12 and the `ODIN` patterns still match `bin/raven builds odin test`, so the
fatal bad-memory define stays compulsory.

## 10. Implementation steps

Run the prebuild typecheck of the runtime instructions after every edit.

1. **Atomic load.** In `window/fake.odin` add `import "core:sync"` and change line
   169 to `Capture_Phase(sync.atomic_load(&w.capture.phase)) != .Empty`. Run
   `odin check window -no-entry-point`, the window tests and `verify:safety`.
2. **Lifecycle model.** Apply section 8. Repeat the comparison of 60 samples with
   seed 12345 against the base version; all traces must be equal.
3. **Painter model.** Apply the four guards. Remove `"samples": 100`, which
   leaves no entry for the painter. Run the model with 1000 samples, its directed runs,
   its replay, and `check_random_set` of `scene_paint/check.py`.
4. **`raven.json`.** Add `"traces": 1000` to the 12 models. Keep the existing
   `verify` and `refute` entries. Run `bin/raven verify` with those paths.
5. **`formal_part.py`** and its tests (section 5).
6. **Remove the 12 steps.** Put `formal_part.replayed(model, replay)` at the same
   place, and pass the hook defines of that replay as `flags`. Convert `Missing`
   to the driver's own failure. In the Riela files do this only for
   `formal=False`; with `formal=True` keep both commands. Update the five
   `test_verify.py` files. Keep all directed, tamper and native steps.
7. **Remove** the gputest simulation (`:730-748`) with its trace directory, and
   the seven typecheck steps. If a driver counts its steps or logs, update the
   expected number.
8. **Merge the loops.** Use one `quint test` with `--match '^(a|b|...)$'` and an
   output pattern that contains the test name. Require exactly the expected set
   of trace files, each nonempty. `audit_quint_output` must still check every name.
   For `pixel_buffer` 8 of 8 traces were equal. For `verify_traces.py` equality
   has not been measured: compare the four traces with those of the base, and
   leave that loop alone if they differ.
9. **Raven build.** In `build:raven` replace `-o:none` by `-o:size`, and set
   `verify:formal` to `run = "bin/raven verify"`. Add the R1 exemption and R18.
   Update the `slow_reason` of `verify:formal` in `check-runner.toml` with the
   newly measured time.
10. **`odin_build.py`** and its tests. Then add `RAVEN_COMPILE_SLOTS = "4"` to
    `[env]`.
11. **Inline commands.** Rewrite the lines listed in section 2, for example:

    ```sh
    bin/raven builds odin test ui -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
    bin/raven builds odin test ime -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -- -threads:1
    out=$(bin/raven home --create) || exit 1; bin/raven builds odin build ime/replay -out:"$out/ime-replay"
    ```

    Keep `MTL_DEBUG_LAYER=1` in front of the GPU tests and `ODIN_TEST_INLINE` as a
    define. Keep the `check_modes.py` loops. Add `build:raven` to `depends` where it
    is missing. In `verify:packages`, `check_hidden.py "$out"` uses only the
    directory, not the dropped test binaries. Then enable R17.
12. **Drivers.** In the command function of each driver that a task of `test`
    starts, add `argv = odin_build.shared(argv, cwd)` before the process starts.
    Do this one driver at a time and run its task. Before each one:
    - Search for readers of a test's `-out` file. If there are any, leave that
      command direct.
    - Leave commands direct whose output is searched for warnings, and commands
      that must fail to compile.
    - `tests/close_request/check.py`, `text/sweep/check.py` and
      `pixel_buffer/check.py` select tests with `ODIN_TEST_NAMES`. Give the names
      their package prefix (`text.`, `gekko_pixel_buffer.`), and require the
      expected number of tests in the output.
    - A driver that already uses `check_runner.odin_binary` keeps it.

    The order is by benefit: text drivers, window drivers, `images`,
    `pixel_buffer`, then the rest. If time runs out, stop at a driver boundary and
    list the unconverted drivers in the report. Steps 1 to 11 must be complete.
13. **Test doubles.** Teach `child()` and `compile()` in `test_drivers.py`, and
    `test_gate_verdicts.py`, the command form `ROOT/bin/raven builds odin`.
14. **Inputs.** Compare `python3 -B scripts/check_runner.py inputs TASK` before
    and after, for each changed task. `test:shapes` had 65 files. The new list may
    gain helper files; it must not lose an Odin source. If it does, declare the
    package under `reads` of that task in `check-runner.toml`.
15. **Window capture.** Replace its eight witness processes by
    `formal_part.modelled('window/capture/lifecycle.qnt', runs=8)` and keep the
    comparison of the declared names.
16. **Slot waits.** Let `ensure_slot` in `scripts/check_runner.py` print how long
    it waited, as `exclusive` does. Locking does not change.
17. Run the checks of section 12, then report times with load and CPU seconds.

## 11. Deliberately left open

- **46 directed `quint run --step NAME` starts** of about 1.5 s each: atlas 8,
  quad_store 7, status_item 3, dialogs 5, file_sheet 8, unattended_window 13,
  unattended_status_item 2. Each uses another `--step`, so one run with N samples
  would not cover the same names. They first need `run` definitions in the models.
- **Cold `verify:formal` exceeds 300 s.** The first whole gate measured 1019 s on
  a machine shared with other suites; 199 s were reported as waiting for a
  verification slot. The estimate of 370 s without contention is still not
  confirmed. The `slow_reason` stays.
- **The 30 minute budget is not shown to be met.** That gate took 2047 s. Three
  tasks above 300 s (text-field, motion, draw-helpers) spent 10 to 14 minutes
  waiting for a machine slot. An otherwise idle run has to decide.
- `window/retirement/controls.py` starts two directed traces separately.
- `-build-mode:test`, `-build-mode:obj`, dependency exports and `odin run` stay on
  `check_runner.odin_binary` or private builds.
- Repeated compilation of Lean imports in the driver runs.
- Standalone diagnostics outside `test` (`pixel_buffer/optimization`, `region`,
  `pass/check.py`) are not converted.

### Can `test` use the compiled test store of `check_runner.py`?

Yes, and it already does: `odin_binary` and `run_tests` work under plain
`mise run test`, and atlas, layout, popup, quad_store, scene_paint and
status_item use them. The *pass* store is different. `test` must keep running
every task; only `mise run check` reuses passes. Emaki and Bukko should adopt the
compile side first, through `raven builds odin` or `odin_binary` with `run_tests`
and `parallel`. Pass reuse pays off only after their tasks declare narrow inputs;
most Gekko tasks still read the whole checkout.

### Gekko gaps

No Metal or native primitive is missing for this slice. Gaps in Raven, to be
reported there and not patched here: `raven builds odin` cannot return the path of
a test binary, export dependencies, build an object, or count a private build
against the compile slots. `raven verify --list` shows neither traces nor seed.

### Duplicated code

`formal_part.py`, `build_once.py`, `check_modes.py` and `fault_controls.py` exist,
or will exist, as separate copies in the Gekko, Emaki and Bukko family.
`formal_part.py` and `odin_build.py` use no Gekko names apart from the root, so
they can move to a shared place later.

## 12. Acceptance tests

| Test | Expected result, and where it comes from |
| --- | --- |
| `formal_part` accepts a fixture plan with 1000x60, 101 traces, seed 12345 | The numbers are written in the test, not read from `raven.json` |
| It refuses, one test each: missing file, skipped replay, model absent from the plan, 99 samples, 59 steps, 99 traces, seed 12346, replay of another model, missing flag, `verify:formal` absent from `test`, `bin/raven verify popup`, garbled list | One line that names the part |
| The directed run guard requires eight planned runs | Eight pass. Seven, an absent count and a configured run pattern each fail. |
| Standalone check helper acquires a machine slot | A wait of at least one second prints its duration. A free slot produces no line. |
| `odin_build.shared` table: test, build, `mise exec --` prefix, three moved defines, unchanged private forms | Full argument lists written by hand |
| Lifecycle traces | 60 of 60 equal to the base file at the same seed |
| `canonicalCandidatesTest` | 60 and 224, counted by hand from the operation table |
| Merged `quint test` | Name set and content equal to one process per name |
| Second run of `bin/raven builds odin test ui` | Runs all 60 tests again and compiles nothing |
| `window` tests | Pass with the atomic load |

Fault controls. The tests that refuse bad input run always. Those that change a
model or a source run only with `ODIN_CHECK_CONTROLS=1` through
`scripts/fault_controls.py`:

1. Replace `t._3` by `0` in the `begin` case of `canon`:
   `canonicalCandidatesTest` must fail. Tried by hand: it exits 1.
2. In a copy of `raven.json`, put `popup/replay` under `skip`, then set
   `popup/owner.qnt` to 99 samples: `formal_part.replayed` must fail both times.
3. Replace `abspath` by `realpath` in a copy of `odin_build.py`, with a package
   that is a symlink from a temporary tree into the root: the test that requires
   an unchanged command must fail.
4. In `test_check.py`: put `--jobs 2` back (R18), use a direct `odin test ui`
   (R17), and use `-o:size` in a second task (R1). Each must be rejected by its rule.

Commands for the implementer: the prebuild typecheck; `mise run verify:check-modes`;
`mise run verify:raven-output` after the last edit, because it scans every Python,
shell and TOML file for the retired `.raven` directory and also matches an
attribute called `raven`; `mise run verify:safety`; `mise run verify:packages`; `mise run test:window`;
`mise run test:gputest`; `mise run test:scene-paint`; every task whose driver
changed; `bin/raven verify`; and the tasks of the changed controls with
`ODIN_CHECK_CONTROLS=1`. The gate runs the complete `test`.

## 13. Other measurements

| Subject | Before | After | Load |
| --- | --- | --- | --- |
| `raven verify --list`, two runs | 4.71 and 3.48 s wall, 3.5 and 3.2 CPU s | 1.51 and 1.11 s wall, 0.8 CPU s with `-o:size` | 6.6 |
| Building Raven with `-o:size` | - | 16.5 s | not recorded |
| `pixel_buffer` eight tests | 12.6 s, two at a time | 6.8 s in one process | not recorded |

The last whole log (`notes/controls-gekko/verify-4.log`) took 842 s:
`verify:formal` 840 s with two jobs and nothing reused, scene-paint 211, gputest
129, window-text 122 and check-modes 108. Within it the lifecycle model took
176.6 s and the painter 97.5 s.

During the design no Odin source changed, so neither the safety check nor the
prebuild typecheck was run, and the complete suite was not run.

## Implementation evidence

- The equivalent lifecycle simulation took 10.86 s wall and 10.64 CPU s for
  the base at load 14.76, then 6.62 s wall and 7.53 CPU s at load 16.51.
  All 60 state sequences matched. The directed canonicalization check passed,
  and the fault control rejected a version that discarded the begin color.
- Focused Raven verification passed 49 parts in 169.70 s wall and 517.46 CPU s,
  starting at load 14.50. It checked the 12 consolidated model/replay pairs and
  both optimized models. The lifecycle model took 112.5 s and painter took
  62.5 s with their 1000-sample profiles, including the model task's directed work.
- The live Gekko gputest verified that the discarded simulation reproduced all
  100 state sequences in its retained seeded run. Both pixel-buffer directed
  batches reproduced their original state sequences, 8 of 8 and 4 of 4.
- An unchanged UI binary ran all 60 tests on both invocations. The second run
  reported cache reuse and took 1.57 s wall and 0.92 CPU s.
- Gate attempt 5 exited 1 after 2047 s on a shared machine. The legacy-output
  scan was the sole task failure. Renaming the test fixture attribute
  `self.prefix` resolved the match. The 30-minute full-suite budget was missed
  in that run. An otherwise idle run and the 10-minute unchanged-run budget
  remain unmeasured.
- Fresh Raven verification of `window/capture/lifecycle.qnt` listed eight
  directed runs and passed the model and Veil check in 11.63 s wall and 12.60
  CPU s at load 49.12. Raven checks for one trace per declared run. The focused
  capture task passed 20 selected window tests, its witness tests and all
  three native consumer runs in 14.43 s wall and 12.60 CPU s at load 49.99.
- The ordinary check-runner task passed 54 tests in 86.23 s wall and 87.44 CPU
  s at load 28.83, with a logged 6.2 s wait to acquire a machine slot. The
  controls run passed the same 54 tests and rejected all 19 controls in 98.48 s
  wall and 145.64 CPU s at load 46.06.
