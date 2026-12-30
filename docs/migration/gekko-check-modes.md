# gekko-check-modes: optimized builds only in the release check

Base commit: da6baf6. The rule comes from the user (2026-12-25).

- `ODIN_CHECK_RELEASE` unset or empty: a check that today compiles `-o:none` and `-o:speed` compiles `-o:none` only.
- `ODIN_CHECK_RELEASE=1`: every check runs what it runs today.
- Any other value is an error.

## Points for the reviewer

1. **The gate rejects "no production Odin change", and this slice must not have one** ("Change no product code"). Do not add a token Odin edit. The gate owner has to waive that rule.
2. **Commands without an `-o:` flag stay as they are.** 18 of the 28 `odin` commands in `mise.toml` (`test:ime`, `test:text`, `test:window`, ...) and some in scripts name no mode. Odin then uses `-o:minimal`, not `-o:none` (`odin build -help`). They are not optimized builds, Bukko made the same choice, and adding a flag would change the release run too. `verify:check-modes` prints their number.
3. **Three archived verifiers become release-only.** `pixel_buffer/{region,optimization,pass}/check.py` are not mise tasks. Their manifest requires a `speed` and a `benchmark` stage, and `pass/region_evidence.py` audits exact command counts for two builds. Without the variable they stop with an error that names it. They never pass without running. Their Riela workflows (`pixel-region`, `import-optimization`, `pixel-pass`) then need the variable set by the caller.
4. **The runner is a second reader of the variable.** `scripts/check_runner.py` is copied alone to other repositories, so it cannot import the helper. A forgotten config line must not turn a default pass into a release pass, so the name is a constant in the runner and not a setting. It is the convention of all four repositories, not a Gekko name.

## Current gap

- `mise.toml:43`, `:55`, `:409`, `:452`, `:455` compile `-o:speed` in checks.
- 28 check scripts hold their own mode list, for example `popup/check.py:32`, `gputest/check.py:28`, `images/check.py:23`, `status_item/check.py:56`, `text/boundaries/check.py:584`, `tests/ime_multiline/check.py:69`.
- Six Riela verifiers that suite tasks or workflows run do the same, for example `.riela/workflows/window-fixture/verify.py:68`.
- Code after the loops expects two results: `images/check.py:474` (`len(outputs) == 2` with no `else`), `pixel_buffer/check.py:520`, `:522`, `:610`, `:612`, `:901`, `text/boundaries/check.py:598-608`, `text/sweep/check.py:826`.
- The runner passes only a fixed list of caller variables to a task (`scripts/check_runner.py`, `Context.__init__`). `ODIN_CHECK_RELEASE` is dropped today, so a release run through `mise run check` would reuse default passes.

## User journey

- `mise run test`, `mise run check` or one `verify:` task: no check compiles `-o:speed`.
- Before a release: `mise run test:release`. With the runner: `ODIN_CHECK_RELEASE=1 mise run check -- --all --force`.
- One check in release form: `ODIN_CHECK_RELEASE=1 mise run verify:popup`.
- `ODIN_CHECK_RELEASE=yes mise run check` stops with exit 2 before any task starts.
- `bench:*` tasks still give optimized binaries.

## Invariants

- I1. Only `scripts/check_modes.py` decides modes. The runner only validates and forwards the variable.
- I2. The mode list is never empty. The unoptimized mode comes first; release adds speed after it.
- I3. An invalid value fails the check. In a list-form task with an `extra` line, earlier unoptimized commands may already have run.
- I4. Replays, seeds, memory tracking, mutation controls and assertions stay in the default run. What moves to release: the speed builds, and pure timing (see the benchmark table).
- I5. Results are indexed by mode. A comparison between builds loops over the modes after the first. No code tests for "two".
- I6. Printed text, labels and manifests name only modes that ran.
- I7. The variable is part of the runner's key. Unset and empty give the same key.
- I8. A test that passes in one mode only is a finding in the handoff. It is not skipped and no limit is raised.

No Lean or Quint: the state is one variable with two valid values, and the tests cover it completely. The runner's lock model does not change.

## Helper

Copy `scripts/check_modes.py` of the Bukko repository to `scripts/check_modes.py` byte for byte. API: `release(env=None)`, `select(first, speed, env=None)`, `modes(env=None)`, `binary_mode(env=None)`, `describe(env=None)`; command line `modes`, `select A B`, `extra`, `binary`, `describe`; exit 2 with empty stdout on a bad value.

Shell, always with this exact ending, because a substitution inside `for` hides the error and runs nothing:

```sh
extra=$(python3 -B scripts/check_modes.py extra) || exit 2; for mode in $extra; do odin test ... -o:$mode ...; done
```

Inside a loop separate commands with `;`, not `&&`: `sh -e` ignores a failure on the left of `&&`.

Python. Files that already put `scripts` on `sys.path` (atlas, layout, popup, quad_store, scene_paint, status_item and the Riela verifiers) only add the import. The others append the path; `append` keeps `scripts/` from shadowing a local module. One import per line, because the runner's input scan reads `import NAME` lines.

```python
sys.path.append(str(REPO / "scripts"))
import check_modes  # noqa: E402

MODES = check_modes.modes()                                                    # lists
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))   # dicts
```

Keep each file's constant name, keys and flags (`debug`, `checked`, `none`).

## Tasks

"implicit" = no mode flag. All tasks not listed name no mode, or compile no Odin, and do not change.

| Task | In `test` | Default | `ODIN_CHECK_RELEASE=1` | Decided in |
|---|---|---|---|---|
| `test:metal` | yes | implicit | implicit, `gpu` also speed | `mise.toml` (`extra`) |
| `test:shapes` | yes | none | none, speed | `mise.toml` (`extra`) |
| `verify:picking` | no | none (`-debug`) | none (`-debug`), speed | `mise.toml` (`extra`) |
| `test:triangles` | yes | `metal` tests none; consumer none | `metal` tests speed; consumer none, speed | `mise.toml` (`binary`, `extra`) |
| `test:images` | yes | none | none, speed | `images/check.py` |
| `test:pasteboard` | yes | none | none, speed | `pasteboard/check.py` |
| `test:surface` | yes | none | none, speed | `surface/check.py` |
| `test:atlas` | yes | none | none, speed | `atlas/check.py` |
| `test:quad_store` | yes | none | none, speed | `quad_store/check.py` |
| `test:gputest` | yes | none | none, speed | `gputest/check.py` |
| `test:scene-paint` | yes | none; counted bench none | none, speed; timing and counted bench speed | `scene_paint/check.py` |
| `test:layout` | yes | none; no bench | none, speed; bench speed | `layout/check.py` |
| `test:status-item` | yes | none | none, speed | `status_item/check.py` |
| `test:ime-multiline` | yes | none | none, speed | `tests/ime_multiline/check.py` |
| `verify:projected-pass` | yes | none | none, speed | `.riela/workflows/projected-pass/verify.py` |
| `verify:window-retirement` | yes | none | none, speed | `.riela/workflows/window-retirement/verify.py` |
| `verify:window-backdrop` | yes | none | none, speed | `.riela/workflows/window-backdrop/verify.py` |
| `verify:window-text` | yes | none; text bench none | none, speed; text bench speed | `.riela/workflows/{window-fixture,caret-boundaries}/verify.py`, `text/boundaries/check.py` |
| `verify:copy-stalls` | yes | none | speed | `pixel_buffer/pass/benchmark/run.sh`, `pixel_buffer/pass/stalls/check.py` |
| `verify:pixel-buffer` | yes | debug; counting bench none; mutants none | debug, speed; both benches and mutants speed | `pixel_buffer/check.py` |
| `verify:pass-lifetime` | yes | debug | debug, speed | `pixel_buffer/pass/lifetime/{verify,verify_traces}.py` |
| `verify:region-blur` | yes | none | none, speed | `region_blur/check.py` |
| `verify:popup` | yes | none | none, speed | `popup/check.py` |
| `verify:image-codec` | yes | none | none, speed | `image_codec/check.py` |
| `verify:text-field` | yes | none | none, speed | `text_field/check.py` |
| `verify:text-emphasis` | yes | none; bare run and consumer none; no bench | none, speed; bare run, consumer and bench speed | `text/emphasis/check.py` |
| `verify:draw-helpers` | yes | none | none, speed | `tests/draw_helpers/check.py` |
| `verify:motion` | yes | none | none, speed | `tests/motion/check.py` |
| `verify:consumer-gaps` | yes | none | none, speed | `tests/consumer_gaps/check.py` |
| `verify:close-request` | yes | none | none, speed | `tests/close_request/check.py` |
| `verify:file-sheet` | yes | none | none, speed | `tests/file_sheet/check.py` |
| `verify:resident-window` | yes | none | none, speed | `tests/resident_window/check.py` |
| `verify:unattended-status-item` | yes | none | none, speed | `tests/unattended_status_item/check.py` |
| `verify:unattended-window` | yes | none | none, speed | `tests/unattended_window/check.py` |
| `verify:resident-unattended` | no | none | none, speed | `tests/resident_unattended/check.py` |
| `verify:dialogs` | no | none | none, speed | `tests/dialogs/check.py` |

Scripts without a mise task that follow the same rule: `text/sweep/check.py`, `.riela/workflows/quad-pack/verify.py` (`binary_mode()`), `pixel_buffer/pass/{boundaries,native_controls}.py`, `pixel_buffer/pass/lifetime/verify_{dual,pool,scoped,scoped_clip,scoped_dual}.py`, `pixel_buffer/region/check_traces.py`.

### Benchmarks

| Where | Default | Release | Reason |
|---|---|---|---|
| `bench:composite`, `bench:interleave`, `bench:quads`, `bench:quad-pair` | speed | speed | A user starts them; no check depends on them |
| `layout/check.py`, `gate_bench` | not run | speed | Timing. At `-o:none` it was not finished after 400 s. `layout/support_test.odin:55` still asserts that an update never allocates |
| `text/emphasis/check.py`, `gate_bench` | not run | speed | It only checks that 16 timing rows exist |
| `scene_paint/check.py`, timing run | not run | speed | Timing |
| `scene_paint/check.py`, counted run | none | speed | Checks counters, not time. 1.6 s at `-o:none` |
| `pixel_buffer/check.py`, `bench-speed` | not run | speed | Timing |
| `pixel_buffer/check.py`, `bench-counts` | none | speed | `check_counts` asserts copies per frame. 2.3 s at `-o:none` |
| `verify:copy-stalls` | none | speed | Audits streams, symbols and controls; has no time limit. Each program ran in under 6 s at `-o:none`, and `report.py` and `audit.py` accepted the streams |
| `text/boundaries/check.py`, `gate_benchmark` | none | speed | Its binary is the positive control of the symbol guard. The required "new median < old median" compares two algorithms: 25 to 59 times apart at `-o:none` |
| `text/sweep/check.py`, `gate_benchmark` | not run | speed | Timing of two versions of one algorithm |

A skipped benchmark prints `NAME: timing runs only with ODIN_CHECK_RELEASE=1`. A benchmark program run at `-o:none` must not be reported as a measurement.

### `test:release`

```toml
[tasks."test:release"]
description = "Run the whole suite as the release check: unoptimized and -o:speed builds"
env = { ODIN_CHECK_RELEASE = "1" }
run = "mise run test"
```

It must use `run`. With `depends = ["test"]` mise does not pass the variable to the dependencies (tried for the Bukko slice).

## Runner

In `scripts/check_runner.py`, next to the other constants:

```python
# The same switch in every repository that uses this file: "1" also compiles optimized builds.
RELEASE = "ODIN_CHECK_RELEASE"
```

In `Context.__init__`, after `self.base_env["TERM"] = "dumb"`:

```python
release = caller.get(RELEASE, "")
if release not in ("", "1"):
    raise ConfigError(f"{RELEASE} must be 1, empty or unset, not {release!r}")
if release:
    self.base_env[RELEASE] = release
```

`task_env` starts from `base_env`, and `task_inputs` already keys every task variable as `env:NAME`. Nothing else changes. `--affected` then names `env:ODIN_CHECK_RELEASE` as the changed input.

## Scripts that need more than a new mode list

| File | Change |
|---|---|
| `images/check.py:474` | `if set(outputs) != set(OPT_LEVELS): fail(...)`, then compare the output of each later level with `OPT_LEVELS[0]`. Keep the text `production decisions differ between -o:none and -o:speed`, built from the names |
| `pixel_buffer/check.py:520-522`, `:610-612` | `first, *rest = MODES`; fail if any `rest` output differs from `first`; use `outputs[first]` / `texts[first]` after that |
| `pixel_buffer/check.py:683` | `mode = check_modes.binary_mode()`. The `bench-speed` entry is in the list only in release. `bench-counts` uses `-o:{mode}`. The flags label becomes `odin-test_o:{mode}_counters_...` |
| `pixel_buffer/check.py:786` | `BUILD_FLAGS` ends with `f"-o:{check_modes.binary_mode()}"` |
| `pixel_buffer/check.py:901` | `bin-replay-{list(MODES)[-1]}` |
| `layout/check.py:1083`, `text/emphasis/check.py` `main`, `text/sweep/check.py` `main` | Call the bench gate only `if check_modes.release()`, otherwise print the line above |
| `scene_paint/check.py:1281-1320` | See below |
| `text/emphasis/check.py:449-475` | `for mode in MODES`; the bare run is in the last mode: `if mode == list(MODES)[-1]`, built with `mode`. `WORK` rows stay on `debug` |
| `text/emphasis/check.py:482` | `f"-o:{check_modes.binary_mode()}"` |
| `text/boundaries/check.py:584-613` | `select(("debug", []), ("speed", ["-o:speed"]))`; compare each later mode with `debug` for the three fields; report from `debug` |
| `text/boundaries/check.py:936`, `:1006`, `text/sweep/check.py:1090` | `f"-o:{check_modes.binary_mode()}"`. The dead-stripped probe was built and checked at `-o:none`: no CoreText, CoreGraphics or Metal symbols |
| `text/sweep/check.py:821-828` | Loop over `modes()`; require `len(set(clean_cases.values())) == 1`; print `modes=` from the list |
| `pixel_buffer/pass/benchmark/run.sh` | After `cd`: `mode=$(python3 -B scripts/check_modes.py binary) || exit 2`; build with `-o:"$mode"`. In default do not print `report.json`; print `built with -o:none: these streams are not a measurement`. The last line stays |
| `pixel_buffer/pass/stalls/check.py:834-863` | `mode = check_modes.binary_mode()`; `-o:{mode}` in the command and in `build_flags`; label `baseline_{mode}` and file `bin/baseline-{mode}` at all uses, so release keeps today's names; add `"optimization": mode` to the manifest; print the same "not a measurement" line in default. `COPY_STALLS_OK` stays |
| `pixel_buffer/pass/lifetime/verify*.py` | `select(("debug", "-debug"), ("speed", "-o:speed"))`. Final lines end with `" and ".join(modes)` instead of `debug and speed`, so release text is unchanged and `pass/check.py` still matches it |
| `pixel_buffer/pass/native_controls.py:143-145` | Collect `{label: execute(...)}` over the same `select`; fail if the devices differ; print `native {" and ".join(labels)} verified` |
| `pixel_buffer/{region,optimization,pass}/check.py` | First statement under `if __name__ == "__main__":` is `if not check_modes.release(): sys.exit("PATH is a release check: set ODIN_CHECK_RELEASE=1")`. Put it there and not in `main()`, because unit tests call `main()`. Change nothing else in them |
| `.riela/workflows/caret-boundaries/test_verify.py:39` | Assert `unit-none`. Add `test_modes_follow_the_setting`: with `patch.dict(os.environ, {check_modes.VARIABLE: value})`, `""` gives exactly `{"unit-none"}` and `"1"` gives exactly `{"unit-none", "unit-speed"}` |

Checked and safe with one mode, only the constant changes: `gputest` (`:1306` fails when a mode is missing), `layout`, `atlas`, `quad_store`, `surface` (controls use `replay-none`), `status_item`, `scene_paint` and `resident_window` (controls use `debug`), `unattended_window` and `resident_unattended` (controls use `checked`), `draw_helpers:238` (divides by `len(MODES)`), `motion:227` (zips with `MODES`).

`scene_paint`, from the machine line to the end of `smoke_and_bench`:

1. In release: build and run the timing bench as today, `rows` from its output, `bench.json`, `coverage["bench_rows"]`.
2. Always: build and run the counted bench in `list(MODES)[-1]`, with today's two assertions.
3. In default: `rows` come from the counted output (it prints the same 8 rows), `coverage["counted_rows"]`, no `bench.json`, and the skip line.
4. Validate `rows` and write the device notes once, with today's code. `main` requires those notes in both settings.

In release keep the order timing build, timing run, row checks, counted build, counted run.

## Static check: `verify:check-modes`

```toml
[tasks."verify:check-modes"]
description = "Check that only the release setting compiles optimized checks, with rejected controls"
run = [
  "python3 -B tests/check_modes/test_check.py",
  "python3 -B tests/check_modes/check.py",
]
```

Add it to `[tasks.test] depends`, after `verify:check-runner`. It compiles nothing.

Start from Bukko's `tests/check_modes/check.py` and `test_check.py` and keep the rule numbers. Differences for Gekko:

- `PRODUCT` is empty. `BENCHMARKS` is the four `bench:*` tasks. R1 skips them.
- R2: `bench:composite` and `bench:interleave` have exactly one `-o:speed` build each.
- R3: no `test*`, `verify:*` or `smoke:*` task reaches a benchmark task.
- R4 and R5: as in Bukko.
- R6 scans every tracked or new `.py` file outside `vendor/`, `.agents/` and `tests/check_modes/`. R7 does the same for `.sh` files.
- `ALLOWED = {file: (count, reason)}` lists the literals that stay. The count must match exactly, so a new literal in a listed file fails too, and so does a stale entry. Reasons are only these:
  - "benchmark": `bench/quads/compare.sh`, `bench/quads/paired.py`, `layout/check.py`, `scene_paint/check.py`, `text/emphasis/check.py`, `text/sweep/check.py`, `pixel_buffer/check.py`
  - "release-only verifier or its modules": files under `pixel_buffer/{region,optimization}/`, and `pixel_buffer/pass/{check,region_evidence}.py`
  - "test data": unit tests that use the word as a label, for example `scene_paint/test_check_smoke.py:16` and `pixel_buffer/pass/test_*.py`

  Take the counts from the scan after the edits and look at each hit. A file that is not in this list needs a reason in the handoff.
- R8: only the helper, `scripts/check_runner.py`, `tests/check_runner/` and `tests/check_modes/` may name the variable as a string value. No task except `test:release` and no `[env]` sets it.
- R9: require the release task to set `ODIN_CHECK_RELEASE=1` and `RAVEN_VERIFY_FRESH=1` and run `mise run test`.
- R10: at least 55 tasks, 20 `odin` commands and 45 files that use the helper.
- R11 (new): each of the three release-only entries has the guard as the first statement of its `__main__` block (check with `ast`).

`--list` prints each `odin` command of `mise.toml` and the shell files with its modes in both settings, as in Bukko.

R6 finds literal text only. A flag built from pieces gets past it; review has to catch that.

## Acceptance tests

Expected values come from the rule, not from the code.

- A1. Helper values, command line, shell loop and the both-modes-by-default control: Bukko's `Helper` tests, unchanged.
- A2. Static check controls. Each edits one place in a copy that passes and requires the named rule:
  - C1: `-o:$mode` back to `-o:speed` in `test:shapes` (R1)
  - C2: `MODES = ("none", "speed")` back in `popup/check.py` (R6)
  - C3: `|| exit 2` removed in `test:metal` (R4)
  - C4: `verify:popup` depends on `bench:composite` (R3)
  - C5: `ODIN_CHECK_RELEASE` removed from `test:release` (R9)
  - C6: one more `"-o:speed"` in `layout/check.py`, which is in `ALLOWED` (R6)
  - C7: the guard removed from `pixel_buffer/pass/check.py` (R11)
  - C8: `-o:"$mode"` back to `-o:speed` in `run.sh` (R7); a second reader of the variable (R8); a benchmark that loses its mode (R2); a task with only an `extra` loop (R5); an empty tree (R10)
- A3. Runner, in `tests/check_runner/test_inputs.py`. `support.py` removes an inherited `ODIN_CHECK_RELEASE` and sets it from a `self.release` attribute.
  - `test_release_setting_is_part_of_the_key`: the task writes the value it sees. Default run: `default`. Release run: runs again and writes `1`. A second release run, a default run and a run with an empty value: nothing runs.
  - `test_default_pass_is_not_a_release_pass`: a task that fails when the variable is set passes by default, fails in release with exit 1, and the default pass is still reused.
  - `test_invalid_release_setting_runs_nothing`: `0`, `true`, ` 1` give exit 2, no execution and no record.
- A4. Runner mutation controls in `tests/check_runner/check.py`, both killed by `test_inputs.Reuse.test_release_setting_is_part_of_the_key`:
  - M13: `RELEASE` added to the tuple of names that `task_inputs` leaves out of the key.
  - M14: `self.base_env[RELEASE] = release` replaced by `pass`.
- A5. Release equals today. With a throwaway script in `$TMPDIR`:
  - For each Python file in the task table, read the mode constant or loop tuple at the base (`git show da6baf6:FILE`, `ast.literal_eval`) and compare it with the imported value under `ODIN_CHECK_RELEASE=1`. Under default it must equal the first entry alone.
  - Compare the release column of `--list` with the `odin` commands of `git show da6baf6:mise.toml`: same package, mode and count.
  - Save both tables in the notes directory. Any difference that this design does not name is a failure.
- A6. Real runs, at most 2 at a time:
  - The gate tasks: `verify:packages`, `verify:popup`, `verify:check-runner`, `test:ime`, `verify:check-modes`.
  - Release switch: `mise run test:shapes`, then `ODIN_CHECK_RELEASE=1 mise run test:shapes`. This is the only optimized build. The log shows one test run, then two.
  - `ODIN_CHECK_RELEASE=yes mise run test:shapes` and `ODIN_CHECK_RELEASE=yes mise run check -- test:shapes` both fail; the second starts no task.
  - Default runs of the scripts with changed logic: `test:images`, `verify:pixel-buffer`, `verify:copy-stalls`, `verify:pass-lifetime`, `verify:text-emphasis`, `test:scene-paint`, `test:layout`, `verify:window-text`.
  - `python3 -B pixel_buffer/pass/check.py` without the variable: exit 1 and a message that names it.

Report every run that did not finish as not run. The release form of the changed scripts is proven by A5 and by reading only, because optimized builds are not allowed here. Say so in the handoff.

## Implementation steps

1. Copy the helper. Run `cmp` against the Bukko file.
2. Change the runner, `support.py`, the three tests and M13 and M14. Run `verify:check-runner`.
3. `mise.toml`, line by line:
   - `:43` to `"extra=$(python3 -B scripts/check_modes.py extra) || exit 2; for mode in $extra; do MTL_DEBUG_LAYER=1 odin test gpu -vet -o:$mode -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/gpu-$mode; done",`
   - `:55` and `:409` the same way, with outputs `.raven/shapes-$mode` and `.raven/picking-$mode`.
   - `:452` to `"binary=$(python3 -B scripts/check_modes.py binary) || exit 2; odin test metal -vet -o:$binary -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/triangle-metal-$binary",`. No other default command runs these tests with that define.
   - `:455-456` to one `extra` entry: `do odin build tests/triangle_consumer -vet -o:$mode -out:.raven/triangle-consumer-$mode; .raven/triangle-consumer-$mode; done`.
   - Descriptions of `verify:popup`, `verify:draw-helpers`, `verify:motion`: `checked and speed tests` to `tests`. `verify:unattended-status-item`: drop `debug and speed, `. `verify:pass-lifetime`: drop `in both Odin builds`.
   - Add `test:release` and `verify:check-modes`, and add `verify:check-modes` to `[tasks.test] depends`.
4. Replace the mode constant or loop in every script of the task table and the list below it. In `text_field/check.py` and `tests/ime_multiline/check.py` touch only the import and the mode selection; another slice edits them.
5. Make the changes of "Scripts that need more than a new mode list".
6. In each changed file search for `== 2`, `[1]`, `["speed"]`, `both`, `debug and speed` and `MODES[`, and fix what assumes two results. Correct docstrings that promise both builds: "each selected mode".
7. Add `tests/check_modes/check.py` and `test_check.py`. Fill `ALLOWED`.
8. `AGENTS.md`, after the `mise run check` line:

   ```
   Checks compile with `-o:none`. Only the release check, `mise run test:release` (`ODIN_CHECK_RELEASE=1`), adds `-o:speed`.
   Take the modes from `scripts/check_modes.py`, never from a list in a script; `mise run verify:check-modes` enforces this.
   ```

9. `docs/migration/check-runner.md`: the release command becomes `ODIN_CHECK_RELEASE=1 mise run check -- --all --force` in both places; add the variable to the key description; add to "Adopting" that the variable needs no setting; update the test and control counts.
10. Run A1 to A6. Remove `__pycache__` directories you created. Write the handoff with unrun checks and findings.

## Files

- Add: `scripts/check_modes.py`, `tests/check_modes/check.py`, `tests/check_modes/test_check.py`, this file.
- Change: `mise.toml`, `AGENTS.md`, `docs/migration/check-runner.md`, `scripts/check_runner.py`, `tests/check_runner/{check,support,test_inputs}.py`, and the scripts named above.
- No Odin file, no package boundary and no public API changes.

## Gekko gaps

None. This slice needs no primitive. `scripts/check_modes.py`, most of `tests/check_modes/` and `scripts/check_runner.py` are now copies in several repositories.

## Left open

- Commands without an `-o:` flag (point 2).
- Default runs of the three archived pixel-buffer verifiers (point 3).
- Defects that only appear in an optimized build are now found at release. Known example: duplicate ImageIO key globals link at `-o:none` and fail at `-o:speed` (`docs/migration/gekko-image-codec.md:609`).

## Implementation results (2026-12-25)

- `pixel_buffer/{pass,optimization,region}/test_check.py` set the variable through
  `check.check_modes.VARIABLE`, because they start the release-only entry as a process. This was not
  in the plan.
- Default runs passed: `test:shapes`, `test:images`, `verify:pixel-buffer`, `verify:copy-stalls`,
  `verify:pass-lifetime`, `verify:text-emphasis`, `test:layout`, `verify:window-text`,
  `verify:check-runner`, `verify:check-modes`. `test:shapes` also passed with the variable set.
- Open: the default run of `test:scene-paint` failed. Its `background-smoke-contract` step exceeded
  its 600 s limit on the loaded machine (the same 79 tests passed alone in 759 s). The smoke and
  benchmark part was then run directly and passed; the mutation controls of that gate did not run.
- Open, also at the base commit: two tests in `pixel_buffer/pass/test_stages.py` fail.
- Not run: the release form of every changed script, except `test:shapes`.

## Fault controls

The controls slice extends the mode check with opt-in fault controls, source anchor
validation, shared machine slots, and a task time budget. See the
[controls design](controls-gekko.md) and [runner usage](check-runner.md).
