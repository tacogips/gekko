# Text Slice Review

## Verdict

**APPROVED (with minor non-blocking follow-ups) — All five findings from the prior review (three Medium, two Low) are resolved and verified independently from the repository root: `text/` passes `odin check text -no-entry-point -vet`, all 55/55 CPU/CoreText/Metal tests pass under `-vet` with memory tracking (zero Odin allocator leaks), `.raven/raven lean prove text/Index.lean` passes with clean axiom audit, and `mise run test:text` exits `0`.**

Explicit sign-off is given on the `Painter` API change requested in the handoff: replacing the heap-allocated `Painter.detail` string field with an inline `[DETAIL_CAP]u8` buffer (`DETAIL_CAP :: 256`) and `painter_detail(&painter)` eliminates the failure-path heap leak, makes `painter_init` allocation-free, and breaks no callers anywhere in the repository (checked via repo-wide grep; `ime/` uses only `Index_Table` and validation helpers from `../text`).

## Scope and Diff Reviewed

Reviewed the `text/` package and staged/working-tree diff over `HEAD`:

- `text/design.md` (contract, units, ownership, proof obligations, verification plan)
- `text/Index.lean` (formal UTF-8 <-> UTF-16 index conversion proofs over `Nat`)
- `text/index.odin` (strict UTF-8 validation, hard-break rejection, prefix tables, binary search, caret-stop glue rules)
- `text/line.odin` (Core Text shaping, metrics, safe stops, `caret_at`, `safe_hint`, `hit_test`, placement helpers)
- `text/raster.odin` (Core Graphics ink measurement, premultiplied BGRA8 rasterization, opacity pass)
- `text/painter.odin`, `text/sprite.metal` (Metal pipeline, `painter_detail`, `bitmap_validate`, texture upload, placement math, clipped Load/Store source-over encoding)
- `text/index_test.odin`, `text/layout_test.odin`, `text/contract_test.odin`, `text/gpu_test.odin`, `text/review_test.odin`
- `text/implementation.md`, `text/tests.md`
- Verified `metal/` has no code diff (`git diff -- metal/` and `git diff --cached -- metal/` are empty; only untracked `metal/review.md` exists).

### Scope & Platform Compliance

- **macOS CoreText / CoreFoundation / CoreGraphics / Metal only:** Pass. Imports under `text/` use only Odin `base:`, `core:`, `core:sys/darwin/{CoreFoundation,CoreGraphics,CoreText,Foundation}`, `vendor:darwin/Metal`, and `import metal "../metal"`. Zero imports from `.raven/bindings`, zero external packages, zero AppKit/window creation.
- **Linked libraries (`otool -L .raven/text-test`):** Pass. Links exclusively macOS system libraries and frameworks (`libobjc.A.dylib`, `CoreFoundation`, `CoreGraphics`, `CoreText`, `Foundation`, `libSystem.B.dylib`, `Metal`).
- **Reuses `../metal` without editing `metal/`:** Pass.
- **Binaries and logs kept under `.raven`:** Pass.

## Independent Verification Evidence

All commands ran in the foreground from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs saved under `.raven/`.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Static check (`-vet`) | `odin check text -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-check-vet.log` | Clean (no errors or warnings) |
| Vetted tests + memory tracking | `odin test text -vet -out:.raven/text-test-vet -define:ODIN_TEST_LOG_LEVEL=debug` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-test-vet.log` | **55/55 passed** in 117.71 ms; zero Odin allocator leaks |
| Lean formal proof & axiom audit | `.raven/raven lean prove text/Index.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-lean.log` | `axiom audit ok: text/Index.lean (112 declarations, 94 theorems, only propext/Classical.choice/Quot.sound)` |
| Integrated `mise` target | `mise run test:text` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-mise-test-text.log` | Rebuilt `.raven/raven`, **55/55 passed** in 197.901 ms, Lean axiom audit ok |
| Linked frameworks check | `odin test text -out:.raven/text-test -keep-executable` + `otool -L .raven/text-test` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/text-review2-test-keep.log`, `/Users/taco/gits/tacogips/gekko/.raven/text-review2-otool.log` | Only macOS system libraries/frameworks |

## Disposition of Prior Review Findings

| Prior Finding | Severity | Status | Verification |
| --- | --- | --- | --- |
| 1. `hit_test` floored unsafe Core Text hints | Medium | **Resolved** | `text/line.odin:474-486, 521-525` (`safe_hint` requires exact stop match; rejects negative, interior, out-of-range); verified by `review_safe_hint_ignores_unsafe_offsets` and `review_hit_test_never_returns_unsafe_stop`. |
| 2. `upload` malformed-`Bitmap` validation, overflow & dirty unwind | Medium | **Resolved** | `text/painter.odin:186-220, 230-338` (`bitmap_validate` checks `nil`, finite positive scale, `±MAX_BITMAP_OFFSET`, `0..=MAX_BITMAP_DIM`, `stride >= 4*width`, overflow-free `height <= len(pixels)/stride` and `height <= MAX_BITMAP_BYTES/stride`; `upload` validates before mutating `s` or calling Metal, nil-checks `td`/`staging->contents()`, bounds staging pitch product, and unwinds via `defer if err != .None { sprite_destroy(s) }`); verified by `review_bitmap_validate_rejects_malformed` and `review_upload_rejects_before_driver`. |
| 3. ObjC/Metal nil checks, `cmd->device()`, autorelease pools, `Painter.detail` ownership, nil guards | Medium | **Resolved** | `text/painter.odin:28-50, 75-182, 255, 420-479` adds nil checks for `src`, `desc`, `rpd`, checks `cmd->device() != device`, scopes `NS.scoped_autoreleasepool()` before all ObjC calls in `painter_init`/`painter_destroy`/`sprite_destroy`/`upload`/`encode`, replaces heap `detail` with inline `detail_buf` + `painter_detail` (zero heap allocations), and adds nil guards on constructors/queries/destroyers; verified by `review_nil_guards`, `review_painter_failed_init_owns_nothing`, and `review_encode_rejects_invalid_use`. (One minor remaining nil-guard gap in lower-level `Index_Table` query helpers is noted below as Finding 1.) |
| 4. `make_ct_line` attributed length check ordering & `cf_to_string` errors | Low | **Resolved** | `text/line.odin:69-93, 254-261` checks `CF.AttributedStringGetLength(mutable) != total16` before `CF.AttributedStringSetAttribute`, and `cf_to_string` distinguishes `.Native` from `.Allocation`. |
| 5. Test suite & documentation hygiene | Low | **Resolved** | `text/gpu_test.odin:40-44` frees `renderer_init` error string on failure; `text/contract_test.odin:1, 343-346` adds `#+build darwin` and tests `"ab" + br + "ab"`; `text/raster.odin:97-100` matches smoothing and text matrix on `scratch`; `text/design.md:81` uses `-no-entry-point`; `text/implementation.md:5-18, 40-42` documents `contract_test.odin`, `review_test.odin`, inline `painter_detail`, and the `scale <= 64` cap; `text/review_test.odin` adds full negative lifecycle coverage. |

## Remaining Findings (Non-Blocking)

### 1. [Low] Missing `t == nil` Guards in Exported `Index_Table` Query Helpers

- **Location:** `text/index.odin:200-221`.
- **Detail:** `table_byte_to_utf16`, `table_utf16_to_byte`, and `scalar_for_unit` are exported procedures (directly used by `ime/session.odin`), and `text/implementation.md:41` states:
  > "Every public pointer entry point rejects nil: constructors return `.Bad_Input` (`.Not_Ready` for a nil painter in `upload` and `encode`), queries return `.Bad_Input` or zero values, and destroyers do nothing."
  Currently `table_byte_to_utf16`, `table_utf16_to_byte`, and `scalar_for_unit` dereference `t.bytes` / `t.units` without checking `t == nil` first. (The higher-level `Line` wrappers `byte_to_utf16` and `utf16_to_byte` in `text/line.odin:405-417` do guard `line == nil`.)
- **Action:** Guard `if t == nil || len(t.bytes) == 0` / `if t == nil || len(t.units) == 0` at the top of all three procedures and add nil cases to `review_nil_guards`.

### 2. [Low] Minor Documentation & Defensive Hygiene Items

- **Locations:** `text/implementation.md:54-58`, `text/tests.md:30-33`, `text/gpu_test.odin:34-57, 597`, `text/raster.odin:43-45`.
- **Detail:**
  1. `text/implementation.md:54-58` and `text/tests.md:30-33` still say the corrective-pass changes and 7 `review_test.odin` tests are "Not verified / Not yet run by the author"; they are now verified in this review (55/55 passing, logs under `.raven/text-review2-*.log`).
  2. `Gpu`, `gpu_init`, and `gpu_destroy` in `text/gpu_test.odin:34-57` are package-visible test helpers shared with `review_test.odin`. Because `_test.odin` files are excluded from non-test builds, they do not leak into the library API, but annotating them `@(private = "package")` makes that intent explicit. Also `text/gpu_test.odin:597` still has the stale comment `// A destroyed painter and unready sprites are rejected.` even though the destroyed-painter checks now live in `text/review_test.odin:299-303`.
  3. `bitmap_empty` (`text/raster.odin:43-45`) checks `bm.width == 0 || bm.height == 0` rather than `<= 0` (benign for `upload` because `bitmap_validate` rejects negative dimensions first, but `<= 0` is defensively safer for standalone callers).
  4. In `text/review_test.odin:292-298`, the partial-invalid `draws` atomicity test puts an empty sprite at `draws[0]`; placing a visible non-empty sprite at `draws[0]` with an invalid `draws[1]` would additionally exercise that `encode` rejects the whole slice even when earlier draws have visible pixels (already guaranteed by inspection of the pre-validation loop at `text/painter.odin:442-463`).
- **Action:** Optional cleanup in the next documentation or maintenance pass; none of these affect correctness or memory safety.

### 3. [Informational] Residual Untested Hardware Path

- **Location:** `text/painter.odin:280-332`.
- **Detail:** On Apple Silicon (`device->hasUnifiedMemory() == true`), `upload` takes the shared-texture `replaceRegion` branch. The private-texture staging-buffer + 256-byte-pitch blit branch (`!shared`) has been audited by inspection — dimensions, `MAX_BITMAP_BYTES / pitch` budget, `staging` / `contents()` / `cmd` / `blit` nil checks, `mem.copy` row bounds, `cmd->status() == .Completed`, and error-path releases (`tex` released before `s.texture` is assigned so the deferred `sprite_destroy` does not double-release) are sound — but remains unexecuted without non-unified-memory Metal hardware.

## Summary of Audited Contract Areas

| Area | Status | Notes |
| --- | --- | --- |
| Formal index proof (`text/Index.lean`) | **Pass** | All `design.md:66-71` obligations proved (`112 declarations, 94 theorems`), axiom audit clean (`exit=0`), concrete empty / `a😀b` / `𠮷野 Lean` cases verified |
| Pure CPU index & glue rules (`text/index.odin`) | **Pass** (1 Low nit) | Strict UTF-8 validation, 7 hard breaks, binary-search conversions, and conservative glue rules match `design.md` and differential tests; add `t == nil` guard to `table_byte_to_utf16`/`table_utf16_to_byte`/`scalar_for_unit` (Finding 1) |
| Core Text shaping, caret & hit testing (`text/line.odin`) | **Pass** | Balanced CF/CT ownership, exact-match `safe_hint` tie-breaking, attributed length checked before `SetAttribute`, accurate `.Native`/`.Allocation` errors, nil-safe API |
| Core Graphics rasterization (`text/raster.odin`) | **Pass** | Matched scratch/draw smoothing and identity text matrix, y-up to top-down baseline placement (`row = -top`), 1 px transparent padding, grayscale AA, premultiplied BGRA8, single opacity pass preserving color emoji |
| Metal upload & composition (`text/painter.odin`, `text/sprite.metal`) | **Pass** | Compile-time layout `#assert`s, `bitmap_validate` overflow-free validation, unwind on error, scoped autorelease pools, ObjC nil checks, `cmd->device()` check, allocation-free inline `painter_detail` (signed off), clipped Load/Store `(One, OneMinusSourceAlpha)` blending verified on GPU readback |
| Test suite & docs (`*_test.odin`, `*.md`) | **Pass** (minor doc-sync note) | **55/55 tests pass** under `-vet` with zero Odin allocator leaks; update stale "not yet run" notes in `implementation.md`/`tests.md` if desired (Finding 2) |
