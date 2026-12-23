# Gekko GPU test support

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Run `sh .riela/workflows/gputest/prepare.sh` with sibling Bukko and Emaki checkouts. Run `python3 -B .riela/workflows/gputest/routes.py` before starting the gputest workflow. Only the coordinator edits the consumers.
