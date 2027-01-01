# Gekko

Build for macOS AppKit and Metal only with Odin dev-2026-12.
Read the pinned Raven sources under vendor/raven in this checkout.
Build the pinned CLI at `bin/raven` with `mise run build:raven`.
Keep generated binaries and traces in the directory printed by `bin/raven home`.
Run the suite with `mise run check` (docs/migration/check-runner.md); `mise run test` reuses nothing.
See "When to verify" for when to run it.
Checks compile with `-o:none`. Only the release check, `mise run test:release` (`ODIN_CHECK_RELEASE=1`), adds `-o:speed`.
Take the modes from `scripts/check_modes.py`, never from a list in a script; `mise run verify:check-modes` enforces this.
The coordinator independently runs any commands unavailable to workers.
If shell access is limited, use Read, Write, Edit, Glob and Grep to complete
the source, models and tests. Report unchecked commands in the handoff.
Never skip implementation because a tool version probe is unavailable.

Use the [odin-coding skill](.agents/skills/odin-coding/SKILL.md) for Odin changes. Threads, `defer` cleanup, allocations and foreign callbacks follow the memory
safety rules of the odin-coding skill, with details in `.agents/odin-safety/GUIDE.md`.
Run `mise run verify:safety` after changing Odin code.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## When to verify

Check the idea early and the whole project once. Do not run the complete
`mise run check` after every change.

1. **Design.** For a new or changed state machine, write the Quint model and its
   invariant, simulate it, then model check it. For a verified algorithm, write
   the Lean theorem to be proved. Do this before writing the Odin code: a wrong
   model costs minutes here and a rewrite later.
2. **While coding.** Run `odin check` on the changed package, its own tests, and
   the safety or package checks of this file that apply.
3. **When a part is finished.** Run only the models and proofs of that part, and
   replay its traces against the real Odin code.
4. **Final version, before a merge or release.** Run the complete `mise run check`
   once. Repeat it if anything it checks changes afterwards; a change to prose
   alone needs no repeat.

An intermediate review runs the checks of the change, not the complete test. Name
the checks left for stage 4 in the report. If a change reaches shared code, also
run the tests of the packages that import it.

Use models and proofs where they pay off: several states, concurrency, recovery
after a crash, and calculations that must be exact. Plain commands, formatting
and configuration need ordinary tests only.

## Time budget

A slow check is a defect of the check. On an otherwise idle machine the complete
test takes at most 30 minutes, at most 10 when nothing changed, and one task at
most 5. When a check exceeds this, measure what its time is spent on and remove
work before running more of it in parallel. State the cause in the report.

- After a failure repeat only the checks that failed or whose inputs changed. A
  script or agent workflow that retries follows the same rule.
- Every model and proof runs through one `raven verify`, never one after another
  in a list of commands, and never again in a second task.
- Compile a package once for each set of compile-time flags and select its tests
  at run time.
- Injected faults (fault controls) prove that a check can fail. Ordinary runs leave them out and only check that the text they replace still exists.
  Run a task with `ODIN_CHECK_CONTROLS=1` when you changed that check, its model or the lines its controls replace.
  Run `mise run test:controls` before a release. `mise run test:release` includes them. Never delete a control to save time.
  A new control goes through `scripts/fault_controls.py`. Tests that refuse bad input are ordinary tests and always run.
- Parallel work inside a check goes through `check_runner.parallel`, never through its own worker count.
- `mise run check` fails when a task takes over 5 minutes without a `slow_reason` in `check-runner.toml`.
- Count whole test runs, builds and agents of all checkouts together when choosing
  how many run at once. A large Odin build uses every core and several gigabytes.
- One whole test of a repository at a time on a machine. An agent never starts one
  to prove its own change, and it leaves no process behind.
- Before the whole test look for fault controls whose text the change removed. This
  takes seconds, and the whole test would find them an hour later.
- Take the number and names of tests from the source. Never write a fixed count
  that every new test has to change.
- Run the complete test of a joined branch before the next branch is joined.
- A whole test reports failures while it runs. Do not call a running test clean
  because its log shows none yet.
- The commit message of a repair has lines `Problem:`, `Cause:`, `Fix:` and
  `Checked:`, with numbers before and after and with what was not checked.

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Keep Raven traces and verification binaries under Raven's output directory.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks as foreground children without
opening a terminal window or creating a `.command` launcher.

## Formal verification

- While coding, run `odin check` and the tests of the changed package.
- For a finished part, run its models and proofs with `bin/raven verify PATH`.
- In review, read the logs and repeat checks that are missing, failed or outdated.
- Reuse a pass with the same inputs, options and Raven commit.
- Run the complete suite once before merge. It includes `mise run verify:formal`.
- For a rule that must hold, use `raven quint verify SPEC --invariant NAME`.
  For one that must be violated, use `raven quint refute SPEC NAME`.
  Limit searches to three minutes each and two at a time. A missing verdict fails the check.

Remove old output links with `bin/raven builds unlink`.
