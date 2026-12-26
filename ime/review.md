# IME Slice Review (`ime/`) — Round 3

## Verdict

**CHANGES REQUESTED.**

Almost every finding from Round 2 is now resolved and independently verified at runtime:

- **All Odin code, tests, and replays pass cleanly:** `odin check ime -no-entry-point -vet` exits `0`; `odin test ime -vet -define:ODIN_TEST_THREADS=1` passes **26/26** tests with 0 memory leaks and 0 bad frees; `odin build ime/replay` exits `0`; `.raven/ime-replay tests/ime-mark-four.itf.json` replays cleanly; and `RAVEN_RUNNER=ime/replay .raven/raven quint test ime/composition.qnt safe 100 60 12345` passes **100/100** traces with 0 leaks.
- **API hygiene fixed:** `ime/appkit.odin` dropped its custom `foreign objc_lib` block in favor of `core:sys/darwin/ObjectiveC` (`ObjC.*`), and internal `ime/session.odin` helpers are now `@(private = "package")`.
- **Quint state explosion fixed:** scoping `nondet` inside `markStep`, `commitStep`, `selectStep`, and `invalidStep` cut TLC generated states from `47,211,301` to `409,034` (~115× reduction) across the exact same `6,189` distinct states, finishing exhaustively in 5 s with 0 violations.
- **Test coverage expanded and passing:** stricter re-entrancy probe resets in `ime/session_test.odin`, 4-mode native hook re-entrancy and empty/NUL/`U+FFFD`/attributed-lone-surrogate coverage in `ime/appkit_test.odin`, and rollback-selection assertions plus escaped noncharacter literals in `ime/boundary_test.odin` all pass.

However, the newly added `RangeArg` block in **`ime/Range.lean` fails `.raven/raven lean prove ime/Range.lean`, `.raven/raven lean audit ime/Range.lean`, and `mise run test:ime`** (all exit `1`) because lines 669, 678, and 686 use Lean 4.36.0-deprecated lemma names (`if_neg` and `if_pos`), which Raven compiles with `-DwarningAsError=true`. Replacing those three tokens with `ite_eq_right` / `ite_eq_left` (identical signatures in Lean 4.36.0) will resolve the sole blocker.

---

## Scope and Files Reviewed

Verified scope compliance: `../text/index.odin` is unmodified (`git diff text/index.odin` is empty); `ime/` introduces no external dependencies (`otool -L` on `.raven/ime-test-1t` and `.raven/ime-replay` links only macOS system frameworks/libraries), no visible windows, no system event posting, and no Git writes. Only `ime/replay/main.odin` imports `../../vendor/raven/quint-odin`. No code was modified during this review.

| File | Lines | Round 3 Status |
| --- | --- | --- |
| `ime/session.odin` | 684 | Pass — busy/pin/staging/ownership semantics sound; internal helpers marked `@(private = "package")` (Round 2 Finding 3 resolved) |
| `ime/convert.odin` | 131 | Pass — exact UTF-16 ↔ UTF-8 decoding/encoding and checked bounds remain sound |
| `ime/appkit.odin` | 457 | Pass — custom `foreign objc_lib` removed in favor of `ObjC.*` (Round 2 Finding 3 resolved); `native_edit_ready`, `imp_key_down`, ivar layout, protocol conformance, type encodings, and ObjC `+1`/`+0` ownership verified |
| `ime/session_test.odin` | 809 | Pass — compile fix verified (`loc = loc` on lines 607–609); probe resets, `probe_in == ""`, and pre-`mark_text` cancel `.Busy` capture all verified (15 `@(test)` procs) |
| `ime/boundary_test.odin` | 692 | Pass — rollback selection checked in UTF-16 units in `agree`, line 609 uses explicit `\xef\xbf\xbd\xef\xbf\xbf` escapes (10 `@(test)` procs) |
| `ime/appkit_test.odin` | 674 | Pass — native 4-mode re-entrancy and empty/NUL/`U+FFFD`/attributed-lone-surrogate cases pass under `ODIN_TEST_THREADS=1` (1 `@(test)` proc); minor probe-reset and doc-comment items noted (Findings 2, 3) |
| `ime/composition.qnt` | 310 | Pass — scoped `nondet` helpers pass `quint check`, 100-trace simulation, and exhaustive TLC (`6,189` distinct / `409,034` generated states, 0 violations) |
| `ime/replay/main.odin` | 436 | Pass — mirrors `ui/replay/main.odin`; builds cleanly, passes regression trace (`tests/ime-mark-four.itf.json`) and 100/100 Quint traces with 0 leaks |
| `ime/Range.lean` | 771 | **Fail** — `RangeArg` block is mathematically sound and has no `sorry`/custom axioms, but lines 669, 678, 686 fail `-DwarningAsError=true` on deprecated `if_neg`/`if_pos` (Finding 1) |
| `tests/ime-mark-four.itf.json` | 156 | Pass — replayed cleanly by freshly built `.raven/ime-replay` |
| `ime/design.md`, `ime/implementation.md`, `ime/tests.md` | — | `implementation.md` and `tests.md` accurately note Round 2 edits were unrun at authoring time; refresh after Finding 1 is fixed and re-verified (Finding 3) |

---

## Independent Verification Evidence

All commands ran sequentially in the foreground from `/Users/taco/gits/tacogips/gekko` with Odin `dev-2026-12-nightly:709b1cf` and Lean `4.36.0` (mise). Complete stdout/stderr logs are preserved under `.raven/`.

| Check | Command | Exit | Complete Log Path | Result / Evidence |
| --- | --- | --- | --- | --- |
| Odin version | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Static check (`-vet`) | `odin check ime -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-vet.log` | Clean (0 bytes output) |
| Odin tests (single-threaded) | `odin test ime -vet -define:ODIN_TEST_THREADS=1 -keep-executable -out:.raven/ime-test-1t` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-test-1t.log` | `Starting test runner with 1 thread.` / `Finished 26 tests in 561.339ms. All tests were successful.` (0 leaks, 0 bad frees) |
| Replay build | `odin build ime/replay -out:.raven/ime-replay` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-replay-build.log` | Clean (0 bytes output) |
| Regression trace replay | `.raven/ime-replay tests/ime-mark-four.itf.json` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-replay-mark-four.log` | `Replayed 1 traces` (0 leaks, 0 bad frees) |
| Quint syntax/type check | `.raven/raven quint check ime/composition.qnt` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-quint-check.log` | Clean (0 bytes output) |
| Quint simulation + replay | `RAVEN_RUNNER=ime/replay .raven/raven quint test ime/composition.qnt safe 100 60 12345` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-quint-test.log` | `ITF directory .raven/traces.2019705404 (seed 12345)`, `[ok] No violation found (1084ms at 92 traces/second).`, `Replayed 100 traces` |
| Quint exhaustive TLC | `(cd .raven/ime-tlc && "$root/.raven/raven" quint verify "$root/ime/composition.qnt" --backend tlc --invariant safe)` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-quint-tlc.log` | `409034 states generated, 6189 distinct states found, 0 states left on queue.` Depth 7, `[ok] No violation found (6153ms).` |
| Dynamic library audit | `otool -L .raven/ime-test-1t .raven/ime-replay` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-otool.log` | Only Apple system libraries/frameworks (`libobjc.A.dylib`, `libSystem.B.dylib`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `AppKit`, `QuartzCore`) |
| Lean proof & axiom audit | `.raven/raven lean prove ime/Range.lean` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-lean-prove.log` | Failed on 3 deprecated lemma names under `-DwarningAsError=true`: `if_neg` (lines 669, 686) and `if_pos` (line 678) |
| Lean axiom audit only | `.raven/raven lean audit ime/Range.lean` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-lean-audit.log` | Failed compiling `ime/Range.lean` on the same 3 deprecation errors |
| Lean without `-DwarningAsError` (diagnostic) | `"$(mise where github:leanprover/lean4)/bin/lean" ime/Range.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-lean-nowerr.log` | Exits `0` with only those 3 deprecation warnings; zero other errors or warnings in all 771 lines |
| Full IME task | `mise run test:ime` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/ime-review3-mise-test-ime.log` | `build:raven` and `odin test ime -vet` (26/26 passed, 10 threads) succeeded; stopped at `.raven/raven lean prove ime/Range.lean` (exit `1`) |

---

## Actionable Findings

### 1. [High / Blocker] Deprecated Lean lemma names (`if_neg`, `if_pos`) break `.raven/raven lean prove ime/Range.lean` and `mise run test:ime`

- **Location:** `ime/Range.lean:669, 678, 686` (`resolveIdx_guard_fails` and `resolveIdx_sound`).
- **Issue:** Raven invokes `lean -DwarningAsError=true` (`vendor/raven/cli/lean.odin:271`), and Lean 4.36.0 deprecates `if_pos` and `if_neg`:
  ```text
  ime/Range.lean:669:6: error: `if_neg` has been deprecated: Use `ite_eq_right` instead
  ime/Range.lean:678:8: error: `if_pos` has been deprecated: Use `ite_eq_left` instead
  ime/Range.lean:686:8: error: `if_neg` has been deprecated: Use `ite_eq_right` instead
  ```
  Running Lean 4.36.0 without `-DwarningAsError=true` confirms there are no other errors or warnings anywhere in `ime/Range.lean`, and `#check` confirms `@ite_eq_left` and `@ite_eq_right` have identical signatures to `@if_pos` and `@if_neg`. However, because `prove` fails at the compile step, the Raven axiom audit has not yet run on the new `RangeArg` declarations.
- **Action:**
  1. Replace `rw [if_neg g]` with `rw [ite_eq_right g]` on `ime/Range.lean:669` and `ime/Range.lean:686`, and `rw [if_pos g]` with `rw [ite_eq_left g]` on `ime/Range.lean:678`.
  2. Re-run `.raven/raven lean prove ime/Range.lean` (confirming exit `0` and standard-axioms-only audit) and `mise run test:ime` (plus `odin test ime -vet -define:ODIN_TEST_THREADS=1`).

### 2. [Low] Minor assertion tightening in `ime/appkit_test.odin` (`n_nested_probe`)

- **Location:** `ime/appkit_test.odin:72-88`.
- **Issue:**
  - Inside `n_nested_probe`, `s.last` is not reset to `.None` between the six consecutive re-entrant mutating/cancel messages (`setMarkedText("x")`, `setMarkedText(nil)`, `insertText("x")`, `insertText(nil)`, `unmarkText()`, `cancelOperation:`). While `setMarkedText(nil)` and `insertText(nil)` still distinguish `.Busy` from `.Bad_Input`, `unmarkText()` and `cancelOperation:` would still observe `s.last == .Busy` left over from `insertText(nil)` even if they silently stopped recording `.Busy`.
  - Lines 85–86 initialize `probe_range := n_range(7, 7)` and pass `&probe_range` to `firstRectForCharacterRange`, but never assert that `probe_range` was reset to `MISSING` (`{NOT_FOUND, 0}`).
- **Action:** Reset `s.last = .None` before each of those six calls inside `n_nested_probe`, and record/assert `probe_range` equals `{NOT_FOUND, 0}` after the rejected `firstRectForCharacterRange` call.

### 3. [Low] Documentation refresh once Finding 1 is verified

- **Locations:** `ime/appkit_test.odin:9`, `ime/implementation.md:106-112`, `ime/tests.md:3-34`.
- **Issue:**
  - `ime/appkit_test.odin:9` still reads `Run with ODIN_TEST_THREADS=1` instead of `-define:ODIN_TEST_THREADS=1`.
  - `ime/implementation.md:106-112` and `ime/tests.md:3-34` still report the Round 2 edits as unrun/unchecked (and `ime/tests.md:4` still cites `130 theorems` from before `RangeArg` added 8 theorems, plus `ime/tests.md:67` does not yet note the post-fix TLC generated state count of `409,034`).
  - *(Coordinator note outside `ime/`: `mise.toml:94` still runs `odin test ime -vet -out:.raven/ime-test` without `-define:ODIN_TEST_THREADS=1`, so `mise run test:ime` runs the native AppKit test on a 10-thread runner rather than single-threaded as specified by `ime/design.md:23,60`.)*
- **Action:** Update the comment at `ime/appkit_test.odin:9` to `-define:ODIN_TEST_THREADS=1`, and update `ime/implementation.md` and `ime/tests.md` with the verified results and final Lean theorem count after fixing Finding 1.

---

## Summary of Audited Contract Areas

| Area | Status | Notes |
| --- | --- | --- |
| Build & static checks (`ime/`, `ime/replay`) | **Pass** | `odin check ime -no-entry-point -vet` exits `0`; `odin build ime/replay -out:.raven/ime-replay` exits `0`; `otool -L` shows zero external dependencies. |
| Re-entrancy & hooks (`ime/session.odin`, `ime/appkit.odin`) | **Pass** (Finding 2) | `command`, `first_rect`, `index_for_point` reject when `s.busy > 0`; `native_edit_ready` rejects before `ns_to_utf8`; `imp_key_down` guards `!s.inited`, `event == nil`, `busy`, recursion, and `events == nil`. Verified by both unit and 4-mode native re-entrancy tests. |
| Class installation & ObjC ABI (`ime/appkit.odin`) | **Pass** | Unregistered class pair ivar `^v` (size 8, align 3), `NSTextInputClient` protocol, all 14 selectors added via `class_addMethod` without replacing local methods; `install_new_class` disposes on failure; custom `foreign objc_lib` removed in favor of `ObjC.*`. |
| Lifetime & memory ownership (`ime/session.odin`, `ime/appkit.odin`) | **Pass** | Staging/publish/notify/free ordering, balanced `+1`/`+0` ObjC ownership, and busy/pin guards on `detach`/`session_destroy` audited and verified across 26 Odin tests (including 50 attach/update/destroy cycles) and 101 Quint/regression traces with 0 leaks and 0 bad frees. |
| UTF-16 ↔ UTF-8 & range safety (`ime/convert.odin`, `ime/session.odin`) | **Pass** | Exact `NSNotFound` vs `max(uint)`, overflow-free subtraction guards, `text.scalar_for_unit` checks, `MAX_TEXT_BYTES` caps, empty/NUL/`U+FFFD`/attributed-lone-surrogate native tests, and 8-seed UTF-16 oracle differential tests (including rollback selection) all pass. |
| Formal Quint model & replay (`ime/composition.qnt`, `ime/replay/main.odin`) | **Pass** | `quint check` clean; 100/100 sampled traces and `tests/ime-mark-four.itf.json` replay cleanly; exhaustive TLC explores all `6,189` distinct states in `409,034` generated states (depth 7, 5 s, 0 violations). |
| Lean formal proof (`ime/Range.lean`) | **Fail** (Finding 1) | New `RangeArg` block (`resolveIdx`, `target`, `relSel`, soundness & boundedness) is mathematically complete with zero `sorry`/axioms, but 3 deprecated `if_neg`/`if_pos` calls fail `.raven/raven lean prove` under `-DwarningAsError=true`. |
