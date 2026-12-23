# Native caret boundaries without shaping

Failed proof gates and rejected design reviews go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design and its proofs, which pass the proof gate and independent design review again.

Use the Odin coding, Odin package design, Raven Lean and Raven Quint skills.
Read text/{line,index}.odin, Index.lean, text tests, and this workflow verify.py.
Work only in text/boundaries/, text/boundaries.odin and text/boundaries_test.odin.
No git writes, network, new dependencies, build file edits, system temp paths,
submodule edits or edits to existing checks. Build under Raven home. Never use
a fixed scratch directory or a checkout-specific path. Leave execution to command
nodes when the sandbox does not support a command.

A sampled Bukko text reader replay spent much of its time enumerating Core Text
caret positions twice. Emaki native_segment_begin uses only the UTF-16 offsets
from Gekko's uniform line before shaping the styled rows separately. Supply a
general public API in package gekko_text for those legal boundaries. No app
policy, no coordinates, no shaping, no font lookup, no GPU dependencies added.
Use the existing validation, scalar mapping, native composed ranges and glue
logic exactly. Use a caller allocator with clear ownership and failure cleanup.
Specify public signature and examples so Emaki can consume it. Preserve existing
line_init, line_stops and renderer behavior as independent regression oracles.
Avoid changes to the current implementation to make the comparison easier.

In text/boundaries/ write design.md, Caret.lean and boundary.qnt before coding.
Prove filter/intersection correctness including empty and supplementary scalars
under explicit native assumptions. Differentially compare Lean vectors with Odin.
Exercise repeated success, failure, cleanup, reuse and input changes in Quint.
Provide invariant safe and replay/ using real production calls and independent
state comparisons for 100 traces of 60 transitions. Fail on a corrupted trace.
Test invalid UTF-8, embedded NUL, hard breaks, byte limits, allocation failures,
Japanese kana combining marks, emoji modifiers, ZWJ, variation selectors, flags,
RTL and mixed scripts, ligatures and empty lines. Track allocations on all paths.
Public consumer/ compares every offset against line_init plus line_stops, including
generated combinations (>=100 cases). Print CARET_EQUIVALENT cases=N leaks=0 bad_frees=0
once on actual successful completion. No prints substituting for assertions.

check.py takes a fresh evidence directory. Run Lean differential, replay negative
control, and targeted isolated semantic mutation with original pass, exact intended
failure and restored pass. Use optimized native paired benchmark comparisons,
separate warmups and alternating order for at least 11 measured pairs per corpus,
including 4096 ASCII, long Japanese and mixed grapheme lines. Include allocations
and destruction in both paths, consume the same output, assert equal offsets,
report raw timings, medians, p95 and ratios. Require lower median on 4096 ASCII
and long Japanese. No timing claims across different machines or debug baselines.
Check the new API avoids per-stop position queries by inspection and an executable
guard. Print CARET_BOUNDARIES_OK only after all checks pass. Keep evidence paths
relative in implementation.md and tests.md. Report any remaining cost in the
separate styled layout pass explicitly. Do not access or modify Emaki or Bukko.
