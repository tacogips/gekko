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

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Keep Raven traces and verification binaries under `.raven`.

Coordinator audit: the first batch ADOPT output in layer-batch.iwdfi5n0
used a changed percentile test. It is invalid. Do not accept this run.
design.md lines 473,476,478-479 require per-frame paired deltas, and
unconditional pooled limits. Never replace them with per-round medians,
a majority condition or a host load exception. Keep those only as
diagnostics. Coordinator is restoring the required checks. Optimize
implementation and retest without changing acceptance rules.
