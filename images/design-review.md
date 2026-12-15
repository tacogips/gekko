# Image Painter Design Review

## Verdict

**APPROVED** (`approved: true`).

The revised `images/design.md` resolves all four prior blocking findings and incorporates the non-blocking hardening notes without introducing regressions. The invariants, public Odin API, first-error precedence, autorelease/lifetime ownership rules, exact rational/dyadic Lean correspondence, and Metal acceptance gate are consistent, feasible on Odin `dev-2026-12` (`vendor:darwin/Metal`), and directly checkable.

## Scope & Reference Basis

Audited revised `images/design.md` against:
- Prior review findings in `images/design-review.md` and design verification log `.raven/images-design.87e1misA/review.log`.
- Reference usage: `.raven/images-reference/odin/pdf_reader/{frame.odin,image.metal,metal_test.odin,metal_overlay_test.odin}` and `.raven/images-reference/odin/pdf_cache/image.odin`.
- Gekko contracts: `metal/geometry.odin`, `metal/renderer.odin`, `text/painter.odin`, `text/interleave.odin`, `ODIN-PACKAGES.md`, `AGENTS.md`, and `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py}`.
- Installed toolchain bindings & audit rules: Odin `dev-2026-12` `vendor:darwin/Metal` (`MTLTexture.odin`, `MTLResource.odin`, `MTLRender.odin`), `vendor/raven/cli/lean.odin`, and `vendor/raven/lean-odin/{audit_axioms.py,Audit.lean}`.

Only this review document was modified.

## Verification of Repaired Findings

1. **Zero-extent `clip` parity (Resolved — `images/design.md:53, 83, 102, 117`):**
   - `bounds` keeps strict `metal.rect_valid` (finite components/far edges, strictly positive width and height), while `clip` requires finite components/far edges and nonnegative extents (`< 0` gives `.Bad_Input`; `width == 0 || height == 0` yields a valid invisible miss `.None` after all metadata and `f32` sampling-box checks).
   - Delegating valid draws to `metal.quad_pixel_box` naturally classifies zero-extent clips, disjoint intersections, and pixel-empty spans as misses, preserving parity with `pdf_reader/frame.odin` (`rect_intersect`) and Gekko's quad/text/path painters.
   - Covered in both `Decisions.lean` (including invalid metadata/sampling precedence behind zero clips) and acceptance gate 6.

2. **Public surface, `Stats`, dimension bounds, and deterministic first-error contract (Resolved — `images/design.md:15-35, 41-55, 89`):**
   - Explicit Odin declarations are provided for `Error`, `Painter`, `Stats` (`u64` counters matching Gekko conventions), `Alpha`, `Draw`, and all five public procedures.
   - Target and source textures check `width` and `height` as `NS.UInteger` in `1…16384` inclusive before casting to `int`, and `isFramebufferOnly()` is required `false` on sources only (allowing framebuffer-only drawable targets).
   - Ordered first-error guards for `painter_create`, `upload_rgba8`, `validate_draws`, and `emit_draws` uniquely resolve every single-fault and multi-fault combination across Lean, Odin, and tests. Device identity is explicitly defined by `^MTL.Device` pointer equality.

3. **Autorelease pool and Objective-C ownership (Resolved — `images/design.md:37, 67, 118`):**
   - `painter_create`, `painter_destroy`, and `upload_rgba8` each establish an internal `NS.scoped_autoreleasepool()` before native work (safe on worker threads without an outer pool).
   - `+1` allocations (source `NS.String`, library, vertex/fragment functions, `MTL.RenderPipelineDescriptor.alloc()->init()`, pipelines, texture) are distinguished cleanly from `+0` autoreleased `MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(...)` (never manually released).
   - `validate_draws` and `emit_draws` issue only non-allocating Metal property/encoder calls and require no autorelease pool.

4. **Checkability: `deps.py`, scissor `Stats`, Lean dyadic vectors, and private failure-injection seam (Resolved — `images/design.md:91, 95, 99-106, 112-119`):**
   - Gate 1 confines `deps.py` to `images` and `images/consumer`, requires exact printed directory sets `{images, metal}` and `{images, images/consumer, metal}` (avoiding the nested-subtree false positive), checks `otool -L`, and verifies `@(private)` visibility with a negative scratch compile check.
   - Scissor elision keys on the computed integer pixel coverage box, and all stated `Stats` deltas—`(3,3,1,1,3)`, `(2,2,1,1,2)`, `(2,2,1,1,0)`—match the tracking and restoration rules exactly.
   - Exact dyadic geometry vectors ($L = 2^k$ with $0 \le k \le 8$, $N \in 1\dots 64$, $b/16$ with $|b| \le 4096$) keep every intermediate ratio, edge threshold, and `f32` sampling value exact ($|b \cdot N| \le 2^{18} < 2^{24}$, $b \cdot N \cdot 2^{8-k}$ integer in $1/4096$ units), avoiding rounding tolerances while complying with `Audit.lean` (no `partial`, `unsafe`, `native_decide`, `sorry`, or code-replacing attributes).
   - Failure injection uses `@(private)` implementations with a stack-local per-call hook pointer (nil in production, zero globals), and Gate 4/6/7/8 include `height == 1` padded exact-length upload under Metal API validation, live-encoder sentinel bracketing for error/all-miss no-ops, mixed-device/corrupted `Painter` coverage, and `<mutant_root>/metal` symlink resolution for isolated mutants.

## Additional Check Highlights

- **Quint scope (`images/design.md:79`):** Because `images` owns no frame tickets, refcounts, or submission/retirement state machine (returning raw `^MTL.Texture` and stateless borrowed-encoder emission), omitting Quint is justified; the conditional requirement to add Quint + Rust backend + directed/random ITF replay if stateful lifetime transitions are introduced is properly stated.
- **Shader & blend parity (`images/design.md:91-93, 114`):** Snapping the vertex strip to `metal.ndc_x/y` of the integer coverage box eliminates fractional triangle-quantization mismatches with `metal.emit_quads` while keeping the `[[flat]]` unclipped sampling box, `mip_filter::none`, straight (`SourceAlpha`/`One`/`OneMinusSourceAlpha`) and premultiplied (`One`/`One`/`OneMinusSourceAlpha`) blend factors, and independent UNorm hardware blend oracle aligned.

## Non-Blocking Implementation Reminders

- In `images/Decisions.lean`, ensure the vector-emitting entrypoint (e.g., `def main : IO Unit` executed with `lean --run`) stays total and free of `partial`/`unsafe`/`native_decide` so `.raven/raven lean prove images/Decisions.lean` passes both compilation (`-DwarningAsError=true`) and `lean-odin/audit_axioms.py`.
- In `images/check.py`, run `images/consumer` Metal validation checks with `MTL_DEBUG_LAYER=1` (Metal API validation) enabled and record all tool versions, case counts, seeds, exit statuses, and complete log paths under a unique `.raven/images-*` directory.
