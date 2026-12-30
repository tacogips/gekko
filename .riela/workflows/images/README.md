# Shared image painter

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Run in Gekko with the sibling Emaki clone available for the reference
reader, cache and GPU tests. No application sources are linked into Gekko.

```sh
mise run build:raven
sh .riela/workflows/images/prepare.sh
python3 -B .riela/workflows/images/routes.py
python3 -B ../emaki/scripts/riela_terra.py images
```

Astra designs. Neon reviews the design and the final implementation.
The implementation and test steps use Muse Ember 1.1. Check the latest
command output in `"$(bin/raven home)/images-check.log"` and the final approval.
