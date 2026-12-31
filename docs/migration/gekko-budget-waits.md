# The time limit judges work on an idle machine (`gekko-budget-waits`)

Base commit `29a6b1c`, 2027-01-01. The slice changes `scripts/check_runner.py`, its tests, one task
description in `mise.toml` and `docs/migration/check-runner.md`. It changes no Odin, Lean, Quint or
vendored file and no limit or `slow_reason`.

## 1. Verified gap

| Fact | Place |
|---|---|
| A task's time is the wall time of its supervisor, waits included | `scripts/check_runner.py:1520`, `:1553`, `:1880` |
| That time goes straight to the limit | `scripts/check_runner.py:1986` |
| An unexplained overrun fails the run whatever the load was | `scripts/check_runner.py:2003`, `:2025-2028` |
| The load is measured but only printed and stored | `scripts/check_runner.py:1741`, `:1989`, `:1995` |
| It is measured after planning, so planning is part of it | `execute` runs after `plan` and `decide`, `scripts/check_runner.py:2091-2095` |
| Waits are printed from one second on, never handed to the runner | `ensure_slot` `:2122-2140`, `exclusive` `:2153-2157` |
| A wait of an extra lane is not reported at all | `parallel`, `scripts/check_runner.py:2188-2195` |

Two complete runs with every check passed ended with exit 1. Their `summary.json` files say:

| Run | Load before | Task above 300 s | Known cause |
|---|---:|---|---|
| `gekko-2bab51b6a360/check-runner/20270101-022543-q2cegvwi` | 37.8 | `smoke:scene-paint`, 357.6 s | its log: `waited 337.3 s for screen`; 20.3 s remain |
| `gekko-2bab51b6a360/check-runner/20270101-014543-b4pbe8q9` | 37.1 | `verify:check-runner`, 308.6 s | load on 10 cores; its lane waits were not recorded |

The brief names two things that look different in this checkout:

- `test:check-runner` already exists (`mise.toml:549`) and is in `[tasks.test]`. It is extended, not added.
- `test:timed` is a task of Emaki. It judges a mise log with its own `scripts/suite_times.py`. The strict
  rule in this file is `check_runner.py times LOG`. Both stay as they are.

## 2. Result for the person who runs the checks

`mise run check` on a busy machine, every check passed, exit 0:

```
pass    smoke:scene-paint            358 s, waited 337 s
above 300 s: verify:check-runner 308.6 s: no written reason; not judged: load 37.1 before the run, idle is at most 5
```

The same overrun after an idle start ends with exit 1 and the old line `above 300 s: NAME N s: no written reason`.
A failed check gives exit 1 in both cases.

## 3. Rules

1. Charged time = duration - length of the union of the recorded waits, cut to the task's own start and end.
   It is never negative. The limit is compared with the charged time; a task exactly at the limit passes.
2. A missing record subtracts nothing. One damaged line makes the whole record count for nothing.
3. The printed time and every existing `seconds` value stay wall time. The process timeout, the stored
   times that order the tasks, and the pass record also keep wall time.
4. The machine was idle if the first of the three load numbers, read when the run began, is at most
   half the number of cores. Equal counts as idle. The load during or after the run decides nothing.
5. An unexplained overrun fails the run only after an idle start, and never with controls or release (as now).
6. The wait record is in the run's log directory. It is not in the task key, the products or the pass record.
7. `times LOG` keeps its strict rule and its output.

## 4. Interface

`scripts/check_runner.py` is taken by Emaki and Bukko through the pin. Bukko's adapter subclasses `Runner`
and overrides `__init__`, `start`, `reap`, `record`, `recheck` and `summary(self, wall, load)`.
No existing name, parameter or JSON field changes. Additions:

| Name | Contract |
|---|---|
| `CHECK_WAIT_LOG` | Path of the record, set by `Runner.start` to `<logs>/<task>.waits`. Member of `RUN_ENV`, so it never enters a key and is not inherited from the caller |
| `recorded_wait(name)` | Context manager of the helper. On leaving it appends one line `[start, end, "name"]`, wall-clock seconds, in one `os.write` with `O_APPEND`. Without the variable it does nothing |
| `read_waits(path)` | List of `[start, end, name]`; `[]` if missing; `None` if damaged |
| `covered(waits, start, end)` | Seconds of `[start, end]` inside at least one `(first, last)` pair |
| `idle_load()`, `idle_start(load)` | Half the cores; whether `load[0]` is at most that |
| `report_slow(config, explained, unexplained, times=None, note="")` | New optional arguments; the old call prints the old text |
| `budget_exit(environ, unexplained, idle=True)` | New optional argument; the old call keeps the strict rule |
| `Runner.load_before` | Load read first in `Runner.__init__`; `execute` passes it to `summary` as `load` |
| `Node.waited`, `Node.waits`, `Node.wait_note` | Union in seconds; union for each name; text beside the printed time |

Names in the record: `machine slot` (`ensure_slot`), `lane slot` (`parallel`), otherwise the resource (`screen`).

`summary.json` additions: `idle_at_start`, `idle_load_limit`; for each task `waited_seconds` and `waits`;
for each entry of `slow_tasks` `waited_seconds`, `charged_seconds` and `judged`. `judged` is true exactly
for an entry that fails the run. `load_before` already exists.

## 5. Ownership and failure paths

- The runner owns the record's path. The processes of the task only append. The runner reads it in `reap`,
  after the supervisor has stopped the task's processes.
- One line holds both times and is written when the wait ends. A process killed while it waits leaves no line,
  so that wait is charged. A line cut short makes the record damaged.
- Start and end use `time.time()`, the clock of the supervisor's duration. The supervisor adds its `started`
  to the result file; if it died, `node.started` is used. A clock set back during a wait gives end < start,
  which is damage.
- If the record cannot be written, the helper prints `check helper: wait not recorded: ...` and the check goes on.
- The sandbox already permits this write, as for the compile log. The profile needs no new read permission.
- Damage is visible: `pass NAME N s, wait record damaged and not used`.

No Odin code, thread or foreign memory is involved, so there is no `// lifetime:` or `// safety:` comment to write.

## 6. Lean and Quint

None. No new state is shared between processes beyond an append-only file, and nothing waits for it. The union is
a sort and one pass. Section 7 compares it with an independent count for every set of up to three waits on a
small grid. The lock model `tests/check_runner/locks.qnt` and the reuse model stay valid: no lock changes.

## 7. Acceptance tests

New file `tests/check_runner/test_budget.py`. The load is injected by a small Python program that replaces
`os.getloadavg` and `os.cpu_count` (10 cores) and then calls `check_runner.main`. Production code gets no switch for it.

| Test | Expectation and where it comes from |
|---|---|
| `test_waiting_task_is_not_charged_and_working_task_is` | Limit 5 s. The test holds the screen lock for 6 s after the task asked for it; another task sleeps 6 s. Both exceed 5 s of wall time, only the sleeper is named; exit 1 |
| `test_overlapping_waits_count_once` | Waits [0,1], [0,1], [0.5,1.5] in 3 s of work: union 1.5, sum 3. 1.5 s remain, above the limit of 1 s; exit 1 |
| `test_damaged_record_subtracts_nothing` | A valid wait over the whole 2 s, then a damaged line: charged 2 s, limit 1 s; exit 1 |
| `test_only_an_idle_start_is_judged` | Before 5.0 and later 40: exit 1. Before 5.1 and later 0: exit 0, with the load in the line and in the JSON |
| `test_busy_start_does_not_hide_a_failed_check` | Load 99 and a task with `exit 3`: exit 1 |
| `test_lane_records_its_wait` | One slot, two jobs of 2 s: the extra lane waits about 2 s and is recorded |
| `test_record_is_no_input_and_no_product` | A sandboxed task writes its record, passes and is reused after the record was deleted; the pass record does not mention it |
| `test_own_slot_is_recorded_once` | Two calls of `ensure_slot`, one line |
| `test_record_forms` | Missing, valid and twelve damaged forms |
| `test_union` | 25 for three hand-written waits, 40 for a wait longer than the task, and a count of unit ticks for all small sets |

Fault controls, added to `REUSE_CONTROLS` in `tests/check_runner/check.py`:

| Control | Old text | New text | Test |
|---|---|---|---|
| W1 waits summed | `max(first, reached), min(last, end)` | `max(first, start), min(last, end)` | `test_overlapping_waits_count_once` |
| W2 waits not subtracted | `n.name: n.seconds - n.waited for n` | `n.name: n.seconds for n` | `test_waiting_task_is_not_charged_and_working_task_is` |
| W3 damaged line skipped | `except (ValueError, TypeError, RecursionError):\n            return None` | the same with `continue` | `test_damaged_record_subtracts_nothing` |
| W4 busy start judged | `return load[0] <= idle_load()` | `return True` | `test_only_an_idle_start_is_judged` |
| W5 later load used | `idle, most = idle_start(load),` | `idle, most = idle_start(os.getloadavg()),` | `test_only_an_idle_start_is_judged` |
| W6 resource wait not recorded | `    with recorded_wait(name):\n` | `    with contextlib.nullcontext():\n` | `test_waiting_task_is_not_charged_and_working_task_is` |
| W7 lane wait not recorded | `with recorded_wait("lane slot"):` | `with contextlib.nullcontext():` | `test_lane_records_its_wait` |

All tests are methods of `test_budget.Budget`. `M17` in `CONTROLS` needs the new text of `budget_exit`
(step 9). It is the only existing anchor that the change breaks.

### Evidence from the prototype

A scratch copy of the runner with this design was tried on 2027-01-01. The checkout was not changed.

- The ten tests of `test_budget.py` pass, each run on its own, four at a time.
- W1 to W7 each fail their test by assertion.
- `test_runner`, `test_reuse`, `test_outside`, `test_inputs` and `test_store` pass unchanged (101 tests; the
  longest file took 134 s beside the others, load up to 27).

Not run: the mise tasks themselves, the Quint refutations and the complete suite.

## 8. The task `test:check-runner`

Only the description changes. The new test file and controls enter through `--part reuse`.

```toml
[tasks."test:check-runner"]
description = "Verify the time limit without waits and on an idle start, and reuse against changes to folders, absence, links, products, environment, tools, Git, outside files and late changes"
depends = ["build:raven"]
run = "python -B tests/check_runner/check.py --part reuse"
```

It stays in the `depends` of `[tasks.test]`, and its entry in `check-runner.toml` stays.

## 9. Implementation steps

The prototype is in the notes directory of this slice: `prototype.diff` (against the base commit) and
`test_budget.py`. The steps below are complete without it.

1. `RUN_ENV`: add `"CHECK_WAIT_LOG"` after `"CHECK_COMPILE_LOG"`.
2. `supervise`: add `"started": start` to the result JSON.
3. `Node.__init__`: add `self.waited, self.waits, self.wait_note = 0.0, {}, ""`.
4. `Runner.__init__`: first statement `self.load_before = os.getloadavg()`. In `execute` use
   `started, load = time.time(), self.load_before`.
5. `Runner.start`: add `"CHECK_WAIT_LOG": str(self.logs / f"{stem}.waits")` to `env.update`.
6. `Runner.reap`: after `project, stem = ...` call
   `self.count_waits(node, self.logs / f"{stem}.waits", result.get("started", node.started))`. Print
   `{node.seconds:.0f} s{node.wait_note}{note}`. New method `count_waits(self, node, path, started)`:
   for `None` from `read_waits` set the damage note and return; otherwise set `waited` with
   `covered` between `started` and `started + node.seconds`, `waits` the same way for each name
   (rounded to 0.1), and `wait_note = f", waited {node.waited:.0f} s"` from one second on.
7. `Runner.summary`: judge `{n.name: n.seconds - n.waited for n in ran}` with `over_limit`; compute
   `idle, most = idle_start(load), idle_load()`; give `report_slow` the wall time and wait of each task and,
   after a busy start, the note `; not judged: load {load[0]:.1f} before the run, idle is at most {most:g}`;
   write the JSON fields of section 4; pass `idle` to `budget_exit`. Keep the line that starts with `ran `.
   In `slow_tasks`, `seconds` is `node.seconds`, not the charged value.
8. After `report_slow` add `idle_load`, `idle_start`, `read_waits` and `covered`:

   ```python
   def covered(waits, start, end):
       """Seconds between start and end inside at least one wait. Overlapping waits count once."""
       total, reached = 0.0, start
       for first, last in sorted(waits):
           first, last = max(first, reached), min(last, end)
           if last > first:
               total, reached = total + last - first, last
       return min(total, max(0.0, end - start))
   ```

   `read_waits` returns `None` for an unreadable file, invalid UTF-8, a non-empty text without a final newline,
   and any line that is not a JSON list of two finite floats and a string with `0 <= start <= end`.
   Catch `(ValueError, TypeError, RecursionError)` around the parsing of a line. Test `type(x) is float`:
   booleans are numbers in Python.
9. `budget_exit`: `if unexplained and idle and not (environ.get(RELEASE) or environ.get(CONTROLS)):`.
   Change both texts of `M17` in `tests/check_runner/check.py` to match.
10. `report_slow`: with `times`, print the wall time and, if it is not zero, `, waited N.N s` beside it. Append `note`
    to `no written reason`, never to a written reason.
11. Helper: add `recorded_wait` before `ensure_slot`. It writes in `finally`, so a wait that ends with an exception is
    recorded, and it catches only `OSError`. Use it
    - in `ensure_slot`, around the existing loop; return first if `_own_slot` is already filled;
    - in `exclusive`, around `Lock(...).wait(...)` only, never around the `yield`;
    - in `parallel`, around the `while not locks` loop of an extra lane.
    Leave the `time.monotonic` calls: `test_helper_reports_wait_after_slots_are_released` counts them.
12. Add `tests/check_runner/test_budget.py` and put it into `REUSE_FILES`. Add W1 to W7 to `REUSE_CONTROLS`.
    Change the description in `mise.toml` (section 8).
13. `docs/migration/check-runner.md`:
    - Commands: exit 1 for an unexplained over-budget task only after an idle start. `times LOG` judges every overrun.
    - Behaviour, the `task_limit_seconds` point: rules 1 to 5 of section 3, the file name, the JSON fields and the
      lane consequence of section 10.
    - Helper: the three waits that are recorded.
    - Verification: `test:check-runner` also covers the time limit.
14. Checks: the type check of the brief; `python3 -B tests/check_runner/test_budget.py`;
    `mise run test:check-runner`; `mise run verify:check-runner`; both again with `ODIN_CHECK_CONTROLS=1`;
    `mise run verify:safety`; `mise run verify:check-modes`. The complete `mise run check` is left for the merge.
    Show the tests failing before the change: the new file against the old runner fails.

The runner's own digest is part of every key, so all recorded passes run once more after this change.

## 10. Consequence to decide, and what stays open

**A lane that waits while its task works is subtracted too.** The brief asks for the waits of slot lanes and their
union, and the design does that. But the first job of `parallel` works on the calling thread while the extra
lanes wait. In the prototype, a task with two jobs of 4 s and one machine slot worked for all its 8.2 s
and was charged 4.1 s. In a complete run the tasks themselves can hold every slot, also after an idle start.
Tasks that use `parallel` can then exceed 300 s of work without a report. A resource wait in one lane beside a
working lane has the same effect.

Neither failure of section 1 needs the lane waits: the first is a screen wait, the second is covered by the idle
rule. To judge such tasks strictly, remove `recorded_wait("lane slot")`, W7 and its test. Until then
`waits` in `summary.json` shows the lane part of each task. This is the owner's choice; the slice follows the brief.

Left open:

- Waits for the lock of a compiled test program (`odin_binary`) and for Raven's own compile and verification slots
  are not recorded. They are charged as work.
- `timeout_minutes` still counts waits.
- A load that rises after an idle start still counts against the tasks. The brief fixes the moment of measurement.
- Emaki's `scripts/suite_times.py` and plain `mise run test` logs know no wait record.

Gekko gaps: none. Code duplicated between Emaki and Bukko: none seen in this slice; Emaki's `suite_times.py` repeats the
reading of mise times (`log_times`) of this file.
