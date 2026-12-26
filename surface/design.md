# Offscreen production and 1:1 composition

The producer must survive abandonment of the window frame. Give it a fresh command on the renderer's serial queue, commit it first, then draw its texture into the borrowed window pass on that same queue. Queue order and tracked resources carry the dependency. There is no rendering wait, CPU staging, blit, intermediate image or new queue.

## Boundary

One Darwin-only Odin package, `surface`, owns the texture, producer encoding and fullscreen pipeline. Use `../gpu` for borrowed handle types and existing pass operations, and `../metal` for the renderer contract and `PIXEL_FORMAT`. Keep Foundation and Metal implementation calls here. Mark package-level helpers `@(private)`. Odin exposes fields of exported structs. Treat Compositor, Target and Producer fields as internal by convention. Consumers may zero-initialize storage and must otherwise use operations exclusively. No window import is needed to accept its command, pass and pixel dimensions. This keeps AppKit out of the offscreen consumer. No reverse imports, application imports, images, scene, document, scheduling or retirement logic. Replay alone imports the pinned Raven decoder. No new dependencies or edits to sibling packages.

The reference is `.raven/surface-reference/odin/reader_window/`. The coordinator changes the application. This is the proposed replacement map.

| Frozen operation | Caller action |
| --- | --- |
| `host_make_pipeline`, native teardown | Initialize one compositor from the ready renderer. Destroy each target and then the compositor after drain. Remove the app shader and pipeline. |
| `host_target` | Keep caller-owned zero-initialized Target storage. Call ensure with actual pixel dimensions. Query size for resize assertions. |
| `fx_produce` | Begin, paint with borrowed handles, end and attach, submit with the returned command, commit immediately on acceptance. |
| `fx_present` | Pass the current frame's command, pass, pixel size and distinct presentation handler to composite. |
| `smoke_sample` | After successful producer completion, use probe for each captured coordinate. Mark sampled only if every requested read succeeds. |
| `use_completed`, suspended clear | Use gpu.completed in the existing block and gpu.encode_quads with an empty batch and gpu.Clear_Color for the existing clear-only path. |

The app keeps its choice of background, painter, completion mailboxes, capture timing, visibility and reuse decisions. It needs no Metal selectors, casts to native handler types, shader source, texture descriptor or release calls. The independent external test fixture can use native APIs to act as the window owner and inspect effects.

## Public contract

Proposed Odin signatures below omit package qualifiers on surface types. Size is `[2]int` in pixels, Clear is `[4]f64` in RGBA order and Pixel is `[4]u8` in BGRA order. Completion aliases `NS.Block` with the existing command-completed ABI. Errors are values with a zero success case and distinguish invalid arguments, invalid use, unavailable renderer, incompatible target/pass, allocation, compilation and encoding failure. No owned diagnostic strings.

```odin
init       :: proc(c: ^Compositor, r: ^gpu.Renderer) -> Error
destroy    :: proc(c: ^Compositor)
ensure     :: proc(c: ^Compositor, t: ^Target, size: Size) -> Error
size_of_target :: proc(t: ^Target) -> Size
release    :: proc(t: ^Target)
begin      :: proc(c: ^Compositor, t: ^Target, clear: Clear, p: ^Producer) ->
                 (encoder: ^gpu.Encoder, texture: ^gpu.Target, err: Error)
end_attach :: proc(p: ^Producer, done: ^Completion) -> (cmd: ^gpu.Command, err: Error)
discard    :: proc(p: ^Producer)
commit     :: proc(p: ^Producer)
composite  :: proc(c: ^Compositor, t: ^Target, cmd: ^gpu.Command,
                   pass: ^gpu.Pass, size: Size, done: ^Completion) -> Error
probe      :: proc(t: ^Target, x, y: int) -> (Pixel, Error)
```

Caller storage is stable, zeroed before first use, single-owner and never copied while live. No per-frame Odin heap allocation. All entry points run serialized on the renderer owner's thread, on the main thread inside window hooks. No reentry on live handles. Use a surrounding autorelease pool through begin and commit or discard, as in the draw hook. Never return an autoreleased command or encoder from a shorter internal pool. Use `NS.scoped_autoreleasepool()` inside each of init, ensure and composite. This drains temporary descriptors even outside draw hooks. Only owned native references escape these scopes.

* **Compositor.** Borrow stable renderer storage through teardown. Require the renderer to remain ready and unchanged. Snapshot its device and queue at init and retain each once to prevent address recycling even on premature renderer teardown. Balance both retains on rollback or destroy. Reject nil, double initialization or missing resources. Compile the embedded surface/composite.metal once per instance. Release the source string, library, both functions and descriptor on all applicable exits, including partial lookup. Publish only a complete pipeline (+1) with a fresh nonzero `id: u64`. Reserve IDs with an atomic compare-and-exchange increment of a process-wide high-water mark. Fail and unwind at exhaustion without wrapping. Never reset that counter on destroy. A failed fresh init leaves empty storage. Destroy releases the pipeline and snapshots once and zeros storage including id, without consulting or destroying the renderer. After drain, destroy may leave a Target allocated. It becomes stale and remains independently releasable.
* **Target.** Publish `owner: ^Compositor` and `owner_id: u64` with the texture. In ensure, begin and composite first require a nonnil compositor, nonzero id, live pipeline and `c.renderer != nil && gpu.ready(c.renderer) && c.renderer.device == c.device && c.renderer.queue == c.queue`. For an allocated target require `t.owner == c && t.owner_id == c.id && t.tex->device() == c.device` before any reuse or resize. Only ensure accepts empty target storage. Reject nil target pointers. Keep owner storage addressable through target release. A stale target permits only size queries and release, neither of which dereferences the owner. Both `size_of_target(nil)` and empty size return `{0, 0}`. Check dimensions before unsigned conversion or descriptor creation. Reuse the identical texture on an exact match. Otherwise allocate a tracked, shared, nonmipmapped, single-sample 2D BGRA8Unorm texture with RenderTarget and ShaderRead usage and explicit `td->setHazardTrackingMode(.Tracked)`. Publish the new +1 and dimensions together before releasing the old +1. Unlike the frozen release-first path, invalid input or allocation failure preserves the previous texture and size. Propagate failure even when old contents exist. No fallback to stale pixels. Release clears all fields. Both destruction operations tolerate nil and repeated cleanup.
* **Producer.** Require an empty output, compatible live target and finite clear channels in [0,1]. Create a clear/store pass over level zero, a fresh retained-references command from the borrowed queue and a full-size encoder with viewport and scissor. Use gpu.begin_overlay/end_overlay for encoder setup and ending where compatible with the clear descriptor. Publish only after complete success. Borrowed encoder and texture go straight to the painter. It must finish synchronously without ending the encoder, retaining handles or submitting. No independent command access until encoding ends.
* **Completion.** Completion is an untyped `NS.Block` alias. The caller must supply a nonnil block created with `NS.Block_createLocalWithParam` matching `proc "c" (rawptr, ^gpu.Command)`. Surface cannot validate the ABI. Use gpu.on_complete. Metal copies the block, the caller owns the original and the stable captured storage. Keep both through the last possible callback or confirmed abandonment. Metal also delivers a completion handler while disposing of a command that was never submitted, so surface never attaches the caller block directly: it attaches a guard that holds its own reference to the block, forwards only a command in the Completed or Error state, and releases the reference on that single delivery. A submitted command therefore calls the caller exactly once, on success or error, and an abandoned one never does. The callback uses a valid Odin context and gpu.completed, publishes success only for Completed and treats every other terminal result as failure. Publish with release semantics as the last shared access. Consume with acquire semantics. Never capture a draw-stack pointer, mutate surface state or call AppKit there. Completion can precede return from commit. Prepare callback storage before attachment and keep independent producer and presentation results.

### Irreversible boundary

Use one Producer with internal command and encoder fields. Derive empty (neither), painting (both) and prepared (command only, handler attached) from those handles. No parallel lifecycle ledger. Begin on a busy producer fails unchanged. A failed fresh begin returns nil borrows and cleans partial acquisitions. End_attach requires painting and a nonnil block, ends exactly once, attaches before returning the very same borrowed command, and leaves it unsubmitted. Invalid calls fail unchanged with nil output. If attachment fails after ending, drop the command and clear the producer. Discard ends any open encoder once and forgets the unsubmitted command, including an already attached handler, whose guard stays silent. Empty discard is harmless. Never manually release autoreleased handles.

Coordinator sequence after successful ensure, illustrated with the frozen painter interface

```odin
enc, tex, err := surface.begin(c, target, background, &p)
if err != .None {return false}
encoded, _ := rd.ticket_encode(t, enc, tex)
if encoded != .None {surface.discard(&p); return false}
cmd, finish_err := surface.end_attach(&p, produced)
if finish_err != .None {surface.discard(&p); return false}
if smoke {smoke_capture(h, slot, t)}
if rd.ticket_submit(t, cmd) != .None {surface.discard(&p); return false}
surface.commit(&p)
return true
```

Commit has a strict precondition of one exclusively held prepared producer. It issues exactly one native commit and clears the handles. No status query, allocation, validation failure, callback installation, wait or error return between acceptance and submission. A consumed producer cannot be submitted again. Never call commit on invalid storage. Test misuse of checked operations separately. Before acceptance the app can abort its work after discard. After acceptance no presentation failure can undo production.

### Borrowed destination

Validate the owner and source as above. Require a nonnil command, pass and handler. The owner guarantees no active encoder and no hidden storage alias. Perform all checks before opening the pass. Preserve the descriptor and its load action.

1. Require color attachment zero with nonnil texture `dest`, `level() == 0`, `slice() == 0`, `depthPlane() == 0`, `storeAction() == .Store` and `resolveTexture() == nil`. Check only color slots `1..<8` for extras. Require nil textures there and on depthAttachment and stencilAttachment. Lazy getter creation of empty descriptors is harmless.
2. Read raw_w and raw_h from dest as NS.UInteger. Require `raw_w <= NS.UInteger(MAX_DIM) && raw_h <= NS.UInteger(MAX_DIM)` before any conversion to int, including inside gpu.check_overlay. Run the signed composition decision on source, supplied size and converted actual dimensions. Require renderTargetWidth and renderTargetHeight each zero or equal to the respective raw dimension, `renderTargetArrayLength() <= 1` and `rasterizationRateMap() == nil`.
3. Require `cmd->commandQueue() == c.queue` and success from gpu.check_overlay for a NotEnqueued command and destination on the same device, 2D BGRA8Unorm, one sample, RenderTarget usage and non-memoryless storage. Reject `dest == src`, any ancestor along parentTexture() equal to src, or `dest->rootResource() == (^MTL.Resource)(src)`. Accept framebuffer-only and IOSurface-backed MTKView destinations. Never require ShaderRead or shared storage there.

Use the frozen fullscreen triangle vertices (-1,-1), (3,-1), (-1,3), sample count one, blending explicitly disabled and all channels writable. Set full pixel viewport, bind source at fragment texture zero and draw three vertices once. Preserve `tex.read(min(uint2(in.position.xy), uint2(width-1,height-1)))`. No sampler, scaling, Y inversion, color conversion, premultiplication or alpha substitution. End once and attach presentation completion to the borrowed command. Return success only after attachment. On failure tell the owner to abandon the frame. Never enqueue, present, commit, retain for later or release the window command or drawable.

As in window/backend.odin and window/session.odin, even a successfully encoded frame may be dropped on stop, deferral or attach failure. An abandoned command has no completion reaching the caller: the guard drops the delivery Metal makes on disposal. A handler the owner attaches itself has no such guard. The owner establishes submission or abandonment from its own window accounting. A committed producer still needs its own completion. Queue ordering permits composition immediately after producer commit. The caller must establish terminal completion of every submitted reader and writer and exclude all live borrows before overwrite, resize, release or destruction. If drain is uncertain, keep resources and callback storage alive. Surface never infers reuse safety from queue order or aggregate completion counts.

Probe is an explicit diagnostic exception to the rendering path. Require successful producer completion observed by the caller, no concurrent writer and a live shared target. Reject nil or empty storage first. Check the same compositor and target identity predicates via t.owner before reading. A pending read-only presentation does not authorize reuse. Check signed coordinates before conversion, read a single 1×1×1 region at (x,y,0), level zero, four bytes per row into a local Pixel. Return zero plus error for invalid geometry or empty storage without a native read. No implicit synchronization or whole-texture copy.

## Verification contract for the implementation

Run `mise exec -- python3 -B surface/check.py` from the repository root. The following gates are required work for implementation. This design makes no passing verification claim.

### Geometry and correspondence

Use a conservative surface dimension limit of `MAX_DIM = 16384` per axis on the macOS path. This is a descriptor guard, never a promise that allocation succeeds. No area multiplication is needed in production. Define pure signed integer decisions in surface/Geometry.lean and use the corresponding single production helpers directly in ensure, composite and probe.

| Decision | Lean theorem obligations |
| --- | --- |
| extent and resize | Accept iff both dimensions are in 1…16,384. Reject invalid requests before equality. For a valid request reuse iff live and equal on both axes, otherwise allocate. |
| composition | Accept geometry iff source is valid and source, requested size and actual attachment agree pairwise. Derive positive destination, safe subtraction of one, and identity of the shader clamp for every in-bounds integer destination pixel. |
| probe | Accept iff extent is valid and 0 ≤ x < width and 0 ≤ y < height. Derive nonnegative representable origins and x+1 ≤ width, y+1 ≤ height without evaluating unchecked additions in Odin. |

Use Lean Int, explicit equivalences to the specifications and the same executable definitions for expected outputs. Run `.raven/raven lean prove surface/Geometry.lean` with the local CLI built by `mise run build:raven`. Require warnings-as-errors and the pinned axiom audit. Keep `surface/Geometry.lean` pure, without main, IO or external implementations.

Set RAVEN_LEAN_OLEAN to a fresh absolute run subdirectory and LEAN_PATH to that directory for the proof and driver. Raven prove deletes its private scratch modules. After proof, run `.raven/raven lean olean surface/Geometry.lean` to publish the audited module there. Put `import surface.Geometry` and IO only in `surface/GeometryDriver.lean`. Run `lean -DwarningAsError=true --run surface/GeometryDriver.lean` to emit keyed decision rows from those definitions. Capture stdout separately from diagnostics.

Pass the absolute file path via `SURFACE_GEOMETRY_ORACLE` to both Odin test builds. Fail inside the test on unset, unreadable, empty or malformed input. Independently enumerate the expected input keys in Odin. Compare each against the actual Odin helpers in package tests, with independent native calls exercising the guards. No Python reimplementation as oracle. Require exact keys, counts, inputs and outputs, including every width and height in 0…5 with x and y from −1 through the corresponding dimension plus one, absent/live, swapped and one-axis mismatches, min/max signed int, −1, 0, 1, odd sizes and limit−1/limit/limit+1. Exercise extremes without huge allocations. Reject duplicates, omissions and extra rows.

Proof covers integer decisions. GPU rasterization, floating-point conversion, native lifetime and caller synchronization need separate evidence.

### Transition replay

Model local ownership in surface/producer.qnt. Cover create/fail, ensure/reuse/resize/rollback, begin, end_attach, discard, valid commit, release and destroy. Track prior and resulting size, readiness, producer phase, outcome and effects (allocation/replacement, encoder ends, attachments and commits). Invariants include no prepared command without an attachment, no commit on discard, no double end, unchanged target on failed resize and balanced ownership after cleanup.

Guard ensure, release and destroy with `producer == Empty`. Commit requires Prepared. Model a nil handler as unchanged Painting, and an injected post-end failure before native attachment as one end, zero attachments, zero commits and return to Empty. Destroy with a live target clears compositor readiness and leaves the allocation stale. Increment a logical generation on each successful init and retain the target generation until release. Compare generation equality using actual instance IDs, independent of the global counter offset. Reject stale use even after reinit. Model completion as an environment precondition for reuse. Keep app and window state out.

Use `.raven/raven quint check surface/producer.qnt`, `quint test surface/producer.qnt --backend rust --out-itf "$out/{test}.itf.json"` and `.raven/raven quint simulate surface/producer.qnt safe 100 60 12345` (pinned CLI uses Rust). Record the fresh trace directory reported by Raven. Require named directed traces for success and reuse, changed extent and rollback, painter rejection, discard after attachment, post-end attachment failure, repeated invalid transitions, destroy with surviving target and teardown/reinit. Include traces ending in Painting and Prepared. Require exactly 100 random traces and replay every file in both builds.

The separate surface/replay package decodes strict ITF with vendor/raven/quint-odin. Drive production operations from actions and arguments alone, including explicit failure inputs. Compare initial state and every subsequent column. Observe actual resource identities, handler counts and native effects through test-only instrumentation at acquisition and effect sites.

Expose hooks from regular package files only under `when #config(SURFACE_TEST_HOOKS, false)`. Use `-define:SURFACE_TEST_HOOKS=true` for odin test surface and the separate replay executable, including a pre-attachment failure switch. Mark every `surface/*_test.odin` with `#+test`. Keep hooks disabled for deps.py and the external consumer. Never restore expected state or maintain a second production transition engine.

Use one outer autorelease pool per trace spanning all steps, with stable handler storage. Never drain a pool containing a live producer between steps. Wait for committed commands and observe callbacks in the harness before dependent operations. After the last comparison, including on early failure, always discard(&p), drain any committed work, release(&t), destroy(&c), then drain the trace pool before checking memory tracking. Keep callback storage through drain and pool disposal, and check the mailbox only after the trace pool disposed of every abandoned command (observed through `hooks_disposed`). Check balanced resources separately from the last modeled state. A failed drain is fatal and forbids unsafe reclamation. Reject malformed traces, missing actions, empty coverage and any mismatch.

### Native and consumer gates

1. Use Odin dev-2026-12 on macOS. Run package tests and a separate importing Odin consumer, plus replay, with `-vet` under both `-o:none` and `-o:speed`. Set `MTL_DEBUG_LAYER=1` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, including `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` for Odin tests. Check memory tracking in standalone runners. Require real renderer initialization and shader compilation. Missing Metal, validation diagnostics, skips, zero executed tests or timeouts fail.
2. Mirror the frozen gpu_test.odin rig with a distinct shared destination cleared to magenta. Use a borrowed painter with a known asymmetric pixel pattern, four distinct corners, edge markers, interior, transparent nonzero RGB and partial alpha. Use an unblended test painter or exact clear colors for alpha cases. Compare all BGRA bytes independently at source and destination against fixture expectations and check probe results. Include 1×1, 1×N, N×1, 3×5, 257×129, a repeat, width-only and height-only changes, growth and shrink. Verify texture identity on reuse and preserved old pixels after failed resize. Exercise last valid pixels and every excluded edge. Include a real framebuffer-only drawable in coordinator window smoke, with readback confined to shared targets.
3. Simulate acceptance and rejection with the borrowed producer command. Assert attachment precedes submission, another painter handler can coexist, commit occurs once, and presentation leaves its command NotEnqueued until the fixture submits. Commit producer then encode presentation without an intervening wait. Require independent exactly-once terminal success for both. Drop an open producer, a prepared producer and a successfully encoded window command separately. Drain pools and a subsequent same-queue fence in tests only. Check zero callbacks for abandoned work, completed producer despite abandoned presentation, unchanged destination on abandonment and successful subsequent reuse. In the harness only, after waitUntilCompleted() allow at most 500 ms by monotonic clock for each expected callback. Report `missing producer callback` or `missing presentation callback` and fail on late or duplicate callbacks.
4. Reject nil, empty, busy, destroyed and foreign handles, missing blocks, invalid clear channels including NaN/infinity, bad sizes, source/destination alias, mismatched pass geometry/format/sample count and wrong queue or already submitted command before unsafe encoding. Test each pass predicate independently before encoder creation, including a same-format source view, slot 7, depth, stencil, nondefault render area and allowed zero defaults. Exercise the raw conversion guard with synthetic unsigned extremes. After drain, destroy and reinitialize the same compositor address with the same and then a different renderer while keeping an old target. Require same-size ensure, resize, begin, composite and probe to fail without effects until release. Separately tear down and reinitialize renderer storage under a live compositor and require snapshot rejection. Exercise failures at each acquisition including pipeline functions, texture, descriptor, command and encoder. Check zero leaked +1 references, balanced ends, repeat cleanup and successful retry. Never deliberately submit invalid native work.
5. Use `.agents/skills/odin-package-design/scripts/deps.py` via mise on surface and the external consumer with `--require gpu --require metal --forbid window --forbid bridge --forbid ui --forbid images` and require surface in the consumer. Capture a separate consumer build with `-export-dependencies:json` and `-export-dependencies-file:<run>/consumer.json`. Resolve source_files to canonical parent directories relative to the checkout for local files. Require exact `Path("surface")` membership because deps.py accepts descendants including surface/consumer. Require the local set to equal {surface/consumer, surface, gpu, metal} and exclude test files. For surface alone omit surface/consumer. In both builds reject app paths and unexpected external sources and inspect direct imports. Inspect linked consumer libraries with `otool -L`. Compare gpu and metal closure before and after for reverse edges. Require separate compile failures naming a private helper and a disabled hook when referenced by an importing fixture. Coordinator runs the migrated host GPU tests and smoke, checks frame timings and confirms removal of the five frozen native paths.

### Evidence and negative controls

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP, cleaning only that run on exit. Keep binaries, traces, mutation copies and complete logs in unique .raven directories. Run synchronously through terminal exit. Record command, tool versions, seed, artifact paths, expected and actual exit status, full stdout/stderr log path and per-gate counts in a manifest. Print the final status and manifest path. Missing or truncated evidence fails.

Require a passing unmodified baseline first. Run each targeted check on an unchanged copy with the same build flags, selection and fixtures before applying its mutation. For each control copy surface into `.raven/<run>/mut/<case>/surface/` and symlink sibling gpu, metal and vendor directories to their absolute checkout sources. Build the copy with fresh outputs. Keep baseline oracles and traces fixed except for explicitly corrupted private copies. Require each mutation to apply exactly once and compile where applicable.

| Single change | Required failure |
| --- | --- |
| Replace probe helper `x < w` with `x <= w` | Oracle mismatch at x = w in the pure helper test. Run this test in isolation to avoid an invalid native read. |
| Remove requested-height equality from the composition helper | Oracle mismatch for a height-only mismatch |
| Replace shader read y with hi.y − y after clamping | Wrong asymmetric corner BGRA |
| Force shader output alpha to one | Wrong transparent pixel alpha |
| Skip producer handler registration while reporting success | `missing producer callback` within the bounded observation check |
| Increment one valid ITF end count | Replay mismatch naming step and ends |
| Remove one required directed trace or delete one oracle row in separate runs | Missing trace name or missing oracle key respectively |

A build error, unrelated crash or timeout cannot satisfy a negative control. Leave the original checkout untouched and rerun the clean gates after controls.
