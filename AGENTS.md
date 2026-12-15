# Gekko

Build for macOS AppKit and Metal only with Odin dev-2026-12.
Read the pinned Raven sources under vendor/raven in this checkout.
Use the local .raven/raven CLI built by mise run build:raven.
Keep generated binaries and traces under .raven.
The coordinator independently runs any commands unavailable to workers.
If shell access is limited, use Read, Write, Edit, Glob and Grep to complete
the source, models and tests. Report unchecked commands in the handoff.
Never skip implementation because a tool version probe is unavailable.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Temporary files

Use `ODIN_BUILD_ROOT` or `$HOME/.builds/odin/<project>` for Odin intermediates.
For an isolated test home, create a private directory with an absolute
template under that root, e.g. `mktemp -d "$root/tmp/run.XXXXXXXX"` after
`mkdir -p "$root/tmp"`. Resolve the root before changing HOME. Point TMPDIR,
TMP and TEMP into the run directory and clean up only that run on exit.
Never use the home directory itself as a temporary directory prefix.
Keep Raven traces and verification binaries under `.raven`.
