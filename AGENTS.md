# Gekko

Build for macOS AppKit and Metal only with Odin dev-2026-12.
Read the pinned Raven sources under vendor/raven in this checkout.
Build the pinned CLI at `bin/raven` with `mise run build:raven`.
Keep generated binaries and traces in the directory printed by `bin/raven home`.
Run the suite with `mise run check` (docs/migration/check-runner.md); `mise run test` reuses nothing.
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
