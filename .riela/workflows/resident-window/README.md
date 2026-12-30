# Resident window lifecycle

Rejected designs go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design document, then returns to independent design review.

Support a native accessory app that starts with only a status item, opens a rendered window on demand, closes it and keeps receiving menu events, opens again and quits cleanly with or without a visible window. Preserve ordinary blocking window.run semantics. Inspect status_item/example, window session/backend, scene_paint host and the real AppKit ownership rules. Choose the smallest reusable public Odin API. Expose no AppKit or Metal objects. No application commands, preferences, metrics or widgets in Gekko. A single resident window suffices.

Use one main-thread event owner. Avoid nested loops, polling spins and blocking menu callbacks. Specify deferred requests, visibility feedback including native close, duplicate actions, failed open and retry, reentrant callbacks, terminal quit precedence, stale session events, outstanding frames, per-open resources and exactly-once cleanup. Keep the status item live across window lifetimes. Show the caller how to attach a fresh scene painter on reopen. Never depend on frame internals.

Prove the transition invariants in Lean and replay directed and randomized Quint traces with Raven's Rust backend against production logic. Include targeted negative controls with a passing baseline and check the specific failure. Add a finite external consumer using real status_item and window APIs on macOS including rendered frames before and after close, menu updates while closed and clean exit. Require actual native execution, timeouts, ordered milestones, Metal validation and memory checks in debug and speed. No skipped checks or placeholder evidence.

Only edit window/, status_item/ if essential, and tests/resident_window/ for the consumer, proofs, replay, all new documents and check.py. Use #+test for test-only Odin files. Follow AGENTS.md and package boundaries. Use scripts/odin_paths.py and a fresh hashed build directory, keep traces and binaries in Raven home. No git, workflow or vendor edits. On retry read "$(bin/raven home)/resident-window-workflow.log" and review findings. The command node independently runs build:raven, tests/resident_window/check.py via mise exec -- python -B, verify:packages, test:window and test:status-item. Report unexecuted checks accurately.

    python3 -B .riela/workflows/resident-window/routes.py
    riela workflow run resident-window --workflow-definition-dir .riela/workflows --max-steps 60
