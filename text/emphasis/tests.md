# Inline emphasis: independent test report

## Status: NOT independently re-executed by the test node

Every execution of `mise exec -- python -B text/emphasis/check.py` in this worker session
was refused with "requires approval" (tried plain, with redirection, and chained). I did not work
around the refusal. No production file, test source, proof, spec or `check.py` was modified, and no
test was added. An unrun Odin test would change the `@(test)` count that `check.py` compares
against the executed count and could break the gate unseen.

This document contains (a) prior gate evidence that I read but did not reproduce, (b) a static audit
of the gate, and (c) the gaps found. The coordinator must run the commands in section 4.

## 1. Prior evidence (read, not reproduced)

Latest full gate run: `.raven/text-emphasis-check.wxgy3iji/` (manifest, `logs/001..029`), combined
log `.raven/text-emphasis-check.log`, final line `EMPHASIS CHECK PASS`. Manifest: `overall_exit: 0`,
`error: null`. Its mtime (Dec 16 07:29:15) is later than `text/emphasis.odin` (07:23:59), so the run
covers the current production source. I did not check the mtimes of the other inputs.

Manifest coverage:

* Tests expected 109; vectors compared 2052 (box 520, grp 1368, proj 153, flags 11) in debug and speed;
  Quint trace steps replayed 3369 in both (12 directed + 100 random traces, seed 12345, max 32 steps).
* Lean: 33 theorems reported.
* Consumer links only `/System` and `/usr/lib` libraries.
* Mutants slant, weight and stale are each rejected on their own diagnostic (`slant centroid`,
  `weight coverage`, `neighbor pixels`). The vector, trace and `limit_ok` theorem controls are
  rejected at the exact case, field or line.
* Work counts (4 rows): normal lookup_steps=213, dense 204, japanese 102, mixed 238; all
  `bitmaps=1`, `draws == strikes`. Timings are in the `bench/` directory of the evidence tree.

I did not open the individual per-command logs.

## 2. Static audit of `check.py` and the pixel/GPU tests

Properties that hold as written:

* Fails closed: a non-expected exit, a timeout (rc 124), an unexpected exception or a missing tool
  raises `Gate` and prints `EMPHASIS CHECK FAIL`.
* `Finished N tests` must equal the number of `@(test)` in `text/*.odin` and be nonzero.
  Memory, validation and skip words in the log fail the gate.
* Vectors and traces are compared field by field in debug and speed builds, with exact row-id
  equality, rejection of extra Odin fields, and minimum row counts.
* Mutants run only after an unmodified baseline passes the same three named tests. Each mutant must
  compile, run, and print its own diagnostic. Each edit anchor must match exactly once.
* Ink expectations in `emphasis_ink_test.odin` are restated from design parameters, not imported
  from production, so a mutated production constant is detected.
* `emphasis_gpu_readback` fails rather than skips when allocation, encode or readback fails. It
  compares plain and emphasized sprites at 1x and 2x against an independent CPU source-over model.

## 3. Gaps and limits (not fixed here)

1. **Performance is reported, not gated.** `gate_bench` counts 16 `BENCH` rows and 4 `WORK` rows.
   "Flags_Clear beats Styled" and "draws <= 2 * glyphs" are not assertions. Timings are
   machine-specific (Apple M4) measurements.
2. **Mutants cover only three behaviours.** Not mutated: overhang/padding size, alpha strike
   composition, the RTL backward-step cursor fast path, the leading-gap `h == 0` fast path, and the
   `emph_union` finite/overflow guards. Recommended: one mutant per item, each with its own named
   test and diagnostic.
3. **Fast paths lack a committed differential test.** The optimize node reported a 30,800-query
   cursor-vs-`emph_style_at_unit` comparison with 0 discrepancies, but that was an ad-hoc run. It is
   not in `text/*.odin` or in the gate, so a regression would be caught only by vector and trace
   replay. Add a seeded randomized differential test over sorted run streams and stop sequences.
4. **Mutants are built in debug only** (`-o:none`). The speed build runs the full suite but is not
   mutation tested.
5. **Proof limits.** Lean proves properties of the model. Equivalence with Odin is shown by
   comparing 2052 vectors, not by verifying the Odin source. Quint traces are bounded testing
   (32 steps, 100 random traces), not exhaustive model checking.
6. **Hardware.** GPU readbacks run on one host Metal device. There is no second-device or
   software-renderer comparison.

## 4. Commands the coordinator must run (unchecked by me)

```
mise exec -- python -B text/emphasis/check.py 2>&1 | tee .raven/text-emphasis-check.log
mise run test
```

Accept only if the exit is 0, the log ends with `EMPHASIS CHECK PASS`, and the manifest has
`overall_exit: 0`, `error: null` and 109 tests in debug, speed and bare.
