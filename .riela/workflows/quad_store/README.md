# Gekko quad store

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Run `sh .riela/workflows/quad_store/prepare.sh` with a sibling Emaki checkout. Run `python3 -B .riela/workflows/quad_store/routes.py` before starting the quad_store workflow. Only the coordinator edits the consumers.
