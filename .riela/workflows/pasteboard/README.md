# AppKit plain text pasteboard interface for Odin

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Run from this checkout with sibling Emaki and Bukko repositories.
Build Raven first. Astra designs, Neon reviews both gates, Muse Ember 1.1 implements
and tests.

```sh
sh .riela/workflows/pasteboard/prepare.sh
python3 -B .riela/workflows/pasteboard/routes.py
python3 -B ../emaki/scripts/riela_terra.py pasteboard
```
