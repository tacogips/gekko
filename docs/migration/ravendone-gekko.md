# Finish the Raven move: raven commands only, no `.raven` link

Base commit `1e56839`, pinned Raven `d097364`. Binding practice: `vendor/raven/README.md`, sections
"Verify a project", "Check a Quint model", "Move an existing project to Rust and Veil" and steps 1 to 6 of
"Update a project with a coding agent"; `vendor/raven/docs/migration/raven-native.md` section 10 (patterns
P1 to P12) and `raven-direct-output.md` section 11.

The branch was later merged with the main line (`6cf98e7`, its own Veil update) and pins Raven `5421cda`. Section 16
says which side holds where both had changed the same thing.

"Output directory" below means what `raven home` prints. `$out` is that path in shell text.

## 1. Verified current gap

| Where | What is wrong |
| --- | --- |
| `mise.toml:31-36` | `build:raven` depends on `builds:prepare`, names the deleted inputs `cli/run_dir.py` and `cli/build_paths.py`, writes `.raven/raven`, omits most sources of the binary from its inputs and has no `-o:none` |
| `mise.toml:480-484` | `builds:prepare` and `builds:migrate` run the deleted `vendor/raven/cli/build_paths.py` |
| fresh clone | `mise run build:raven` ends with "can't open file ... vendor/raven/cli/build_paths.py". No documented command works |
| `pixel_buffer/raven_paths.py:7-11` | imports `active_home` from the deleted `build_paths` |
| `pixel_buffer/pass/check.py:189`, `pixel_buffer/pass/lifetime/verify.py:192` | run the deleted `lean-odin/audit_axioms.py defs` |
| `.riela/workflows/caret-boundaries/verify.py:24`, `test_verify.py:291` | name `lean-odin/audit_axioms.py` as a tool |
| `.agents/skills/odin-package-design/scripts/deps.py:42-70` | looks for `cli/build_paths.py` and `.raven` |
| `tests/build_once/test_build_once.py:103` | builds its fake project with `run_dir.py` and `build_paths.py` |
| `scripts/raven_workflow.py:19-31` and seven `samefile('.raven')` files | refuse to run when the link is absent |
| about 55 scripts with `dir=".raven"`, 58 with `.raven/raven` | need the link |
| `atlas/check.py:678`, `layout/check.py:747,770`, `quad_store/check.py:728`, `surface/check.py:439`, `projected/controls.py:195`, `window/backdrop/controls.py:484` | `ITF directory (\S+)` cuts a path at the first space |
| 20 files with `/bin{os.pathsep}` | put Lean's whole `bin` on PATH, so native builds use Lean's linker |
| `scripts/check_runner.py:261, 922-930, 958, 995-997, 1358` | infer producers from `.raven/NAME` and log below `.raven` |
| `scene_paint/c2_support_test.odin:261` | Odin test code writes below `.raven` when no directory is given |
| `mise.toml:46-536` | 24 formal calls in single tasks; no task covers all formal files |

`git grep -lF .raven -- ':!vendor'` names 508 files: 333 `md`, 129 `py`, 21 `odin`, 10 `lean`, 10 `sh`, 2 `toml`,
2 `qnt`, 1 `.gitignore`.

Tried in a private clone without a link: Raven built to `bin/raven` with `-o:none` works, creates no `.raven`,
and prints the output directory. `raven veil install --check` says ready.

## 2. User journey

1. `git submodule update --init --recursive`, `mise install`, `mise run test:metal`. The task builds `bin/raven`.
   `mise exec -- raven home` prints where the output is; `"$(bin/raven home)/metal-demo"` opens the demo.
2. While coding: `odin check`, the tests of the package, then `raven verify ui` for its models and proofs.
3. `mise run verify:formal` runs every model, proof, binding and replay. `raven verify --list` shows what that is.
4. `mise run check` or `mise run test` runs the suite, which contains `verify:formal`.
5. Somebody with an old checkout runs `bin/raven builds unlink` once. The two links go, the output stays.

## 3. Invariants

- I1 No tracked file writes to or reads from `.raven/`, and no file calls a helper that Raven deleted.
- I2 No task creates `.raven` or `_apalache-out`.
- I3 One rule yields the directory: `bin/raven home --create`. Python asks for it in one module.
- I4 An inherited `RAVEN_OUTPUT_DIR` never selects the directory. Raven writes that variable and does not read it;
  a nested run of a consumer would otherwise send Gekko's output into the consumer's directory.
- I5 Two outputs with different names before have different names after. Names do not change, only their parent.
- I6 Every tracked `.qnt` and `.lean` file is a part of `raven verify`; `unresolved` is 0.
- I7 No mutation control, directed trace, native test or exported oracle is lost.
- I8 A check moved from TLC to Veil covers the same or more states with the same invariant.
- I9 No product behaviour changes. No optimized build is added.
- I10 A consumer with Gekko as a submodule and its own `.raven` keeps working.

## 4. Package boundaries and public API

No Odin package and no public Odin declaration changes. Production packages keep their imports. The only Odin
code that changes behaviour is test support: three replay programs (section 6) and one fallback path.

New module `scripts/raven_output.py`, standard library only:

```python
ROOT: Path                      # the checkout, from __file__, resolved
RAVEN: Path                     # ROOT / "bin/raven"

def home() -> Path: ...
    # `RAVEN home --create --project ROOT`, cwd ROOT, RAVEN_OUTPUT_DIR and RAVEN_RUN_DIR removed from
    # the child's environment. Exactly one line, absolute, an existing directory; returned resolved.
    # Cached for the process. Otherwise RuntimeError with Raven's message or
    # "run `mise run build:raven` first" when RAVEN is missing.

def fresh(prefix: str) -> Path: ...
    # tempfile.mkdtemp(prefix=prefix, dir=home()), as Path

def within(path) -> Path: ...
    # Checkout-relative when below ROOT, absolute when below home(), else ValueError

if __name__ == "__main__":      # no arguments: print home(); anything else: usage, exit 2
```

`scripts/raven_workflow.active_home()` and `pixel_buffer/raven_paths.active_home(project)` stay as names, because
their tests patch them. The first returns `raven_output.home()`. The second keeps its parameter: it runs the same
command with `--project project`, through a helper `_home(project)` in `raven_output` that `home()` also uses.

Lean is selected in one place too: `scripts/check_tools.py`, `use_pinned_lean(repo, env)`, from the main line. It puts
only `lean` and `lake` of the pinned version on PATH, takes Lean's own `bin` out of an inherited PATH, sets
`RAVEN_TOOL_LEAN`, and raises when the version or the links are wrong.

`check-runner.toml` gets one new top-level key, `tools = ["bin"]`: directories, relative to the checkout, that a
task may read when one of its producers runs before it. `tools` defaults to `[]`.

## 5. Ownership and failure paths

| State | Result |
| --- | --- |
| `bin/raven` missing | task: its dependency `build:raven` builds it. Script called alone: one line that names the command, exit not 0 |
| Raven's build fails | `build_once.py` leaves the old binary in place and exits not 0, as now |
| `raven home` fails or prints something else | `RuntimeError`; nothing is written into the checkout as a fallback |
| old `.raven` link present | Raven resolves it to the same directory; everything passes; `raven builds unlink` removes it |
| `.raven` is a real directory with files | `raven builds unlink` refuses; the owner runs `mise run builds:migrate` first |
| Path with spaces | all shell uses are quoted; the parsers accept spaces |
| two checks at once | each driver keeps its own `mkdtemp` prefix; fixed names stay per task |
| `raven verify` exit 1 | a violated model or failed proof: the task fails and names the log |
| `raven verify` exit 3 or an unresolved file | no verdict: the task fails too |

Ownership: `bin/` belongs to `build:raven` alone. Each driver owns the directory it made. Nothing deletes the
output directory. Only `raven builds unlink` removes links.

Threads and memory: no new threads, callbacks or allocations in Odin. The changed fallback in
`c2_evidence_dir` keeps its process-lifetime allocator.

## 6. `raven.json`

The initial manifest discovered 193 parts. The five holding verdicts from instruction 12 add five
`check` parts, for 198 parts with five documented skips and zero unresolved.

The painter keeps its prior budget of 100 samples at 60 steps. The default budget of 1,000 samples took
1,116 seconds for this part alone during gate 3. The directed cases and native replay still run.

```json
{
  "version": 1,
  "models": {
    "ime/multiline.qnt": {"verify": ["safe"]},
    "layout/directed.qnt": {"verify": ["safe"]},
    "pasteboard/pasteboard.qnt": {"verify": ["safe"]},
    "popup/owner.qnt": {"refute": ["noChoice", "noNested", "noKeep", "noPassive"]},
    "scene_paint/painter.qnt": {"samples": 100},
    "tests/accessibility/Press.qnt": {"verify": ["safe"]},
    "tests/check_runner/locks.qnt": {"verify": ["safe", "progress"]},
    "text/sweep/sweep.qnt": {"verify": ["safe"]},
    "ui/scene.qnt": {"verify": ["safe"]},
    "window/capture/lifecycle.qnt": {"verify": ["safe"]},
    "window/fixture/scale.qnt": {"verify": ["safe"]}
  },
  "replays": {
    "atlas/replay": {"models": ["atlas/lifecycle.qnt"], "flags": ["-define:ATLAS_TEST_HOOKS=true"]},
    "ime/multiline_replay": {"models": ["ime/multiline.qnt"]},
    "layout/replay": {"models": ["layout/directed.qnt", "layout/random.qnt"]},
    "pixel_buffer/pass/lifetime/pool_replay": {"models": ["pixel_buffer/pass/lifetime/pool.qnt"]},
    "pixel_buffer/pass/lifetime/replay": {"models": ["pixel_buffer/pass/lifetime/scope.qnt"]},
    "pixel_buffer/replay": {"models": ["pixel_buffer/lifecycle.qnt"]},
    "quad_store/replay": {"models": ["quad_store/lifecycle.qnt"], "flags": ["-define:QUAD_STORE_TEST_HOOKS=true"]},
    "scene_paint/replay": {"models": ["scene_paint/painter.qnt"], "flags": ["-define:SCENE_PAINT_TEST_HOOKS=true"]},
    "surface/replay": {"models": ["surface/producer.qnt"], "flags": ["-define:SURFACE_TEST_HOOKS=true"]},
    "tests/unattended_window/replay": {"models": ["tests/unattended_window/lifecycle.qnt"], "flags": ["-define:WINDOW_UNATTENDED_MODEL=true"]}
  },
  "skip": {
    "accessibility/replay": "It takes a random and a directed trace directory. tests/accessibility/verify_press.sh runs it.",
    "pasteboard/replay": "It compiles only in the staged copy that pasteboard/check.py makes, so that the user's pasteboard is never touched. test:pasteboard replays the traces there."
  }
}
```

The other three `skipped` lines (`tests/consumer_gaps/consumer`, `tests/resident_unattended/replay`,
`tests/resident_window/replay`) are Odin test packages. Their drivers keep running them.

Raven calls a replay as `RUNNER TRACE...`. `tests/dialogs/replay`, `tests/file_sheet/replay` and
`tests/unattended_window/replay` demand the word `itf` first and end with usage, exit 2. The word becomes optional:

```odin
// dialogs and file_sheet
word := os.args[1] if len(os.args) > 1 else ""
named := word == "vectors" || word == "itf"
if len(os.args) < 2 || (named && len(os.args) < 3) {
	fmt.eprintfln("usage: %s vectors CORPUS | [itf] TRACE...", os.args[0])
	os.exit(2)
}
// ...
code := vectors(os.args[2]) if word == "vectors" else itf(os.args[2 if named else 1:])

// unattended_window
named := len(os.args) > 1 && os.args[1] == "itf"
if len(os.args) < (3 if named else 2) {
	fmt.eprintfln("usage: %s [itf] TRACE...", os.args[0])
	os.exit(2)
}
// ...
code := itf(os.args[2 if named else 1:])
```

With this edit all three replays passed in the clone. The drivers' calls with `itf` and `vectors` stay as they are.

The models `two_pool.qnt`, `scoped_pool.qnt` and `scoped_two_pool.qnt` have no `act` variable and no replay
program. `raven verify` simulates them; `verify_dual.py`, `verify_scoped.py` and `verify_scoped_dual.py` keep
driving the production decisions from their traces.

## 7. What Lean and Quint must establish

The change adds no state machine and no arithmetic, so it adds no model and no proof. The existing ones must
keep their verdicts:

| Model, property | Old check | New check | Measured |
| --- | --- | --- | --- |
| `Press.qnt safe` | TLC, `--max-steps 5` | Veil | TLC 33780 states, 0 left on queue; Veil holds, 33780 states |
| `locks.qnt safe`, `progress` | 6 simulations, 2000 samples each | Veil | holds, 157 states each |
| `locks.qnt progressControl` | simulation must violate | `raven quint refute ... --step stepBuilderWaitsForSlot` | violated, 7 states |
| `popup/owner.qnt` 4 witnesses | driver simulations | `raven quint refute` | all violated (21, 32, 26, 28 states) |
| `ui/scene.qnt safe` | TLC, `--max-steps 4` | Veil | TLC 1945 states, 0 left; Veil holds, 1945 states |
| `window/capture/lifecycle.qnt safe` | TLC, `--max-steps 10` | Veil | TLC 3832 states, 0 left; Veil holds, 3832 states |
| `window/backdrop/appearance.qnt safe` | TLC on an adapted copy in `tests/backdrop_model.py` | unchanged | 1339 states, 0 left; Veil: exit 3, translation refused |

The scene and capture searches first reached the Veil limit at a load of about 38 on ten cores. With Raven `5421cda` and a
load of about 16 both hold: 134 s and 86 s with the build of the checker, 9 s and 5 s once it exists. The state counts equal
TLC's, so TLC goes for both. Any `violated` is a finding for the notes; the model is
not adjusted.

`projected/lifetime.qnt` reached the Veil limit at the load of 38. `window/retirement/lifetime.qnt` is refused by the
translation (exit 3, "bind the old values with val before the all block"). Both were only simulated before and
stay so.

## 8. The task `verify:formal`

Exact content:

```toml
[tasks."verify:formal"]
description = "Run every proof, model, binding and replay that raven verify finds (raven verify --list names them)"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "bin/raven verify --jobs 2"
```

`"verify:formal"` is the **first** entry in `depends` of `[tasks.test]` and is in `wait_for` of `verify:window-text`,
which needs a quiet checkout. mise starts ready tasks in the order of that list. As the last long task, `verify:formal`
ran alone while the second mise job was idle; as the first one it shares the time with the native checks.
`check-runner.toml` gets `[tasks."verify:formal"]` with `reads = ["."]` and `timeout_minutes = 180`.

`--jobs 2` keeps at most two heavy searches at once. The 198 parts took 38 minutes in a separate run. With a load of 60 to 70
on 10 cores the same parts took 3.7 times as long, which makes about 137 minutes for the task. The 90 minutes that the check
runner gives a task by default are therefore too short for this one. A time limit says nothing about a proof: a run that
reaches it is unfinished, not failed and not passed. No part is dropped to save time.

`builds:prepare` and `builds:migrate` stay as names, because the gate rejects a removed task:

```toml
[tasks."build:raven"]
# The image and its alias links are published under one lock and only when an input changed: overwriting a running image in place gets it killed on macOS.
run = "python3 -B scripts/build_once.py --out bin/raven --install --input 'vendor/raven/cli/*.odin' --input vendor/raven/cli/raven-builds.md --input 'vendor/raven/ir/*.odin' --input 'vendor/raven/ir/args/*.odin' --input 'vendor/raven/ir/cmd/*.odin' --input 'vendor/raven/ir/kernel/*.odin' --input 'vendor/raven/support/*.odin' --input 'vendor/raven/formal/*.odin' --input 'vendor/raven/quint-odin/*.odin' --input vendor/raven/lean-odin/Audit.lean --input vendor/raven/lean-odin/runtime.c --input 'vendor/raven/tests/parity_native/spec/*.odin' -- odin build vendor/raven/cli -o:none -out:{out}"

[tasks."builds:prepare"]
description = "Create and print Raven's output directory for this checkout"
depends = ["build:raven"]
run = "bin/raven home --create"

[tasks."builds:migrate"]
description = "Move an old local .raven tree into Raven's output directory (stop checks first)"
depends = ["build:raven"]
run = "bin/raven builds migrate"

[tasks."verify:triangles"]
depends = ["build:raven"]
run = "bin/raven verify ui/TriangleSchedule.lean"

[tasks."verify:scene"]
description = "Explore the finite focus, capture and hit testing model with Veil"
depends = ["build:raven"]
run = "bin/raven verify ui/scene.qnt"
```

The inputs are those of `build:raven` in `vendor/raven/mise.toml:148`. The list P9 in `raven-native.md:639-641` is older and
lacks `formal/*.odin`, which `cli` imports. `build_once.py` hashes only declared inputs, so without that pattern a changed
`formal` would keep a stale binary. The current pin also imports `reuse` and `reuse/rule`; both enter the build fingerprint.

and in `[env]`: `_.path = ["./bin"]`. If `mise.toml` has no `[env]` table, add it.

### Formal lines that leave `mise.toml`

Each is covered by the named line of `raven verify --list`. The removed
simulations use `safe`, 100 traces, 60 steps and seed 12345. `raven verify` uses the same by default
(`vendor/raven/formal/discover.odin:147-150`) and simulates 1000 samples, of which it replays 100.

| Task (lines today) | Removed calls | Covering part |
| --- | --- | --- |
| `test:metal` (46, 47) | prove `metal/Geometry.lean`, `metal/Batch.lean` | `proof` of the same file |
| `test:shapes` (54) | prove `shapes/Span.lean` | `proof` |
| `test:ui` (220-223) | check and test `ui/scene.qnt` with `ui/replay`; prove `ui/Geometry.lean`, `ui/Areas.lean` | `model`, `replay`, `proof` |
| `test:bridge` (237) | prove `bridge/Bridge.lean` | `proof` |
| `test:text` (254-259) | prove `text/{Index,Composite,Placement,Prepared,Interleave,Styled}.lean` | `proof` |
| `test:ime` (270, 271, 274) | prove `ime/Range.lean`; check and test `ime/composition.qnt` with `ime/replay` | `proof`, `model`, `replay` |
| `test:window` (286-288, 290) | prove `window/{Coordinates,Quiesce}.lean`; check and test `window/lifecycle.qnt` with `window/replay` | `proof`, `model`, `replay` |
| `test:paths` (349) | prove `paths/Geometry.lean` | `proof` |
| `verify:picking` (497) | prove `paths/Picking.lean` | `proof` |

That is 23 calls; line 536 becomes the delegate above. `ime/replay` with the checked-in trace and every other line,
such as `window_replay --negative` and calls with other seeds, stays.

## 9. Files that change

By hand:

- `mise.toml`, `check-runner.toml`, `.gitignore` (drop `.raven` and `/_apalache-out`, add `/bin/`), `raven.json` (new)
- `scripts/raven_output.py` (new), `tests/raven_output/check.py` and `tests/raven_output/test_output.py` (new)
- `scripts/raven_workflow.py`, `scripts/check_runner.py`, `scripts/test_media_gate.py`, `pixel_buffer/raven_paths.py`,
  `pixel_buffer/pass/stalls/check.py`, `pixel_buffer/pass/check.py`, `pixel_buffer/pass/lifetime/verify.py`
- `tests/{dialogs,file_sheet,unattended_window}/replay/main.odin`, `scene_paint/c2_support_test.odin`
- `tests/accessibility/verify_press.sh`, `tests/window_capture/check.py`, `tests/check_runner/{check,test_inputs,test_store}.py`,
  `tests/build_once/test_build_once.py`
- `.riela/workflows/caret-boundaries/{verify,test_verify}.py`, `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py}`
- README.md, AGENTS.md, ODIN-PACKAGES.md if it names a changed command, `docs/migration/check-runner.md`

By rule, found by search. Do not work from a list of files:

| Rule | Search | Replacement |
| --- | --- | --- |
| R1 | `git grep -nF '.raven/raven'` in `*.py *.sh *.toml` | `bin/raven` where the working directory is the checkout, else `raven_output.RAVEN` |
| R2 | `git grep -nE "dir=.*\.raven|Path\(.\.raven.\)|/ .\.raven"` in `*.py` | `raven_output.fresh(prefix)` with the same prefix, or `raven_output.home() / NAME`. The `mkdir` of `.raven` goes |
| R3 | `-out:.raven/NAME` in `*.py *.toml *.sh` | the same `NAME` below the output directory, quoted in shell |
| R4 | `git grep -nF 'ITF directory (\S+)'` | `ITF directory (.+) \(seed` with the seed that the old expression had, or `\d+` |
| R5 | `git grep -nE '/bin\{os.pathsep\}|lean_path\('` | `check_tools.use_pinned_lean(REPO, env)`. A use of `.../bin/lean` as `RAVEN_TOOL_LEAN` stays |
| R6 | `git grep -nF "samefile('.raven')"` | delete the comparison; keep the checks that the path is absolute and a directory |
| R7 | `rel_to_repo` helpers | `raven_output.within` |
| R8 | `git grep -nF .raven` in `*.odin *.lean *.qnt` comments | `bin/raven` for the command; "the directory of `raven home`" or `"$(bin/raven home)/NAME"` for output |
| R9 | `git grep -nF .raven -- .riela .agents` in `*.md *.json` | as R8. Logs a prompt asks for go to `"$(bin/raven home)/NAME"` |
| R10 | `mkdir -p .raven` and archives in `*/prepare.sh`, `bench/quads/compare.sh` | `out=$(bin/raven home --create)` once at the top, then `"$out/NAME"` |

`mise.toml` keeps its arrays, since `scripts/check_modes.py` and its tests read them. An entry that uses an output starts with
`out=$(bin/raven home --create) || exit 1; ` and then uses `"$out/NAME"`. Entries run in separate shells, so each needs its own.
The status is 1, as in `vendor/raven/README.md:47`. `exit 2` stays reserved for the calls of `check_modes.py`:
`tests/check_modes/test_check.py:132` removes the first ` || exit 2` of `test:metal` and expects rule R4 to fail, so an
earlier guard with the same text would take the mutation and the test would fail. That test does not change.
In the three tasks with `shell = ".raven/raven builds run -- sh -e -c"` only the program name changes.

Unchanged: history. That is `docs/migration/gekko-*.md`, `docs/odin-followup-*` and the design, review, implementation
and test notes next to packages. They record what was run then.

Docstrings, comments and messages of `*.py`, `*.sh` and `*.toml` follow R8 as well.

When a constant or function goes, search the whole repository for `module.NAME` in the same step: tests load the drivers
as modules, and neither `py_compile` nor the type check sees a missing attribute.

`use_pinned_lean()` does not hide the system's `clang` behind Lean's. A build whose working directory is a staged copy with its
own `mise.toml` may therefore reach `clang` through a mise shim, which refuses an untrusted file. Such a build gets the
stage in `MISE_TRUSTED_CONFIG_PATHS`, as `control_lean` in `tests/resident_window/check.py` does.

A name in an exclusion set (`ignore_patterns`, `SKIP`, `STAGE_SKIP`, the set in `raven_workflow.snapshot`) or
closure guard stays to protect a copy from following an old link. Tests retain the legacy alias fixtures and
absence assertions. The search also permits the old-link migration task description and the Raven submodule section name.

No tracked file is deleted, because the gate rejects that. The tracked link `lean-odin` therefore stays, unused: its uses
in `quad_store/check.py:1019`, `scene_paint/check.py:1399` and the caret-boundaries tool list (`verify.py:24`,
`test_verify.py:291`) go. The name stays in the three ignore patterns (`scripts/test_gate_verdicts.py:336`,
`tests/consumer_gaps/check.py:334`, `tests/driver_controls/test_drivers.py:314`), so that copies do not follow the link.

`bin/` is a new top-level directory, and some drivers copy every top-level directory. Add `"bin"` to the excluded names
of the folder lists in `scripts/test_gate_verdicts.py:332` and `tests/driver_controls/test_drivers.py:310`. Their task
`verify:check-modes` has no producer, so the sandbox would kill the copy at `bin/raven`. Drivers that only link `bin`
do not read it and stay.

The repository holds no copy of Raven's tests,
demo or setup script; confirm with `git ls-files | grep -iE 'raven|setup'` and record the output.

## 10. Check runner

- `inferred`: a task uses `NAME` when its text has `$out/NAME`; a dependency writes it when its text has
  `-out:"$out/NAME"`, with or without the quotes. Both patterns stop at a character outside `[\w.$-]`, so
  `gpu-$mode` still pairs with itself.
- `decide`: the message `needs $out/NAME` comes from the same expression.
- `execute`: logs always go to the Odin build directory of the checkout, `check-runner/<run>/`. The runner must
  start before `bin/raven` exists, so it does not ask Raven.
- `sandbox_profile(tree, files, tools=())`: adds one `(subpath ROOT/tool)` to the read rules per entry. The caller
  passes the configured `tools` when the task has a producer, else nothing. Without it the sandbox kills the first
  read of the ignored `bin/raven`.
- Line 261 and line 1358 drop `.raven`. Line 1358 becomes true for every path inside the checkout.
- `producers = ["build:raven"]`. `reads` of `test:layout` goes, because the reference copies are outside the
  checkout. `layout/check.py` compares their digests, so changed copies are still refused when the task runs. That the
  runner does not see them appear is a limit; add it to `docs/migration/check-runner.md`.

## 11. Acceptance tests

`tests/raven_output/check.py` is the new task `verify:raven-output` (depends on `build:raven`, in `[tasks.test]` and in
`wait_for` of `verify:window-text`, `reads = ["."]`). It uses the standard library and takes seconds.

| Test | Expected, and where it comes from |
| --- | --- |
| T1 fresh clone without `bin` and `.raven`: `mise run build:raven`, then `bin/raven home` | exit 0; `git status --short` empty; no `.raven`, no `_apalache-out` |
| T2 `raven verify --list` | Compare the discovered path sets with Git in the clean clone. The 45 models match tracked non-vendor `.qnt` files. The 59 proofs match tracked non-vendor `.lean` files that declare a theorem or lemma, and the remaining 19 are definitions. No unresolved line |
| T3 search of executable files for `.raven` | Every matching line in tracked and new Python, shell and TOML files outside vendor counts toward the documented per-file allowances |
| T4 search for `build_paths.py`, `run_dir.py`, `audit_axioms` outside `vendor` and history | none |
| T5 `home()` called with the working directory in a consumer that has its own `.raven`, and with `RAVEN_OUTPUT_DIR` set to that directory | Gekko's directory, equal to `bin/raven home` run in the checkout; the consumer's directory is unchanged |
| T6 `tests/check_runner/test_check_tools.py` | `lean` and `lake` resolve to the pinned version; native tools never resolve into Lean's `bin`, also when the caller's PATH has it; a wrong version, a missing tool, unfiltered paths and a foreign link are refused |
| T7 `ITF directory /a b/random (seed 42)` through each parser changed by R4 | `/a b/random` |
| T8 the three replay programs with 100 random traces, with and without `itf` | `REPLAY traces=100` both times, because the simulation is asked for 100 |
| T9 `Press.qnt` in Veil | 33780 states, the number TLC counted |
| T10 `test_build_once.py` with `DEST = "bin/raven"` and an input for each pattern of the task | its cases pass; `.raven` never appears in the project |
| T11 check runner tests | a task with a producer reads `bin/raven` in the sandbox; the same task without one is killed |

Mutation controls, each on a private copy and each failing for the named reason:

- M1 put the old directory in a private script as a direct path, a joined path or an interpolated path. T3 names the file and line.
- M2 `home()` returns `RAVEN_OUTPUT_DIR` when set: T5 fails.
- M3 remove `ime/multiline_replay` from a copied `raven.json`: `raven verify --list` reports it unresolved, T2 fails.
- M4 in a copied dialogs replay use `os.args[2:]` always: the call without `itf` reports 99 traces, T8 fails.
- M5 `mise bin-paths` answers with Lean's own `bin`: `use_pinned_lean()` refuses it (T6, `test_rejects_unfiltered_bin_paths`).
- M6 `sandbox_profile` ignores `tools`: T11 fails.
- M7 `locks.qnt` with `--step stepBuilderWaitsForSlot`, property `progressControl`: `refute` exits 0. This stays in
  `tests/check_runner/check.py`.

Existing controls stay. The Python tests of the pixel buffer that build a `.raven` alias keep their number (92 and 24 are
asserted): the case that accepted the alias now expects refusal of the alias path and acceptance of the real one; the
retargeted alias still expects refusal.

## 12. Implementation instructions

1. Read `vendor/raven/README.md` ("Update a project with a coding agent") and the Odin safety skill. Run
   `raven veil install --check` as soon as `bin/raven` exists. It must say ready; otherwise stop and report.
2. Baseline: save `mise tasks ls`, the `depends` of `[tasks.test]` and the output of the searches of section 9 in the
   notes directory.
3. Edit `build:raven`, `builds:prepare`, `builds:migrate`, `[env]` and `.gitignore` as in section 8. Run
   `mise run build:raven` and `bin/raven home`.
4. Add `raven.json`. Edit the three replay programs. `odin check` them. `bin/raven verify --list` must print
   193 parts, 5 skipped, 0 unresolved.
5. Write `scripts/raven_output.py`. Change `raven_workflow.active_home`, `pixel_buffer/raven_paths.py` and
   `pixel_buffer/pass/stalls/check.py` to use it. In `raven_paths.evidence_path` only the real directory is a base.
   Update their tests without changing how many there are.
6. Replace `audit_axioms.py defs PATH` by `bin/raven lean audit-file defs PATH`. The success line is unchanged:
   `definition audit ok: PATH (N declarations, only propext/Classical.choice/Quot.sound)`.
7. Apply R1 to R7 and R10, one rule at a time. After each, run its search again and `python3 -m py_compile` on the changed files. Add
   `scripts` to `sys.path` as the drivers already do for `check_modes`.
8. Convert `mise.toml`: output names, the three `shell` lines, removed formal lines, the two delegates,
   `verify:formal`, `verify:raven-output`. Run `python3 -B tests/check_modes/test_check.py`. No task name and no
   entry of `[tasks.test]` may disappear; compare with step 2.
9. Change `scripts/check_runner.py`, `check-runner.toml` and their tests as in section 10. In
   `tests/check_runner/check.py` replace the six simulations of `safe` and `progress` by nothing, since `raven.json` holds
   the exhaustive check, and run the control through `raven quint refute`.
10. `tests/accessibility/verify_press.sh`: delete the TLC line and its directory; `mise.toml` runs
    `bin/raven verify tests/accessibility/Press.qnt` before it. Keep the 256 random traces, the directed traces and the replay. In
    `tests/window_capture/check.py` delete the `quint-verify` call and the socket that chose its port. Leave
    `tests/backdrop_model.py` on TLC, start Java for that one command (`mise exec java@VERSION --`), and write the reason
    beside the call. `[tools]` in `mise.toml` names no Java.
11. Copy `deps.py` from `vendor/raven/.agents/skills/odin-package-design/scripts/`. In `SKILL.md` keep the section
    "Select a platform implementation" and change only the lines about output. Update caret-boundaries: `TOOLS` is
    `('mise.toml', 'bin/raven', 'vendor/raven/lean-odin/Audit.lean')`. Remove the active uses of `lean-odin`
    named in section 9; keep the link itself and its name in the three ignore patterns. Add `"bin"` to the two folder lists.
12. Run `bin/raven quint verify SPEC --invariant NAME` once for every model that is only simulated, with a limit of
    180 s, at most two at a time and at any machine load: a verdict does not depend on the load. Skip the models that already
    have a result in section 7. Raven's README forbids repeating a search that reached the limit, so `ui/scene.qnt`,
    `window/capture/lifecycle.qnt`, `projected/lifetime.qnt` and `window/retirement/lifetime.qnt` keep their checks.
    `holds`: add `"verify": [NAME]` to the model in `raven.json`. `violated`: a finding for the notes; change neither the model
    nor the manifest. Time limit or refusal: keep the simulation and write the reason in the notes.
13. `c2_evidence_dir`: without `SCENE_PAINT_EVIDENCE` use `scene-paint-evidence.<ns>` below `RAVEN_RUN_DIR`, else below
    `TMPDIR`, else `/tmp`. Keep the allocator.
14. Apply R8 and R9. In README.md and AGENTS.md name `bin/raven`, `raven verify`, `mise run verify:formal` and
    `raven builds unlink`. AGENTS.md also gets these rules:
    - While coding: `odin check` and the tests of the changed package.
    - Part finished: only its models and proofs, `raven verify PATH`.
    - Review: read the logs; repeat only what is missing, failed or outdated.
    - Same inputs, options and Raven commit already passed: reuse the result.
    - Complete suite: once, before the merge.
    - Rule must hold: `raven quint verify SPEC --invariant NAME`. Must be violated: `raven quint refute SPEC NAME`.
      Three minutes per search, two at a time. No verdict is never a pass.
15. Write `tests/raven_output/` with T1 to T8 and M1 to M5. T1 clones the checkout into its private directory and overlays the
    changed files, because the work is not committed.
16. Run `bin/raven builds unlink` once in the checkout. Look at both links first; it must leave the output in place.
17. Run the type check of the slice, `verify:safety`, `verify:check-modes`, `verify:check-runner`,
    `verify:raven-output`, `verify:formal`, then `mise run --jobs 2 test` once. Run commands in the foreground and keep each
    log and exit status.
18. Write the notes: verdict table (section 7 plus step 12), remaining Java (the backdrop model), checks without a verdict,
    runs saved, removed lines with the covering `--list` line, the search output that shows `lean-odin` has no active use, consumer changes
    (section 13) and Raven defects. Rerun the searches of section 9 last.

## 13. Consumers

No consumer calls a changed interface. Emaki runs `vendor/gekko/bench/atlas/prepare.py` with an explicit destination and otherwise reads
sources and fixtures; Bukko reads sources and fixtures, directly or through `vendor/emaki`. `tests/consumer_gaps` checks a consumer with its own Raven. When they take the new pin:

- If `vendor/gekko` holds an old `.raven` or `_apalache-out` link, it now shows as untracked. Run `raven builds unlink`
  there.
- Emaki's `scripts/riela_codex_followup.py` runs `build:raven` in a Gekko checkout and carries the text of
  `build_paths.py`. It must take the path from `bin/raven home` and no longer expect `.raven/raven`.
- Their copies of `check_runner.py` still infer from `.raven/NAME`. They take the new one together with their own move
  to `$out/NAME` and `tools = ["bin"]`, not before.

## 14. Gekko gaps

None: the slice needs no new Metal or window primitive. Duplicated support code, not moved here: the `Harness` class in the
check drivers, and `check_runner.py` in Gekko, Emaki and Bukko.

## 15. Left open on purpose

- The unused tracked link `lean-odin` stays only because the gate rejects deleted tracked files. The owner can remove it
  in a separate commit, together with its name in the three ignore patterns.
- About 20 `check.py` drivers still prove their own Lean file before they export its rows. They read the count and the
  published module from that call, and each task must stand alone. Removing them needs a review per driver.
- `window/backdrop/appearance.qnt` stays on TLC with an adapted copy. Rewriting the model is a separate change.
- The number of layout reference copies the runner can see (section 10).
- Veil search limits and translation diagnostics are recorded per model in the slice notes. Checks with no verdict retain their existing coverage.

## 16. Joining the main line

The main line kept the `.raven` link and brought its own Veil update. The merge kept one side per conflict and thereby lost
parts of both. For each difference this holds:

| Subject | Main line | This branch | Holds |
| --- | --- | --- | --- |
| `scripts/build_once.py` | prepares or migrates the link (`--placement`) | installs into `bin/`, no link | this branch (I2) |
| `verify:quint-models` | a list of `verify` and `refute` calls | parts of `verify:formal` and the lock control in `verify:check-runner` | this branch; the task and every reference to it go |
| choice of Lean | `check_tools.use_pinned_lean` | `raven_output.lean_path`, silent when mise fails | main line, because it refuses instead of falling back |
| sandbox of the check runner | admits an output directory inside an ignored directory of the checkout, forwards `RAVEN_BUILD_ROOT` | admits `tools` | both |
| task without commands in the check runner | completes | raised `UnboundLocalError` | main line |
| engine of the scene and capture models | Veil | TLC | main line |
| Java | started for the backdrop command only | in `[tools]` | main line |
| `verify:check-runner` | also runs `test_check_tools.py` | does not | main line |

Where the two `verify` lists differ, coverage is compared by model, invariant and step action, not by task name:

| `verify:quint-models` | Covered by |
| --- | --- |
| `popup/owner.qnt` `noChoice`, `noKeep`, `noNested`, `noPassive` | `refute popup/owner.qnt` parts |
| `locks.qnt progressControl --step stepBuilderWaitsForSlot` | `model()` in `tests/check_runner/check.py` |
| `locks.qnt` `safe`, `progress`; `safe` of `ime/multiline`, `layout/directed`, `pasteboard/pasteboard`, `text/sweep/sweep`, `window/fixture/scale` | the `check` part of each model |

The names `.raven` and `_apalache-out` in `check_runner.py` only admit an old link to the sandbox. The runner creates neither.
A release check proves everything again: `test:release` sets `RAVEN_VERIFY_FRESH=1` beside `ODIN_CHECK_RELEASE=1`.

## Implementation verification

The figures below are from before the merge.


`mise run --jobs 2 verify:formal` exited 0 in 2,254 seconds. Raven reported 198 passed, five documented skips
and zero failed, blocked or unresolved parts. The clean-clone inventory, headless scene-paint check and
resident-window check also passed. The slice notes record the complete logs and the per-model results of instruction 12.
