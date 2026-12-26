# Scene painter

## Consumer contract for review

Import `import paint "../scene_paint"` from a sibling package, or `import paint "gekko:scene_paint"` with the checkout mapped to collection `gekko`. Also import `ui` and, for native sessions, `window`. Target macOS, Odin dev-2026-12. These are intended signatures. Painter is opaque, zero-initialized caller storage.

```odin
Painter :: struct {
    state: rawptr, // opaque, package-owned
}
Label :: struct {
    text, family: string,
    size_pt: f64,
    tint: ui.Color,
    baseline: [2]f64,
    clip: ui.Rect,
}
Scene :: struct {
    scene: ^ui.Window,
    generation: u64,
    width, height, scale: f64,
    clear: ui.Color,
    labels: []Label,
}
Config :: struct {
    max_quads, max_labels: int,
}
Error :: enum { None, Bad_Input, Not_Ready, Already_Initialized, Stale, Capacity, Allocation, Text, Metal, GPU }
Format :: enum { Invalid, BGRA8_Unorm }
Pixels :: struct {
    data: []byte,
    width, height, stride: int,
    format: Format,
    allocator: runtime.Allocator,
}

init :: proc(p: ^Painter, config: Config, allocator := context.allocator) -> Error
destroy :: proc(p: ^Painter)
draw :: proc(p: ^Painter, frame: window.Frame, scene: Scene) -> Error
capture :: proc(p: ^Painter, scene: Scene) -> (Pixels, Error)
release :: proc(pixels: ^Pixels)
```

Use one painter per window run and a separate painter for capture. `init` reserves CPU storage. The adapter binds eagerly during window init. Direct draw without the adapter binds lazily on first successful encoding. First successful capture binds a private renderer. The two modes are exclusive until destroy. Use the following adapter for automatic window binding and teardown, including a typed draw callback. Host storage is stable through run. Pass &host as the window.run context. Only the adapter casts that argument.

```odin
Host :: struct {
    painter: ^Painter,
    scene: Scene,
    user: rawptr,
    on_init: proc(host: ^Host, w: ^window.Window) -> bool,
    on_close: proc(host: ^Host, w: ^window.Window, reason: window.Reason),
    draw: proc(host: ^Host, w: ^window.Window, frame: window.Frame) -> bool,
}
hooks :: proc() -> window.Hooks
```

## Minimal borrowed-frame example

Here `committed` is a live scene laid out by the caller. For responsive layout rebuild and commit it for the new logical viewport before drawing, advancing the caller's generation on publication. The example keeps fixed content and lets the target crop it.

```odin
on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
    s := h.scene
    s.width, s.height, s.scale = f.metrics.width, f.metrics.height, f.metrics.scale
    return paint.draw(h.painter, f, s) == .None
}

show :: proc(committed: ^ui.Window) -> bool {
    p: paint.Painter
    if paint.init(&p, {max_quads = 512, max_labels = 16}) != .None {return false}
    defer paint.destroy(&p)
    labels := [?]paint.Label{
        {text = "東京", family = "", size_pt = 18, tint = {1,1,1,1},
         baseline = {12,28}, clip = {10.25,4,120,32}},
    }
    h := paint.Host{
        painter = &p, draw = on_draw,
        scene = {scene = committed, generation = 1, clear = {0,0,0,1}, labels = labels[:]},
    }
    r := window.run({title = "Example", width = 320, height = 180}, paint.hooks(), &h)
    return window.result_ok(r)
}
```

Keep the three adapter hooks together. Other window callbacks receive the same Host context. The caller owns Host, its optional user data and the Painter record through run. Keep their addresses, callback fields and painter association fixed. Only the draw callback may paint during a session. Never retain a Frame or inspect its native fields in application code.

1. Init rejects nil window, context or painter, a dead or already bound painter, nil draw or an unready renderer. Otherwise provisionally bind the renderer and build the text pipeline immediately. Call optional on_init only after binding. Absence means success. On false the callback must unwind its own setup. On any rejection undo only this attempt's acquisitions, leave the original painter unchanged and return false (window reports .Init_Rejected absent an earlier failure). No on_close is owed.
2. On success record the exact (Host address, window address) in the painter's private state as the accepted session. Forward draw only for that pair and propagate its bool. The adapter owns teardown even if startup subsequently fails or close was requested during successful init.
3. Window sets init_entered before dispatch and calls close even after rejection. Close is a no-op for nil context, nil painter, dead state or missing/mismatched session. After drain consume the matching token once, call optional on_close with the supplied reason while the painter is live, then destroy the painter before window releases its renderer. The outer defer covers unaccepted startup and is harmless after accepted teardown. Direct users own destruction at the same post-drain boundary.

For capture use a fresh initialized painter and the same Scene value with explicit dimensions. No window session or application startup is needed.

```odin
sample :: proc(p: ^paint.Painter, s: paint.Scene) -> ([4]byte, bool) {
    image, err := paint.capture(p, s)
    if err != .None {return {}, false}
    defer paint.release(&image)
    if image.format != .BGRA8_Unorm {return {}, false}
    i := (image.height / 2) * image.stride + 4 * (image.width / 2)
    b := image.data[i:i+4]
    return {b[0], b[1], b[2], b[3]}, true
}
```

## Invariant to review before implementation

For each live painter, the published generation, extent and immutable sprite cache describe the last **accepted** call. Every accepted call encodes exactly one full clear/store composite over a fresh projection of the committed scene followed by labels in slice order. Only capture publishes pixels, and only on successful completion. A rejected call publishes nothing, preserves the previous binding, generation, extent and reusable resources, returns zero Pixels where applicable and releases every provisional acquisition. Scratch contents are unspecified and never consumed past current counts. A partially encoded command must be abandoned. Acceptance of draw means encoded, with submission and GPU success separately accounted by window.

* One painter has one serial owner. No copying, reentry, concurrent mutation, close, commit or allocator callbacks into a live operation. Window operations run on the main thread. Independent capture painters may run on separate threads with independent stable inputs and thread-safe or isolated allocators. Scope temporary Objective-C objects to the operation. No callback from the GPU accesses painter memory.
* Generation is a nonzero caller-issued u64 in a single monotonically increasing stream per init. Reject lower generations as Stale. Equality permits repaint, resize and changed overlays. Never infer identity from the number, a slice address or the alternating ui buffer index. ui exposes no commit serial. The caller must associate the right generation with the committed content, including after deferred commits. Never increment internally or wrap at max. Destroy resets the stream. No prepared scene handles escape.
* Borrow the initialized, open ui.Window, labels and string bytes through return only. Read only committed commands even during staging. Preserve ui input, capture, focus and pick order. Label clips are explicit effective clips independent of hit testing. The initialized empty scene and an empty commit both clear. A closed or nil scene fails. No cached fills survive a redraw.
* Fixed capacities are inclusive. Zero permits an empty corresponding list. Reject negative capacities and checked byte-count overflow before allocation. Reserve disjoint quad, draw, cache and transaction storage with the supplied allocator. Fail fresh init back to zero and reject double init unchanged. Keep stable addresses for renderer, text painter and sprite records. Store all three in stable allocator-backed storage reachable through Painter.state, which clients must never inspect or assign. No shallow copies of live owners. Destroy and release tolerate nil and already-zero storage, free once with the recorded allocator and zero the value. Pixels have independent ownership, survive another capture and painter destruction, and require the allocator through release. Never copy a live Pixels owner.

## Ordered admission and errors

Use the first failing guard in the order below. Within each row test left to right. A successful operation returns .None. Destroy and release are infallible under the ownership contract.

For init reject nil p (.Bad_Input), then nonzero state (.Already_Initialized), then negative limits or an absent allocator procedure (.Bad_Input). Before allocating, bound every count, product, offset, alignment addition and storage sum by signed int max using checked arithmetic, including 2 * max_labels and its slot byte product. Overflow returns .Capacity. Allocate backing and reservations last. Any failed allocation returns .Allocation.

| Order for draw and capture | First failure |
| --- | --- |
| 1. Painter | nil p gives .Bad_Input. Zero state including after destroy gives .Not_Ready. A live binding to the other mode gives .Not_Ready. |
| 2. Scene | nil scene.scene gives .Bad_Input. An uninitialized window, close_after or close_requested gives .Not_Ready. Generation zero gives .Bad_Input before any lower-than-published generation gives .Stale. |
| 3. Geometry | Width, height and nominal scale must be finite and positive. Clear must be finite straight RGBA in [0,1]. Otherwise .Bad_Input. |
| 4a. Capture only | For width then height compute f64 prod = dim * scale. Reject nonfinite or outside [0.5,16384.5) as .Bad_Input before conversion. Take int(math.floor(prod + 0.5)) in f64 arithmetic, ties up, and recheck 1..16384. Checked layout overflow or staging limit exceeded gives .Capacity. |
| 4b. Draw only | Logical dimensions and nominal scale must equal frame.metrics exactly and both metric pixel axes must be in 1..16384 (.Bad_Input). Then apply the ordered native checks below. Use actual pixels without rounding the nominal product. |
| 5. Scale and counts | Failed text.scale_for_target gives .Bad_Input. Too many labels gives .Capacity. Then bridge.project .Closed gives .Not_Ready and .Short_Output gives .Capacity. |
| 6. Labels | Only for nonempty label lists reject either effective scale above 64 as .Bad_Input, even for invisible labels. In slice order check tint, clip and scaled baseline as specified below (.Bad_Input), then finite size in (0,text.MAX_FONT_SIZE], family length at most text.MAX_FAMILY_BYTES, strict family UTF-8 and text.validate_line_text (.Text). Complete this pass before binding. |
| 7. Execution | Stage cold binding, then misses in first occurrence order (line, bitmap, owned key, upload), then capture target, buffer, output, descriptor and command if applicable, composite, then capture blit and completion. Stop at the first error and roll back. |

Draw native checks run before direct cold binding, sprite work or encoding, including on warm draws. Require exclusive unopened, retained-reference window commands and exclusive descriptors as caller preconditions. No status query can establish absence of an open encoder.

1. Require renderer_ready (nonnil renderer, .Ready state, nonnil device, queue and pipeline) or return .Not_Ready. A bound renderer pointer, device or queue mismatch gives .Metal. Missing command_buffer or pass gives .Bad_Input.
2. Require queue device, command device and target device to equal the renderer device. Check queue and command first, including cmd->commandQueue() == renderer.queue and cmd->status() == .NotEnqueued (.Metal). Missing color array, attachment zero or texture gives .Bad_Input. Then check target device (.Metal).
3. Read texture width and height as NS.UInteger. Reject either outside 1..16384 before narrowing (.Bad_Input). Require equality with metric pixels (.Metal). All remaining incompatibilities give .Metal. Require BGRA8Unorm, one sample, ._2D, .RenderTarget usage and storage other than .Memoryless. Require level, slice and depthPlane zero and no resolve texture. Color 1..7, depth and stencil must have neither texture nor resolve texture. Each renderTargetWidth/Height must be zero or match its axis, renderTargetArrayLength at most one and rasterizationRateMap nil.

Map text.Error .None, .Bad_Input, .Allocation, .Not_Ready and .Metal to their namesakes. Map .Invalid_UTF8, .Hard_Break, .Bad_Size, .Too_Large, .Native and .Inconsistent_Ranges to .Text, and .Stale_Scale to .Bad_Input. Reserve .Stale for generation regression. Other painter allocator failures give .Allocation, renderer or Metal setup and encoding failures .Metal, and any non-Completed status or command error after capture wait .GPU. A later window GPU failure belongs to window.Result.

## Shared implementation boundary

Keep one Darwin package with private helpers (`@(private)`). Import ui for values, bridge for projection, metal for renderer/quad storage, text for shaping and composition, window for the Frame and adapter, plus toolchain libraries and internal native bindings. The window import transitively links AppKit but capture must never open a window. Neither public signatures nor client setup require native types. Odin fields are visible by convention, so keep native state behind private backing storage. No application, gputest, reverse dependency or new library. Keep the pinned Raven decoder in replay only.

1. Follow ordered admission above. Capture layout uses checked int arithmetic for stride = 4*w, tight_total = stride*h, aligned_pitch = ((stride+255) div 256)*256 and staging_bytes = aligned_pitch*h. Apply the inclusive 256 MiB (2^28) limit to **staging_bytes**. This bounds tight_total too. For both eager and direct draw binding borrow the renderer pointer through drain, snapshot its device and queue with one +1 retain each before text pipeline creation and release both after pipeline destruction on rollback or teardown. Any failed first direct draw or capture, including encoding or completion failure, leaves Unbound. An adapter draw failure preserves the binding accepted during init.
2. Call `bridge.project` into reserved storage. Capacity counts surviving fills, including its skip rules for malformed or transparent commands. Short output is Capacity, never a prefix. Count every supplied label against max_labels even when invisible. Require finite straight RGBA channels in [0,1] for clear and tint. Premultiply clear RGB by alpha once for the raw attachment clear. Leave fill and text color conversion to their owners.
3. Use exact single-line UTF-8 and requested family (empty selects system UI), point size and tint with `text.line_init` and `text.rasterize`. Honor text's hard-break, size, family, scale and bitmap limits, including validation of clipped labels. Preserve native shaping, fallback, bearings and metrics. No normalization, truncation or replacement. Baseline is the logical pen, top-left origin with y down. Require finite scaled pen components of magnitude below 1e9. Apply text's single snap `floor(pen*effective_scale+0.5)`. Validate finite ui.Rect components and f32 endpoints, reject negative extents, skip zero-area clips. Widen endpoints separately and subtract for metal.Rect. Intersect with target and sprite via text. Each edge maps to `clamp(ceil((edge/logical)*pixels - 0.5),0,pixels)` for half-open coverage. Empty text and zero alpha add no ink.
4. Cache immutable sprites by slot with owned exact text and family bytes, point size, tint and both effective scales. Canonicalize every floating key component from -0.0 to +0.0 before hashing and equality. Compare complete keys including bytes after a hash match. Search both active and newly staged keys. Duplicate labels share one sprite but each keeps its own ordered draw. At most max_labels spare records are needed. Retire displaced slots once per unique owner. Rebuild placement and clip every call. On misses stage fresh keys and sprites in stable spare slots. Destroy temporary lines and bitmaps on every path. Reuse hits without cloning or uploading. Never overwrite storage sampled by earlier frames. On success swap slot indices, free displaced owners and clear the unused tail. On failure drop only new owners. Use the painter allocator for all owned Odin storage, including returned bytes. Check renderer readiness independently and free any owned renderer diagnostic.
5. On unified memory use `text.upload` with fresh shared textures. Its discrete path commits and waits, so on discrete macOS use fresh managed shader-read textures populated by CPU replaceRegion before encoding, copying the same validated Bitmap metadata into text.Sprite. On discrete hardware validate with text.bitmap_validate first. Copy device, bearings and scale even when width or height is zero. In that case publish a ready sprite with nil texture and no texture allocation or upload. Never modify published textures. Reject resource creation failure. This also makes an accepted cache entry independent of whether window later abandons its command. A blit solely on a discardable command would leave a cached texture uninitialized on abandonment.
6. Both wrappers call **one** internal routine using `text.encode_composite` once, with the exact live prefixes, even for clear-only frames. It validates all draws, clears once, emits ordered straight-alpha quads then ordered premultiplied sprites and ends the encoder. No sorting, extra overlay pass or interleaving. Keep all fallible CPU preparation ahead of the pass. Publish draw state only after encoding succeeds. Keep all resources alive through encoding. Constant bytes are copied by Metal and the normal retained-reference commands from window/backend.odin retain bound immutable textures through retirement or abandonment. Releasing an evicted cache reference never recycles its backing memory manually.
7. Only window may attach completion, submit, present, abandon or release the borrowed command and drawable. No draw-path wait, readback or additional command. Return false on error. A proposed frame sequence can repeat after abandonment and is never a completion fence or scene generation. Keep pipeline ownership through window's drain, then destroy sprites, text painter and CPU storage. Never destroy the window renderer.
8. Capture owns a private persistent renderer and text pipeline, a single-sample 2D BGRA8Unorm target with .Private storage, {.RenderTarget} usage and .Tracked hazards, and a .Shared .Tracked readback buffer. Replace the target on pixel extent change and the buffer only when its length is below staging_bytes. Allocate exactly staging_bytes on growth. Stage both replacements until successful publication. Allocate the independent output before commit. Use a fresh descriptor and retained-reference command on that renderer's queue. Append a texture-to-buffer blit **after** the composite encoder ends, on that same command, with checked 256-byte aligned pitch and buffer length. End the blit exactly once. Commit once, wait here only, verify Completed and no error, then copy active row bytes top-down into tightly packed premultiplied BGRA. Return the complete image and publish cache and extent together. Scratch target contents are never public and always cleared on reuse. Drop failed unsubmitted commands without committing. After submitted failure, retire before cleanup and never return stale bytes. Balance every +1, including failed first binding, in reverse order under an autorelease pool. Destroy the owned renderer last.

Surface's producer contract deliberately commits a separate command before presentation. Here both sinks can render directly into their final attachment. Reuse surface's stage-before-swap discipline and tracked resource ownership without introducing a second pass or producer dependency.

## Proof correspondence and replay

This revision addresses R1–R5 in design-review.md. Independent approval of the revised invariant is still required before implementation. The following obligations define acceptance.

Declare `@(private) SCENE_PAINT_TEST_HOOKS :: #config(SCENE_PAINT_TEST_HOOKS, false)`. Put all instrumentation types, state, counters, observation and fault procedures and their call sites inside `when SCENE_PAINT_TEST_HOOKS`. Enable only in explicit test builds. Keep the public window adapter available in every build. Require `#+test` on every scene_paint/*_test.odin file so the deps.py object build excludes tests.

| Independent Lean specification and theorem | Executable comparison in Odin |
| --- | --- |
| Over mathematical integers, a valid layout has axes in 1..16384 and 256 * ceil(4*w/256) * h ≤ 2^28, every in-range 4-byte pixel lies within the tight row and image, and aligned pitch covers a row without signed overflow. Invalid layout yields no sizes. | Compare success, stride, aligned pitch and both byte counts to the checked production layout function used before allocation. Include signed extrema, negative, zero, one, 63/64/65, axis limit ±1 and width 8192 with heights 8191/8192/8193. Reject 4097×16380 despite tight_total fitting. |
| A pair of finite lists fits iff both lengths are within their own budgets. Concatenating tagged indices yields exactly the fills then the labels with stable index order and no gaps. | Compare the production capacity/prefix decision with Lean lengths including zero, exact and one-over independently. Check submitted order separately with actual pixels. Use bridge survivor count, not source count. |
| For valid requests, acceptance requires nonzero generation at least the previous high-water mark. Reject or failed staging preserves the published snapshot. Equal generation can replace size. Repeated acceptance cannot regress. | Compare the actual admission and finish decisions controlling publication, including error class, reuse/replace, resulting generation and extent. Cross first use, same/changed extent, stale/equal/new, failure and success. Include max u64 directly without narrowing through signed ITF. |
| For small exactly representable dyadic clips, power-of-two logical extents and scales 1 and 2, included pixel indices are exactly those with centers in the half-open interval intersected with the target. Empty intersections cover none. | Feed exact fractional fixtures through actual clip conversion and text placement with known covering sprite geometry. Compare visible bounds against independently enumerated Lean centers. Include ties and edges on either side of a center, negative origins, zero width and off-target clips. |

Prove first-failure selection for ordered admission over abstract guard facts and compare exact Error on individual and simultaneous faults through the production decisions. Include zero versus stale generation, mode versus scene, malformed frame versus excess labels and capacity versus invalid text. Native tests establish how concrete inputs produce those facts. For the clip fixtures, power-of-two division keeps (edge/logical)*pixels exact within the chosen mantissa bounds.

Use standalone Lean definitions and proofs, without Odin extraction, assumed conclusions or a second implementation in the test harness. Run `.raven/raven lean prove scene_paint/Contract.lean` with warning and axiom audit, then build its olean in a unique RAVEN_LEAN_OLEAN directory and execute a driver importing that same module. Check required theorem names, row schemas, exact input sets/counts, uniqueness, full consumption and every output field. Odin tests call the production procedures directly. Include NaN, infinity, near-overflow products, tiny scales and rounding thresholds in native tests. Theorems cover mathematical decisions. Arbitrary floating-point rounding, native shaping, GPU safety and driver completion remain outside those proofs.

Write a standalone Quint model with explicit action inputs separate from expected results. Track lifecycle, mode, capacities, published generation/extent, cache reuse, output ownership and last error. Use small concrete scenes. Model init, draw/capture, changed labels, resize, injected rejection, release, destroy and reinit. Include successful and rejected transitions in step. Assert no publication on error, monotonicity within a lifetime, output independence, and no use before init or after destroy. Keep previous-state witnesses for transition properties. A successful direct draw publishes and sets pending. While pending the fixture owner must next submit or abandon the command. Submit clears pending and increments in_flight. Abandon drops the command, clears pending and preserves publication. A rejected draw drops its fixture command immediately. Allow multiple submissions before drain. Count in_flight as submitted commands still held for verified retirement, even if hardware has finished early. Drain with no pending command waits, verifies every completion, releases the owner records and sets in_flight to zero. Only enable destroy with no pending or in_flight work. Capture waits internally and never increments the draw counters. Any failed cold operation leaves mode Unbound with no published extent, generation or sprites.

Compare after each step the tuple `(live, mode, max_quads, max_labels, generation, pixel_w, pixel_h, ordered_unique_keys, hits, misses, outputs, last_error, pending, in_flight, submitted, abandoned, retired)`. Use zero defaults for absent painter fields and Unbound for absent mode. Represent keys by exact fixture identities including effective scales in first-use order. Count hits and misses per step at actual lookups, including staged hits and work before failure. Use a bounded set of output slots, capture into free slots only, and compare ownership, dimensions, stride and format per slot. Preserve and recheck the initial byte copy of each held output independently until release. Use .None on owner-only and void actions. Observe pending and cumulative draw counts from the fixture owner, counting abandonment only of successful encodings. Require submitted = retired + in_flight throughout a trace. Compare release and teardown effects separately.

* Typecheck the spec. Use standalone `quint test` with `--backend rust --seed 12345 --max-samples 1 --out-itf` for every named directed run and `quint run` with `--backend rust --invariant safe --max-samples 100 --n-traces 100 --max-steps 60 --seed 12345 --out-itf` for random witnesses. Give each set a fresh directory and unique file pattern. Require every directed name, all random traces, nontrivial lengths and action/outcome coverage. Retain originals and record both seeds in the manifest.
* Replay every file in both modes from a separate Odin package using vendor/raven/quint-odin. Decode strictly, reject unknown actions and malformed rows, dispatch only action inputs and fault sites. Invoke real init, capture, release and destroy. For draw use real Metal fixture frames with an owner that submits and drains successful commands or abandons them, separately from the native-free consumer. Observe actual errors, owned outputs, production state and effect counts after every step including init. Test-only hooks may observe or fail at a real acquisition site. Never assign expected post-state, implement a shadow transition or skip rejected steps. Keep each decoded Trace at a stable address until destroy_trace. Abandon any pending command, drain, release held outputs and tear down every trace even if it ends live.
* Require directed witnesses for failed and double init, empty and at-limit calls, each overflow, stale after success, equality redraw, same-generation changed label, resize failure then old-size retry, mode conflict, draw abandonment then reuse, two submissions then drain, cold draw and capture failures followed by opposite-mode success, output held across destroy, double release, reinit and allocation failure. Gate coverage by observed counts per named branch. Keep negative ITF fixtures distinct from valid rejection traces.

## Native acceptance

1. Build and run `scene_paint/consumer` as a genuine external import with instrumentation disabled. Compile the documented usage. Exercise both sinks without client imports of Metal, AppKit, gpu, gputest or native setup, release, pass fields or readback. Require separate compile-fail probes for private helpers and backing types, the private flag and every disabled instrumentation symbol. Check the intended visibility or missing-symbol diagnostic against an otherwise compiling external import. Run the package-design deps.py helper for scene_paint and consumer, require ui, bridge, text, metal and window, forbid gputest in production, inspect direct imports and linked libraries separately. Distinguish test-only dependencies from the release closure.
2. Use actual completed capture bytes. At 1x and 2x compare identical clear/fills with labels off, each label alone and both on. Use Latin and Japanese ink, distinct tints, a clip cutting through glyphs, fractional origins and edges, and overlapping translucent fills. Compare every BGRA channel outside the independent center mask exactly. Require changed pixels inside **each** mask, clipped-away ink demonstrated by a wider control, expected tint dominance and alpha, and differences in the overlap when order reverses. Check known clear and source-over samples within one byte of expected rounding, transparent clear, row orientation, dimensions and stride. Save raw paired images, dimensions, hashes, sample coordinates and diff counts. No screenshots, synthetic image substitutes or hashes alone.
3. Repeat a fixed scene at least 100 times byte-for-byte. Exercise changing same-length bytes in place, family, size, tint, baseline, clip, generation and scale independently. Resize small/large/small and recover original bytes while old outputs remain readable. Cover empty labels, zero clip, clear only, offscreen labels, staged versus committed changes and stale calls. Test ui.window_pick at left/top and exact right/bottom for Ordinary and Overlay, clipped targets, blocker and decoration before and after paint. Distinguish inclusive hit edges from half-open pixel coverage.
4. Sweep a failing allocator across init, cache misses, text and output allocations until success. Inject native acquisition, encoder, blit and completion failures. Verify no stale outputs, balanced acquisitions and releases, unchanged publication, successful retry, cold rollback and cleanup after partial work. Include wrong renderer and target, invalid last label, malformed UTF-8, hard break, nonfinite input, undersized capacities and batch boundaries. Keep multiple submissions outstanding while changing sprites. Read back each fixture target after drain against its own expected image. Test abandonment before submission. Count encoding, submission, wait and retirement at their actual sites.
   * Exercise rejected adapter init followed by actual close dispatch for nil context/painter, dead, draw-bound and capture-bound painters, missing draw, unready renderer, failed pipeline and false on_init. Verify callback order, zero on_close for rejection, balanced snapshot retains and continued usability of each previously live painter. Check successful init followed by startup failure still closes exactly once.
   * Cover every admission row, numeric limit and native compatibility check, using production guard helpers for impossible native extents. Assert no cold acquisitions on preflight rejection. Include effective scales 64 and just above with and without labels, empty bitmaps, signed-zero keys, duplicate keys with distinct placements, and buffer growth, shrink reuse and failed resize. Record device memory architecture and explicitly flag unexercised hardware paths.
5. This smoke shows a window, so `mise run test:scene-paint` does not reach it: run it with `mise run smoke:scene-paint` (`check.py --smoke`), which the full `test` task also depends on. Run a small separate foreground smoke executable with `activate = false`, no app activation, input injection or focus requests. Use the real window backend and adapter. Record frontmostApplication PID before launch, repeatedly while live and after exit. Synchronize with a flushed marker after the first submitted frame and require a matching live PID sample acknowledged before requesting close. Fail on missing samples or any PID change. A test-only observer inside the smoke executable must also assert NSApp.isActive == false on every live draw. Keep AppKit observation separate from the native-free consumer. The backend calls makeKeyAndOrderFront even when activation is disabled, so the flag alone is insufficient evidence. Request display for several redraws, then request close on a later callback after the earlier frames have submitted. Closing inside draw abandons that particular frame. Require Requested, one on_close recorded through Host.user, successful window.result_ok, settled and submitted = finished = completed ≥ 3 with zero failures, and an external hard timeout. Fail on early exit or missing completion. This establishes execution. Visibility remains unverified.
6. Benchmark uninstrumented speed builds after warmup, separately recording draw CPU time and end-to-end synchronous capture time. Report machine, scale, dimensions, counts, iterations, median and p95 for unchanged scenes and changing labels. In a separate counted run require no pipeline rebuilds, fresh sprite uploads or painter scratch allocations on unchanged warm frames, no window waits and one independently owned pixel allocation per capture. Include cold setup separately.

## Verification gate and handoff

From the root run `mise exec -- python -B scene_paint/check.py`. The coordinator supplies the local CLI built by `mise run build:raven` and owns build tasks and full-suite runs. Never recurse into mise run test. Verify pinned tools and Darwin. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME, isolate TMPDIR/TMP/TEMP in `mktemp -d "$root/run.XXXXXXXX"`, and remove only that run. Keep binaries, traces, logs, oracle rows and mutation copies under a fresh `.raven/scene-paint-check.XXXXXXXX/`.

Run foreground checks through terminal exit. In both debug (`-debug -o:none`) and speed (`-o:speed`) use `-vet`, Metal validation, `-define:ODIN_TEST_TRACK_MEMORY=true`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and one test thread. Track standalone executable allocations separately. Require complete test inventories, zero skips, no leak/bad-memory or validation diagnostics, successful proofs, oracle comparisons, replay counts, real pixel evidence, smoke and benchmark results. Log argv, versions, seed, full stdout/stderr, absolute log path, final exit status and completion marker for each command and overall manifest. Fail on timeouts, missing tools, truncated logs, unexpected exits or missing evidence. At startup write `.raven/scene-paint-check.log` with the absolute run directory, manifest path and running status. Index each individual log there or in that manifest. Finalize with the same run identity, final exit status and completion marker only after all launched processes exit. On retry first inspect that index, manifest and individual logs. Treat a missing or incomplete record as missing evidence.

Only after a clean unmodified baseline, mutate isolated copies one change at a time. Require exactly one matched edit and a successful mutant build for runtime controls. Break a theorem, alter a layout guard, admit stale generations, publish on failed resize, widen a fractional clip, omit/reverse labels, bypass a cache key, corrupt an ITF expectation and leak an owned allocation. Require the corresponding proof, oracle, replay, pixel or allocator check to fail with the intended diagnostic. Unrelated errors, crashes, timeouts and surviving controls fail the gate. Verify original source hashes afterward. Report missing evidence explicitly.

This document proposes the contract for review. No implementation or verification result is asserted here.
