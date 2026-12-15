# Pasteboard Design Review

## Verdict

**Approved.**

All eight findings from the previous review have been resolved cleanly in `pasteboard/design.md`. The design is coherent, feasible on macOS AppKit/Metal with Odin `dev-2026-12` and pinned Raven, preserves strict isolation from the user's general pasteboard, and defines checkable invariants with closed verification gates.

---

## Resolution of Previous Review Findings

1. **Isolated test staging, cross-package board binding, and per-step fault injection (Resolved):**
   - `design.md` (lines 32, 50–55) keeps unmodified `pasteboard/` strictly free of fixture exports, toggles, or fault flags; builds normal `pasteboard` and normal `pasteboard/consumer` for linkage only (never executing them); and specifies a closed staging layout under `.raven/pasteboard.<unique>/stage/` with verified symlinks (`text`, `metal`, `paths`, `ime`, `vendor/raven/quint-odin`), exactly two reviewed body substitutions (`acquire_board`, `pb_set_data`), one fixed staged-only fixture file in `pasteboard`, byte-identity checks for every unreplaced span, compiler source-path checks, and a zero-`generalPasteboard` scan across the staged tree.
   - `pasteboard/consumer` shares the identical exercise between normal (linkage-only) and staged (fixture-wrapped) builds, while `native`, `compare`, and `replay` live in separate `package main` subdirectories and build only in stage.
2. **`.raven/raven lean prove` working directory and Lean evaluation (Resolved):**
   - `design.md` (line 70) runs `.raven/raven lean prove pasteboard/Bounds.lean` from the repository root using the existing `lean-odin` symlink and `RAVEN_LEAN_OLEAN` inside the run directory, never mutating `vendor/raven`.
   - Keeps `pasteboard/Bounds.lean` pure for warnings-as-errors compilation and axiom audit, then compiles `pasteboard/Bounds.olean` and runs a separate run-local `Eval.lean` with `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean --run`.
3. **Odin allocator nil / short-slice safety (Resolved):**
   - `design.md` (lines 43, 60) switches nonempty read allocation to `runtime.mem_alloc_bytes(n, align_of(u8), allocator)` (avoiding `_make_aligned_type_erased`'s length overwrite in `base/runtime/core_builtin.odin`), checks `allocator.procedure != nil` only after empty/absence return, verifies `aerr == nil && len(buf) == n && raw_data(buf) != nil` before copying, frees any returned owned block once with its actual size on rejection, and adds explicit tests for `runtime.Allocator{}`, `(nil, .None)`, and a tracked short non-nil block.
4. **Compile-time `ODIN_TEST_FAIL_ON_BAD_MEMORY` and standalone memory tracking (Resolved):**
   - `design.md` (line 81) mandates `-define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_CLIPBOARD=false` on every `odin test` invocation and `mem.Tracking_Allocator` in every standalone verification binary (`native`, `compare`, `replay`, `consumer`), failing nonzero on bad frees, leaks, or nonzero remaining allocations/bytes.
5. **Read `Too_Large`, `pthread_main_np() == 1`, and error precedence (Resolved):**
   - `design.md` (lines 40, 42, 62) specifies `pthread_main_np() == 1` (rejecting both `0` and `-1` as `.Wrong_Thread` before length checks, UTF-8 scanning, allocator inspection, autorelease pool creation, or board lookup) and explicitly states `(nil, false, .Too_Large)` when read length exceeds `text.MAX_TEXT_BYTES`.
6. **Owned empty `NSData` construction vs autorelease rules (Resolved):**
   - `design.md` (line 44) requires owned `+1` `NS.Data.alloc()->init()` for zero-byte writes and forbids autoreleased `NS.Data.data()` under a deferred release.
7. **Lean proof alignment with Invariants 1, 2, and 4 (Resolved):**
   - `design.md` (lines 66–68, 72) proves cap bounds, signed 64-bit conversion, copy offset safety, clear permission iff `is_main_thread && bounded && utf8_valid && board_ok && type_ok && data_ready`, and read phase decisions + ownership balance (`acquired = freed + transferred`, with `transferred == 1` iff valid nonempty success), cross-checked in both `-o:none` and `-o:speed` against the shared private Odin classifiers.
8. **Subpackage layout, `--forbid ime`, `otool -L` allowlist, and explicit-length `NSString` interop (Resolved):**
   - `design.md` (lines 32, 59, 82) isolates `native`, `compare`, `replay`, and `consumer` into subdirectories so `pasteboard/` stays free of `ime` and `vendor/raven/quint-odin`; enforces `--forbid ime` via `deps.py` (noting `paths` enters only via `text/interleave_test.odin`); restricts `otool -L` on consumer binaries to `/System/Library/Frameworks/` and `/usr/lib/`; and constructs the interop oracle `NSString` via `initWithBytes:length:encoding:`.

---

## Audit Summary

- **API & Reference Parity:** Minimal public surface (`Error`, `read_text`, `write_text`), distinct absent / present-empty / valid-nonempty / error states, verbatim UTF-8 over `public.utf8-plain-text` `NSData` (multiline, embedded NUL, BOM, literal U+FFFD, normalization preserved), proper reuse of `text.utf8_strict_valid` and `text.MAX_TEXT_BYTES`, and clean reconciliation of all four `.raven/pasteboard-reference/odin` adapters plus `ime/convert.odin` / `ime/appkit.odin`.
- **Bounds, Ownership & Concurrency:** Checked against Odin `dev-2026-12` (`base/runtime/internal.odin`, `base/runtime/core_builtin.odin`, `core:testing/runner.odin`, `core:sys/darwin/Foundation`, `vendor:darwin/AppKit`). LIFO `defer` ordering (`unbind` -> `releaseGlobally` -> `scoped_autoreleasepool` drain; owned `release()` before pool drain; retained `NSData` across allocation/copy) is sound, and the non-atomic post-`clearContents` failure contract is stated accurately.
- **Verification & Formal Correspondence:** `pasteboard/check.py` gates (`-vet`, `-o:none`/`-o:speed`, temp isolation via `scripts/odin_paths.py`, persistent `.raven/pasteboard.<unique>/` logs/manifest, negative private-visibility consumer test, Lean proof + evaluation comparison, Quint Rust backend directed + random ITF replay through public APIs on disposable boards, and two baseline-gated single-edit mutants with specific expected failure assertions) are complete and fail-closed.

---

## Non-Blocking Implementation Notes

- **Staged `generalPasteboard` scan:** Keep the literal identifier `generalPasteboard` out of comments and docstrings in production `.odin` files (appearing only inside the single replaced `acquire_board` body) so the staged tree scan does not trip on comments.
- **Pure unit test thread affinity:** Because `odin test` runs test procedures on worker threads by default unless `-define:ODIN_TEST_THREADS=1` is set, keep pure classifier/guard and off-main-thread checks in `pasteboard/*_test.odin` and run all main-thread AppKit exercises in the standalone `main` binaries (`native`, `consumer`, `replay`).
- **Lean `.olean` compilation:** Pass `-DwarningAsError=true` when compiling `pasteboard/Bounds.olean` (or invoke `.raven/raven lean olean pasteboard/Bounds.lean`) to keep compilation flags uniform with `.raven/raven lean prove`.
