# Design: shared check runner, first adopted in Gekko

Slice `gekko-check-runner`, base `f055543`. Status: implemented; see `check-runner.md` for measurements and open items. The implementer also writes
`docs/migration/check-runner.md`, the guide for the other repositories.

The slice adds one Python file, `scripts/check_runner.py` (standard library only, no Gekko names
in it), one config file, `check-runner.toml`, and a new mise task `check`. The same Python file is
later copied unchanged to Emaki, Bukko and Noko.

## 1. Current gap

| Gap | Evidence |
|---|---|
| Nothing decides what a change can affect. Every run repeats all 42 tasks. | `mise.toml:159` `[tasks.test]`; no `sources`, no records |
| The serial suite takes 68 min of task time | `notes/gekko-full2/results.tsv`: scene-paint 429 s, status-item 279, layout 271, resident-window 223, popup 196, pixel-buffer 164, atlas 162, gputest 152 |
| No limit is shared between checkouts | load was 134 on 10 cores when this design started; a 9 s compile (`popup -o:speed`) took 45 s |
| Gates are serial inside | `popup/check.py` `main`, `layout/check.py` `main`, `scene_paint/check.py` `main` call their stages in a row. `text_field/check.py` `gate_lanes` is the existing parallel example |
| The unmodified copy is compiled again for each control, only to select another test | `popup/check.py` `control`: 10 identical baselines, plus one for the missing-row control. Same pattern in `layout`, `atlas`, `quad_store`, `scene_paint` `control` |
| Test selection is a compile flag | `-define:ODIN_TEST_NAMES` in `popup/check.py` `named_test`, `layout/check.py` `run_tests`, `scene_paint/check.py` `run_tests` |
| Ordering for the screen is by hand | `wait_for` at `mise.toml:150` and `:426`; the comment at `:161` |

Time by command kind for one complete run is in
`notes/gekko-check-runner/design-probes/time-by-command.txt`. In Gekko, almost no two tasks
compile the same real package with the same flags. The compile saving here is therefore mostly
the repeated baselines *inside* a gate. The larger savings are task reuse and concurrency. Emaki
and Bukko have more repeats between tasks.

### Facts measured for this design

* The Odin test runner takes `-tests:pkg.a,pkg.b` (`core/testing/runner.odin:374`). **A name that
  does not exist only prints `No test found for the name` and exits 0**, also when other names ran.
  A repeated name runs twice. The helper must check this itself.
* `odin build PKG -build-mode:test` builds the test binary without running it. There is no
  `-build-only` flag.
* `-export-dependencies:json` lists `source_files` and `load_files`, but only after a compile.
* `sandbox-exec` with `(deny file-read* (with send-signal SIGKILL) (subpath ROOT))` kills a process
  that reads, lists or stats an existing path that was not allowed. Startup costs about 20 ms, and
  it can be nested. `verify:popup` passed completely with only its 14 derived files readable
  (`design-probes/popup-profile.sb`, `popup-under-profile.log`). `test:shapes` (Metal) passed its
  debug tests. The native scenarios of `verify:draw-helpers` passed; that gate was later killed by
  an undeclared read in a later stage, which is the intended behaviour.
* A path that does **not exist** gives a normal "not found" and no kill. See the limits in section 9.
* The unified log does not name the file of a killed read.
* `mise run` reads more of the tree than a task does. `mise exec`, `mise where`, `git show` and
  `git submodule status` work with the root directory, `.git`, `.gitmodules`, `mise.toml` and
  `vendor/` readable.
* `ps -axww -E` shows the environment of our own processes, except for system binaries such as
  `/bin/sh`.
* Hashing the whole tree (1531 files, 13 MB) takes 0.4 s.

## 2. User journey

```
mise run check                     # the suite: reuse what is proven, run the rest
mise run check -- verify:popup     # selected tasks and what they need
mise run check -- --affected       # what would run, and which input changed; runs nothing
mise run check -- --force          # ignore recorded passes
mise run check -- --all --force    # release check: suite plus the `extra` tasks, nothing reused
mise run check -- --jobs 3
```

**Why not `mise run test`:** mise runs `depends` before `run`, so a runner inside `[tasks.test]`
would start after the whole suite had already run. The list must stay in `[tasks.test] depends`:
the independent gate reads it there, and the runner takes the suite from it. `mise run test` is
unchanged and remains the plain path without reuse.

Output is one line per event and one whole block per failure:

```
plan: 42 tasks, 3 to run, 39 reused (jobs 3, machine slots 5)
run     verify:popup            popup/owner.odin changed
pass    verify:popup            71 s
reused  test:layout             passed 2026-12-25 13:40 in <checkout>, 212 files
...
ran 3, reused 39, failed 0, blocked 0, stopped 0, timed out 0; 96 s wall, 140 s of task time
log directory: .raven/check-runner/<run>/
```

| Exit | Meaning |
|---|---|
| 0 | every planned task passed or was reused |
| 1 | a task failed, timed out, was blocked, or was `stopped` because its supervisor died |
| 2 | bad arguments, config or task definition; nothing ran |
| 128+n | the runner was stopped by signal n |

## 3. Invariants

* **I1** A task starts at most once per run, and only after each dependency passed or was reused.
* **I2** The machine never has more slot holders than the configured number, across all checkouts
  and repositories that use the runner.
* **I3** A holder that dies, by any means, frees its slot and locks without help.
* **I4** Two holders of the same exclusive resource never overlap. A `machine` holder runs with no
  other slot holder.
* **I5** A pass is reused only if every key item is equal. A missing, unreadable, damaged or
  unfamiliar record means run.
* **I6** Only a complete successful run whose inputs were the same before and after creates a record.
  Failed, stopped, timed out and killed runs create none.
* **I7** A bounded task cannot read an existing, non-ignored repository file outside its key and
  carry on: the read kills the process. Exceptions, always readable: `mise.toml`, `.git`,
  `.gitmodules` (5.4 says when they enter the key).
* **I8** A published binary is complete and never written again. Its digest is checked before use.
* **I9** Exactly the named tests ran, or the helper fails.
* **I10** After any exit, including `kill -9` of the runner or of a supervisor, the task's processes
  are stopped
  (limits in section 9).
* **I11** A copied (mutated) source or a control build never reads or writes the shared store.
* **I12** No check loses an assertion, mode, seed count, model check or mutation control.

## 4. Package boundary and API

`scripts/check_runner.py` holds everything: about 900 lines in the order config, inputs, locks,
store, supervisor, scheduler, helper, command line. It imports no repository module, so it can be
copied. No Odin package changes. The operator marked this slice as maintenance, so no production
Odin change is needed, and none should be invented.

### 4.1 Config `check-runner.toml`

```toml
project = "gekko"                 # name in the shared store
suite = "test"                    # its depends are the suite
extra = ["verify:scene", "verify:resident-unattended",
         "verify:dialogs", "verify:picking", "verify:accessibility"]   # added by --all
producers = ["builds:prepare", "build:raven"]   # leave files that every dependant uses (5.4)
containers = ["tests", "scripts", "docs", "docs/migration", ".agents", ".agents/skills",
              ".riela", ".riela/workflows"]     # naming one of these does not mean its whole tree
timeout_minutes = 90
store_gib = 6

[tasks."verify:copy-stalls"]
exclusive = ["machine"]           # paired timing samples
[tasks."verify:window-text"]
exclusive = ["screen", "checkout"]  # proofs and controls on a quiet checkout; test:text is a dependency
[tasks."verify:packages"]
reads = ["."]                     # scans the whole tree
[tasks."test:layout"]
ignore = ["text", "window"]       # JSON keys that are also directory names
```

Task keys: `exclusive`, `reads`, `ignore`, `after` (order only), `timeout_minutes`, `pass_env`.
Unknown keys, and task names absent from `mise.toml`, are errors (exit 2). `ignore` cannot cause a
false reuse of an existing file, because reading an ignored path kills the task.

Resources: `screen` and any other name are machine-wide locks. `machine` drains all slots.
`checkout` means no other task of this checkout runs at the same time.

Set `screen` on every task that runs a window through `window/backend.odin:671` or `:675`, or puts
an item in the menu bar. Start with `test:window`, `verify:resident-window`, `verify:window-capture`,
`verify:window-retirement`, `verify:window-backdrop`, `verify:draw-helpers` and `smoke:motion` (`verify:motion` shows no window).
Remove one, or leave another out, only after reading its native entry point. `test:triangles` and
`verify:text-emphasis` import no window package.
`test:scene-paint` and `test:status-item` take the lock only around their native runs (4.3).

### 4.2 Task execution

Commands run directly, not through `mise run`: that keeps `mise.toml` out of the inputs of tasks
that do not read it, so a new task does not invalidate every pass.

* Supported: `run` as string or list, `env`, `shell`, `depends`, `wait_for`, `description`,
  `[env] _.path`. `sources` and `outputs` are ignored because the runner has its own rule.
  A planned task with `usage`, `raw_args`, `dir`, a `{{` template or a non-string `depends` or `run`
  entry is an error, not a guess.
* Each entry runs as `sh -c -e ENTRY`, or as the split `shell` plus the entry. The first failure ends
  the task.
* `run` entries of the suite task itself must be `mise run NAME`. NAME becomes a node that starts
  after all suite dependencies, as mise does today.
* `wait_for` is an order edge when both tasks run.
* Environment: built from nothing. `HOME USER LOGNAME LANG LC_* ODIN_BUILD_ROOT MISE_*_DIR` from the
  caller, `TERM=dumb`, the task's `env`, and names in `pass_env`. `PATH` is the install directories
  of the tools in this `mise.toml` (from `mise bin-paths`, filtered by `mise ls --current --json`),
  the directory of `mise`, and the system directories. Anything else is dropped, so it cannot matter.
* `TMPDIR TMP TEMP` point to a private `run.*` directory made as AGENTS.md describes, removed at the
  end. Evidence stays in `.raven`.

### 4.3 Helper for check scripts

A script adds `scripts` to `sys.path` and uses:

```python
class Binary(NamedTuple):
    path: Path      # executable, read-only when shared
    deps: Path      # JSON from -export-dependencies
    log: Path       # full compiler output, also when reused (vet warnings stay visible)
    reused: bool

def odin_binary(package, *, test=False, mode="none", defines=(), flags=(), scratch=None,
                timeout=900) -> Binary
def run_tests(binary, names=None, *, count=None, env=None, timeout=900, expect_fail=False) -> str
def parallel(jobs, width=4) -> list          # jobs: [(label, callable)], results in job order
def exclusive(name)                          # context manager for a machine-wide resource
class CompileError(Exception); class SelectionError(Exception)
```

* `scratch=DIR` builds privately in DIR and never touches the store. It is **required** when the
  real path of `package` is outside the repository's own source tree (every mutation copy), and
  used for builds whose own flags are under test. Otherwise `odin_binary` raises.
* `ODIN_TEST_NAMES` in `defines` raises `ValueError`.
* `run_tests` takes full names, `package.test`, without repeats, and passes `-tests:`. It requires no
  `No test found` line and exactly one `Finished N tests` line with N equal to the number of names
  (or `count` when `names` is None; one of the two is mandatory). Each found name adds one test, so
  this proves that exactly those tests ran. The exit status must match `expect_fail`. It returns the
  output; the scripts keep their own diagnostics checks.
* `parallel` runs the first job line under the slot the task already holds. Further lines need an
  extra slot each, taken without waiting, so a full machine makes it serial and never stuck. All
  started jobs finish; then the first error in job order is raised with the labels of all errors.
* A script started without the runner takes one slot first and prints a line while it waits.

## 5. Ownership and failure paths

### 5.1 Locks

All are `flock` files under `$ODIN_BUILD_ROOT/check-runner/locks`, opened close-on-exec, never
deleted. The kernel frees them when the holder dies.

* `slot.0 .. slot.N-1`. N is the integer in `check-runner/slots`, otherwise `max(2, cores // 2)`.
* `gate` and `quiet`. To take a slot: lock `gate`, take `quiet` shared, release `gate`, then take a
  slot. A `machine` task takes `gate` and keeps it while it waits for `quiet` exclusive. New
  holders stop, running ones drain, and it cannot starve.
* `res.NAME` for named resources, `key.HASH` for one binary, `checkout.HASH` for one run per
  checkout. A second run in the same checkout says so and waits.

Order: `checkout`, `gate`, `quiet`, slot, `res.*`, `key.*`. Nobody waits for an earlier kind while
holding a later one. Extra lines of `parallel` only *try* `gate`, `quiet` and slot. All waits are
polls, so an interrupt always gets through.

The supervisor process of a task inherits the slot and resource descriptors, and the runner keeps its
own copies until it has reaped that supervisor and done any cleanup of 5.2. Locks are released only by
closing descriptors, never with `LOCK_UN`, which would also free the other process's copy. A slot is
therefore free only when the task's processes have been cleaned up, whichever of the two dies first.

### 5.2 Supervisor

The runner starts each task as `python -B check_runner.py _task SPEC` in its own session, with a
pipe from the runner. The supervisor starts the sandboxed command, writes both output streams to
one log file, and ends the task on: child exit, timeout, SIGTERM, or end of file on the pipe, which
means the runner is gone.

To stop a task it sends SIGTERM to the process group, all descendants by parent id, all members of
the session, and all processes whose environment holds this task's random `CHECK_RUN_TOKEN`. After
5 s it sends SIGKILL, and scans again until nothing is left or 10 s pass. A remaining process is
reported by pid. The same scan runs after a normal exit; leftovers are stopped and named in the log.

The supervisor writes its result file with a rename. No result file, or one that cannot be parsed,
means `stopped`, never passed, whatever the supervisor's exit status was. This happens when a
supervisor is killed while the runner lives. The runner then does the scan above itself, by the
recorded process group and session and by the task's token, before it closes the slot and resource
descriptors. The token is therefore different for each task, so that other tasks of the run are not
touched. The task gets no record, its dependants are `blocked`, independent tasks continue, and the run
exits 1.

The runner is a single-threaded loop. SIGINT, SIGTERM, SIGHUP or a lost parent (mise was killed)
start no new tasks, close the pipes, wait for the supervisors, print the summary and exit 128+n.

### 5.3 Order of work

Priority is the recorded time of the task plus the longest recorded chain that depends on it. A task
without a record goes first. `machine` tasks start when no other task of this run is ready or running.
A task whose resource is busy does not hold up the next ready one. Failure of one task blocks only its
dependants. Nothing is retried.

### 5.4 Inputs and the key

The runner derives a file set per task, starting from its command text:

1. A quoted string or shell word that names an existing repository file or directory adds it.
   A directory adds its tree. A string relative to the script's own directory counts too, and so
   does a joined path `ROOT / "a" / "b"`. Names in `containers` do not add a tree alone.
2. A reached Python file adds its own directory (unless a container) and the repository modules it
   imports. A shell script is scanned as a command.
3. An Odin file adds every file directly in each imported package directory, its `foreign import`
   files and its `#load` files. `-collection:NAME=DIR` in the reached text resolves collections.
4. Lean and Quint files add their imports.
5. `reads` adds more; `reads = ["."]` is the whole tree.

The **whole tree** is used when the inputs cannot be bounded: an unknown Odin collection, a `#load`
of something that is not a string literal, a `git` subcommand other than `config --file`, `show`,
`cat-file` or `submodule status` (in a command, a Python file or a shell script), or no working
`sandbox-exec`. The set is a guess that is then
*enforced*: the task runs in a sandbox where only the set is readable (I7). A wrong guess is a failed
task, not a false reuse. If a bounded task fails and its log has `Killed: 9`, `SIGKILL` or exit 137,
the runner adds: "a process was killed; it may have read a file outside the derived inputs, see
`check_runner.py inputs TASK`". It does not retry, because a retry would hide a flaky test.

Sandbox profile: deny as in section 1, then allow the files, `subpath` for directories completely in
the set, the listing of directories whose direct files are all in the set or that hold a reached
Python file, metadata of parents and of subdirectories of listed directories, and always the root
listing, `.git` as a `subpath` (a file in a worktree, a directory in a clone), `.gitmodules`, `mise.toml`,
the links `.raven`, `_apalache-out`, `lean-odin`, and
submodules. Git-ignored files inside allowed directories are denied again, except `__pycache__`.
`design-probes/prof.py` is a working prototype and `scan.py` the matching scanner.

The key is the SHA-256 of a sorted map with these items:

| Item | Content |
|---|---|
| `runner`, `config` | digest of `check_runner.py`; the task's config entry |
| `task` | `run`, `env`, `shell` of the task; the `[tools]` and `[env]` tables |
| `producer:NAME` | key of each config producer it depends on and each inferred producer for this task |
| `file:PATH` | digest and executable bit, or link target |
| `names:DIR` | names in each directory that is listable but not completely in the set |
| `submodule:PATH` | checked-out revision, plus digest of any local change, recursively |
| `env:NAME` | each passed value except `HOME`, user names and the temporary directories |
| `tool:NAME` | version and install path from mise; digest of the `odin` executable |
| `os` | macOS build, SDK version, Xcode path, CPU type |

`mise.toml` and `.gitmodules` as a whole are file items only if a reached script names them; the
sandbox cannot enforce this, because `mise exec` and `git` read them. A task that is on the whole tree
because of a `git` subcommand also gets the items `git:HEAD` and `git:index` (`git ls-files -s`). So does
a bounded task whose reached text uses `show`, `cat-file` or `submodule status`: their output depends on
Git state that no file item covers. Such a task runs again after each commit.

**Producers.** A dependency's reuse does not restore files it left in `.raven`, so some dependencies
must run although their pass is valid. There are two kinds:

* *Config producers* (`producers` in the config) leave files that every dependant uses. They are never
  reused. One runs, once and first, if a task that depends on it will run, or if it was named on the
  command line.
* *Inferred producers* are a relation between two planned tasks, not a property of one task. P is a
  producer **for D** if D depends on P, directly or through others, D's text names a `.raven/NAME`, and
  P writes it with `-out:.raven/NAME`. P must run if such a D is in the plan and will run. In every
  other case P is an ordinary task: its valid pass is reused, and without one it runs. A dependant that
  is not in the plan has no effect.

The plan is decided from the last dependant back to the first dependency: a task runs if it has no valid
pass, if `--force` is given, or if it is a producer for a task that runs. The reason is printed, also by
`--affected`, for example `smoke:metal needs .raven/metal-demo`. A task that is requested, by name or
as a suite member, is always run or reused; it is never left out for lack of a running dependant.

In Gekko the `mise.toml` texts give three such pairs: `smoke:metal`, `smoke:bridge` and `smoke:window`
use files from `test:metal`, `test:bridge` and `test:window` (written at `mise.toml:44`, `:194`, `:243`,
used at `:201`, `:206`, `:288`). None of the smoke tasks is in the suite or in `extra`, so
`mise run check` reuses the three test tasks normally. `mise run check -- smoke:metal` runs `test:metal`
again exactly when `smoke:metal` itself runs. The `producer:NAME` key item follows from the relation
alone, so the key of `smoke:metal` does not depend on whether `test:metal` ran or was reused.

### 5.5 Records

`check-runner/passes/PROJECT/TASK/KEY.json`: one JSON line (schema, task, key, item map, seconds,
time, checkout, log) and a second line with its SHA-256. Written to a temporary file in the same
directory, synced, renamed. A record is used only if the second line matches, schema, task and key
match, and the stored item map hashes to the key.

Before the task starts the runner keeps the items plus size, inode and change time of every file.
After a pass it computes them again. Any difference: the task is reported as passed, "not recorded:
inputs changed", and no record is written.

Passes are shared between checkouts of the same project, because the same change is usually checked
in a slice and again after landing. The line names the checkout. The path of the checkout is not in
the key; the release check covers that (section 9).

`--affected` compares the current items with the newest valid record of each task and prints the first
differing items. This also covers added and deleted files.

### 5.6 Binary store

`check-runner/bin/KEY/` holds `binary`, `deps.json`, `compile.log`, `meta.json`. The key covers:
absolute real package path, test or program, mode, defines and flags in order, the static source set
of 5.4 rule 3 with digests (ordinary and foreign imports through a collection are resolved from the
`-collection:` flags, wherever the directory is), `odin` executable digest, OS items, and `ODIN_ROOT SDKROOT DEVELOPER_DIR
MACOSX_DEPLOYMENT_TARGET`. The absolute path is included because binaries contain source paths, so
checkouts never share binaries.

Lookup: lock `key.HASH` shared, verify `meta.json` and the binary's digest, and **keep the lock until
the process exits**. On a miss or damage: lock exclusive, look again, build in a private directory on
the same volume, check, make read-only, sync, rename into place, release, and look up again. Checks
before publishing: every `source_files` and `load_files` entry of the compiler, inside or outside the
repository, is in the static set or belongs to the Odin installation; no import names an unknown
collection (the compiler does not list foreign libraries); and the static set still has the same digests.
There is no exemption for `vendor` or `.raven`. If any check fails, the binary is returned from a private directory and not published. A compile error raises `CompileError` with the
output and stores nothing.

Cleanup runs after publishing when the store is over `store_gib`: oldest use first, only entries whose
lock can be taken exclusively without waiting, and only directories whose name is a key inside `bin/`.
Abandoned build directories are removed under the same lock.

## 6. Files

Add:

* `scripts/check_runner.py`, `check-runner.toml`
* `tests/check_runner/check.py`, `test_runner.py`, `test_inputs.py`, `test_store.py`
* `tests/check_runner/fixture/` : `alpha.odin`, `alpha_test.odin` (tests `one`, `two`, `three`),
  `dep/dep.odin`, `note.txt` (used with `#load`)
* `tests/check_runner/locks.qnt`
* `docs/migration/check-runner.md`

Change: `mise.toml`, `popup/check.py`, `layout/check.py`, `scene_paint/check.py`,
`status_item/check.py`, `atlas/check.py`, `quad_store/check.py`, `gputest/check.py` (trace lookup
only), and one line in `AGENTS.md` naming `mise run check`.

## 7. Lean and Quint

No Lean: there is no arithmetic worth proving. The lock protocol is worth a small Quint model,
`locks.qnt`, with 2 runs, 2 slots, 3 agents, one named resource, one `machine` agent, one key lock,
and a crash action for every holding state.

* `safe`: slot holders never exceed the slots, a `machine` holder is alone, one holder per resource,
  one builder per key.
* `progress`: while an agent is unfinished and alive, some action other than crash is enabled.
* Control: with `--step stepBuilderWaitsForSlot`, where a builder asks for a slot while it holds the
  key lock, `progress` must be violated.

There is no replay, since the production code is Python. The tests below exercise the real locks.

## 8. Acceptance tests

`tests/check_runner/check.py` runs everything in at most about one minute on a quiet machine, with a
private `ODIN_BUILD_ROOT` under its run directory and all `CHECK_*` variables cleared, so it never
touches the real pool or store. Tests build a small Git repository in the run directory, with its own
`mise.toml`, a stub `mise` that answers `bin-paths` and `ls --current --json`, and tasks that append a
line to a file **outside** the repository. The number of lines is the independent count of runs.

Scheduler
1. Diamond A, B and C, D: each once, and D last. The log order is written by the tasks.
2. `--jobs 2` with 5 sleeping tasks: overlap computed from start and end times they write is 2.
3. Two repositories, slots 2, run at the same time: overlap over both is at most 2 and reaches 2.
4. `kill -9` of a runner that holds the only slot: a second run obtains it. Its task's processes,
   including a child in its own session, are gone.
5. SIGINT during a task: exit 130, status `stopped`, no process, no record.
6. A failing task: exit 1, its dependant `blocked` and never started, an independent task still runs.
7. A task over its timeout: `timed out`, exit 1, no record.
8. Two tasks that write 2000 lines each: each printed block is contiguous.
9. Recorded times 1, 5 and 3 with one job start in the order 5, 3, 1.
10. Two `screen` tasks in two repositories never overlap. A `machine` task overlaps nothing.
11. Bad config key, unknown task and unsupported mise key: exit 2 and no task line.

Reuse (each starts with a recorded pass, and first shows that the unchanged second run adds no line)
12. Exactly the dependants run after changing: an Odin file two imports away, the script, a module it
    imports, a data file, a `-define` in the command, the task's `env`, the version the stub `mise`
    reports, the submodule revision, and an uncommitted edit inside the submodule. Nine separate cases.
13. An edit to an unrelated file or a new unrelated task in `mise.toml` runs nothing.
14. A new file in an imported package and a deleted one both cause a run.
15. Record truncated at half, one byte changed, empty, wrong task, or a leftover temporary file: run.
16. A task that reads a file through a name computed at run time fails. With `reads` it passes, and a
    change to that file then causes a run.
17. A task that changes one of its own inputs passes and is not recorded.
18. `--force` runs all. A recorded pass followed by a failing forced run: see rule below.
19. `--affected` names the changed file, adds no line and writes no record.
20. Producers: P writes `-out:.raven/demo`, D depends on P and runs `.raven/demo`, and P depends on a
    config producer C. Every case starts with recorded passes of P and D:
    a. P requested, D not in the plan, nothing changed: P is reused and adds no line.
    b. P and D requested, nothing changed: neither runs, and C does not run.
    c. P and D requested, only an input of D changed: C, P and D each run once, in that order.
    d. P requested, an input of P changed, D not in the plan: C and P run.
    e. C named on the command line, no dependant in the plan: C runs.

Rule for 18: **a failure deletes the pass record of the same key.** The same inputs both passed and
failed, so the older pass is no longer evidence.

Compile reuse (a stub `odin` that counts calls, except 25)
21. Eight processes ask for the same binary together: one compile, eight equal digests.
22. A builder killed during the compile: the next caller compiles, and nothing half-written is used.
23. A changed byte in a stored binary: it is not used and is built again. Store files are not writable.
24. A mutation copy without `scratch` raises. With `scratch` the store listing is unchanged. The two
    modes, a define and a flag each give a different key.
25. Real Odin and the fixture: names `one,two` give 2 tests; a wrong name, a wrong name beside a right
    one, a repeated name, and a short name all raise; `count=3` passes and `count=4` raises; an edit to
    `note.txt` or `dep.odin` gives a new binary.
26. Cleanup with a tiny limit removes the oldest unlocked entry and keeps one held by a live process.

Supervisor loss (the runner stays alive, unlike in 4)
27. `kill -9` of a task's supervisor while its task sleeps. The task writes its parent id to a file
    outside the repository, and the test checks with `ps` that this process is `check_runner.py _task`
    before it kills it. The runner, which is not signalled, reports the task `stopped` and never
    `passed`, and exits 1. No pass record exists. The dependant is `blocked` and adds no line, and an
    independent task passes. The task's processes, including a child in its own session, are gone, and
    a second run then obtains the only slot and runs the task again.
28. The function that reads a result file returns `stopped` for a missing, empty, half-written and
    non-JSON file, and for JSON without a known status.

Added after review 1
29. Real Odin: an edit to a package imported through a collection under `vendor/`, under `.raven/` and
    outside the repository, and to a foreign library named through a collection, gives a new binary with
    the new behaviour. A source the static set misses (`#load` of a constant name) is never published.
30. A bounded task runs `git show`, `git submodule status` and `git config --file` in an ordinary clone and
    in a worktree layout, while an undeclared read there still kills.
31. A bounded task that runs `git show HEAD:FILE` runs again after a commit that changes only Git state,
    with the command in `mise.toml`, in a Python file and in a shell script. A task without `git` is reused.

Mutation controls: `check.py` copies `check_runner.py`, applies one exact edit and runs one named test,
which must pass on the unchanged copy and fail on the edited one by assertion, not by an import error.

| Control | Edit | Failing test |
|---|---|---|
| M1 | Odin imports are followed one level only | 12, transitive import |
| M2 | submodule item left out | 12, submodule |
| M3 | record digest not compared | 15, one byte changed |
| M4 | result file missing counts as passed | 27 |
| M5 | sandbox allows the whole root | 16 |
| M6 | inputs not compared again after the run | 17 |
| M7 | `No test found` and the count ignored | 25, wrong name beside a right one |
| M8 | key lock not taken | 21 |
| M9 | slot files placed per checkout | 3 |
| M10 | the publish check accepts unhashed sources | 29, unlisted `#load` |
| M11 | `.git` allowed as a literal path only | 30 |
| M12 | Git state left out of the key of bounded tasks | 31 |

## 9. Limits to state in the guide

* A path that a script computes at run time and finds **absent** is not an input. If it appears
  later, the pass may be reused. Paths written as literals are covered.
* `mise.toml`, `.gitmodules` and `.git` are readable by every task. A script that reads them without
  naming them in a literal, or runs `git` through a computed command, is not noticed.
* Files outside the checkout are inputs only as tool versions and the macOS build. Files under
  `.raven` are outputs. A script that needs a kept file there lists it in `reads`
  (`test:layout`: `.raven/layout-reference`).
* The path of the checkout and `HOME` are not in the key.
* If the runner and a supervisor are both killed with `kill -9` before either has cleaned up, nothing is
  left to stop that task's processes, and its slot is free while they run. No pass is recorded.
* A child that starts its own session, loses its parent and is a protected system binary cannot be
  found after a stop.
* A `mise.toml` edit still reruns tasks whose scripts name that file; about a dozen Gekko gates pin it.
* Commands started without the runner or the helper take no slot. The pool limits the machine only as
  the repositories adopt it.

`mise run check -- --all --force` removes every reuse limit above from a release decision.

## 10. Adoption in Gekko

Common to the six gates (popup, layout, scene_paint, status_item, atlas, quad_store):

* `Harness.run` becomes safe for threads: take the command number and append to `commands` under a
  lock. Lists in `coverage` get their items from the job results, in the original order.
* Unit tests build with `odin_binary` and run with `run_tests(count=...)`. Closure checks read
  `Binary.deps`; checks on compiler output read `Binary.log`.
* Controls: **one** unmodified copy per gate and per tree shape, built once with `scratch`. For each
  control: make the mutation copy, assert that its files equal the baseline copy, run the named test
  on the baseline binary, apply the edit, compile the mutant with `scratch`, run the same name. Every
  named baseline run and every diagnostic check stays. `assert_copy_selected` and `assert_staged` stay
  and run on both builds.
* Controls run through `parallel`. The current rule "baseline gates pass before controls" stays.

| Gate | Parallel lines after the tool and hygiene checks |
|---|---|
| popup | Lean, then tests per mode; Quint check, directed, random; three `safe` seeds; four reachability runs; then controls |
| layout | Lean and oracle; builds; Quint; then tests per mode, scene, replay; then controls; then the benchmark **alone** |
| scene_paint | Lean; Quint; builds and probes; `test_background_smoke.py`; then tests per mode; then smoke and benchmark alone inside `exclusive("screen")`; then controls |
| status_item | Lean; Quint seeds; builds per mode; native runs (`check.py:1012-1061`) one at a time inside `exclusive("screen")`; then controls, with `control_second_rep` also inside it |
| atlas, quad_store | Lean; Quint; normal builds; then tests and replay per mode; then controls |

`gputest/check.py:728-731` copies every new `.raven/traces*` directory. With other tasks running it
would copy, or lose, their traces. Use the directory from the line `ITF directory PATH (seed N)` that
`raven quint simulate` prints (`vendor/raven/cli/quint.odin:262`); if there is not exactly one, fail.

### True repeats: evidence and proposals only

| Repeat | Evidence | Proposal |
|---|---|---|
| `verify:window-text` runs all of `test:text` again (about 100 s) | `caret-boundaries/verify.py:67` | depend on `test:text` instead |
| The `prove` and `verify` stages of `check_media.py` both run the same Lean proof and Quint check, for six workflows | `check_media.py:25`; each `verify.py` runs them before `if prove` | the second stage checks the contract stamp only |
| `test_media_gate.py` runs in two suite tasks | `mise.toml:104` and `:168` | keep one |
| Eleven gates run `lean prove` and then `lean olean`, on the same file in popup, layout, scene_paint and status_item | `time-by-command.txt`: layout 57 s and 60 s | first confirm in Raven that `olean` performs the same audit |

The implementer verifies each row and may add rows. None is removed in this slice.

## 11. The mise tasks

```toml
[tasks.check]
description = "Run the suite concurrently, reuse passes whose inputs are unchanged, and report what ran (-- --force, --all, --affected, --jobs N, TASK)"
run = "python -B scripts/check_runner.py run"

[tasks."verify:check-runner"]
description = "Verify the check runner: scheduling, machine-wide slots, reuse, compile store, test selection, lock model and mutation controls"
depends = ["build:raven"]
run = "python -B tests/check_runner/check.py"
```

Append `"verify:check-runner"` to `[tasks.test] depends`. `check.py` runs, and stops at the first
failure: `.raven/raven quint check tests/check_runner/locks.qnt`; `quint run` with invariant `safe` and
with `progress` (seeds 17, 101, 2026; 2000 samples; 40 steps); the control step, which must report a
violation; the three test files in parallel processes; the controls M1 to M12, at most 3 at a time. It
prints `CHECK RUNNER PASS tests=N controls=12` only if N equals the number of `def test_` in the files
and no test was skipped.

## 12. Implementation steps

1. Read `design-probes/scan.py`, `prof.py` and the files named in section 1.
2. Write config loading and the task reader (4.1, 4.2), then tests 6 and 11.
3. Write locks (5.1), supervisor (5.2) and the loop (5.3), then tests 1 to 10, 27
   and 28. Write `locks.qnt`.
4. Write the scanner, items, sandbox profile and records (5.4, 5.5), then tests 12 to 20.
5. Write the store and helper (5.6, 4.3), then tests 21 to 26 and the fixture.
6. Write `tests/check_runner/check.py` with the controls; add both mise tasks. Get
   `mise run verify:check-runner` to pass.
7. Write `check-runner.toml`. For each suite task run `check_runner.py inputs TASK`, then the task
   through the runner with `--jobs 3`. For an undeclared read, add `reads` with a comment that says who
   reads it. Use `reads = ["."]` only for tasks that really scan the tree.
8. Adopt popup first, then layout, scene_paint, atlas, quad_store, status_item. After each one compare
   its manifest with one from the base commit: same coverage counts, seeds and control names. Record
   both. Run `scene_paint/test_check_smoke.py` and `test_background_smoke.py` after touching that gate.
9. Fix the `gputest` trace lookup.
10. Measure, at most 3 workers, and record wall time, task time, compile count and load average (from
    the run's `summary.json`): the serial baseline from `gekko-full2`; cold store; warm store with no
    change; after a comment edit in `popup/owner.odin`; cold and warm for each of the six gates.
11. Run the four gate tasks directly: `test:scene-paint`, `test:layout`, `verify:popup`,
    `verify:check-runner`. Then `mise run check -- --jobs 3 --force` once.
12. Write `docs/migration/check-runner.md`: purpose, commands, config reference, how to adopt (copy the
    file, write the config, run each task once, move slow scripts to the helper), the limits of section
    9, the repeats of section 10, and the measurements. Report every check that did not run.

Expected, not promised: a warm run without changes in under 10 s; a popup-only edit runs
`verify:popup`, tasks that import popup, and whole-tree tasks. With 3 workers a cold run cannot be
shorter than about 23 min of today's 68 without the savings inside the gates.

## 13. Left open

* `resident-window`, `pixel-buffer`, `gputest`, `text-emphasis`, `motion` and the six `check_media`
  workflows get scheduling and reuse, but keep their internal order.
* Reuse of single Lean proofs and Quint runs across tasks.
* Removing the repeats in section 10, and the `mise.toml` pin in the gates.
* Adoption in Emaki, Bukko and Noko. Bukko and Emaki have one task each with `usage` and `raw_args`;
  the runner refuses such a task only when it is planned.

## Gekko gaps

None. This slice needs no graphics or platform API.
