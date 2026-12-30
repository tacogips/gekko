# Atlas sprites

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Run in Gekko with the sibling Emaki clone available for the reference
atlas and GPU tests. No application sources are linked into Gekko.

```sh
mise run build:raven
sh .riela/workflows/atlas/prepare.sh
python3 -B .riela/workflows/atlas/routes.py
python3 -B ../emaki/scripts/riela_terra.py atlas
```

Astra designs. Neon reviews the design and the final implementation.
The implementation and test steps use Muse Ember 1.1. Check the latest
command output in `"$(bin/raven home)/atlas-check.log"` and the final approval.
