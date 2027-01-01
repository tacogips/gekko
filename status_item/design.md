# macOS status items

Design for independent review, before implementation. Review the invariant, failure boundaries and evidence below. Record objections in `status_item/design-review.md` and resolve each against the revised design before building. This document makes no verification claim.

## Invariant

At each public operation boundary a slot is either vacant with no owned graph or pending events, or owns one committed snapshot with a registered NSStatusItem or an unpublished standalone NSButton. Its host, menu, action routes and any popover content describe the same revision. Each queued event belongs to that revision and names exactly one enabled action. During preparation only the old snapshot is committed. During publication or retirement no action can enter the slot. No native object can keep an Odin caller address alive.

A successful replacement preserves the handle, advances the revision and invalidates all old routes and queued events, even for identical content. A rejected replacement preserves the entire committed state including FIFO order, overflow indication, native object identities and ability to invoke the old menu. Detach invalidates the handle before releasing anything. Reusing a slot cannot revive a handle or route. Delivery transfers a value once, before entering any client code. A delivered value is historical and carries no authority to invoke an action later.

## Package and interface

Use Odin dev-2026-12. Put the portable production decisions in `status_item/state` with base/core only. This lets replay import the same transitions without loading AppKit. The macOS package `status_item` imports state, Foundation, AppKit and the Objective-C runtime. Expose value aliases where needed. Keep registry, classes, selectors, ivars, ownership helpers and native test seams package-private. No dependency on window, UI, Metal, clients or verification tools. Follow the typed methods, main-thread preflight and C context restoration in `window/appkit.odin`, `backend.odin` and `classes.odin`. Window's activation, delegate and loop ownership do not transfer here.

### Public surface

The following is signature notation. Define portable values in state and re-export aliases from the facade. All results default to zero payloads on error. No client supplies a slot to attach.

```odin
MAX_SLOTS :: 16
Icon :: struct { width, height: u32, scale: f64, pixels: []u8, template: bool }
Image_Pair :: struct { one, two: Icon }
Row_Kind :: enum { Action, Separator }
Row :: struct { kind: Row_Kind, id: u64, title: string, enabled, checked: bool, images: Image_Pair, keep_open: bool }
Section :: struct { rows: []Row }
Spec :: struct { title, tooltip: string, icon: Icon, sections: []Section, images: Image_Pair, popover: bool, primary_action_id: u64 }
Handle :: struct { slot: u32, lifetime: u64 }
Event :: struct { handle: Handle, revision, id: u64 }
Result :: enum {
    Ok, Wrong_Thread, Busy, Invalid_Handle, Bad_Input, Capacity,
    Serial_Exhausted, Native_Failure, Missing_App, Existing_App,
    Not_Owner, Running, Empty,
}
Pump_Status :: enum { Idle, Dispatched }
attach :: proc(spec: Spec) -> (Handle, Result)
attach_unattended :: proc(spec: Spec) -> (Handle, Result)
update :: proc(h: Handle, spec: Spec) -> Result
detach :: proc(h: Handle) -> Result
poll :: proc(h: Handle) -> (Event, Result)
take_overflow :: proc(h: Handle) -> (bool, Result)
dispatch_one :: proc(h: Handle, callback: proc(Event, rawptr), user: rawptr) -> Result
begin_accessory :: proc() -> Result
pump_once :: proc(timeout_ms: int) -> (Pump_Status, Result)
```

### Validation and outcomes

First failing check wins. Every facade operation tests Wrong_Thread, then Busy by the matrix below, then its row left to right, otherwise Ok. A valid handle requires `lifetime != 0 && slot < MAX_SLOTS` before indexing, then a live slot with equal lifetime. Repeated detach is Invalid_Handle. Every spec violation including per-item limits is Bad_Input.

| Operation | Remaining errors in order |
| --- | --- |
| attach | Missing_App, Capacity (all live), Serial_Exhausted (every vacancy exhausted), Bad_Input, Native_Failure |
| update | Invalid_Handle, Serial_Exhausted, Bad_Input, Native_Failure |
| detach, take_overflow | Invalid_Handle |
| poll | Invalid_Handle, Empty |
| dispatch_one | Invalid_Handle, Bad_Input (nil callback), Empty |
| begin_accessory | Existing_App, Native_Failure |
| pump_once | Not_Owner (no successful startup or different singleton), Running (isRunning), Bad_Input (timeout), Native_Failure (deadline setup) |

For example, a busy attach with no app returns Busy. A bad spec cannot mask a full registry or invalid update handle. A nil callback on an invalid handle returns Invalid_Handle. Nil user is allowed. Failed attach returns a zero handle and leaves no registration. Pump status is meaningful only with Ok.

- `Spec` supplies title, tooltip, optional Icon and ordered sections of rows. An action row has a nonzero caller-chosen u64 ID unique across sections, nonempty title, enabled and checked bits. Labels may repeat. Reordering or relabeling preserves the caller's ID. Checks are display state and never toggle implicitly. An explicit separator has zero ID, empty title and both bits clear. Insert one separator between sections. Reject unknown kinds. Validate each section independently before joining. Reject empty sections and leading, trailing or consecutive separators within each, including separator-only sections. Zero sections calls `statusItem->setMenu(nil)` and leaves nil menu and target. Disable NSMenu auto-enabling. Use native separator items without targets.
- Allow 16 live slots, 16 sections per item, 128 total rendered rows including inserted separators, 1024 UTF-8 bytes per string and 32 queued events per slot. Check counts before indexing or summing, validate UTF-8 and reject embedded NUL. Empty tooltip clears to nil. Empty title clears to an empty NSString. Image absence clears to nil. Set image position explicitly for all four AK.CellImagePosition cases, .Left for both, .Only for image only, .NoImage for title only and .NoImage for neither. Allow both empty for staging an initially blank item. Every update replaces all fields.
- Icon absence requires both dimensions zero, scale bits positive zero, nil pixel data pointer with zero length and template false. Reject partial absence including negative zero or non-nil empty storage (inspect raw_data). Otherwise require width and height each 1…512 pixels, finite scale 1…8 pixels per point and exactly width × height × 4 tightly packed top-down straight RGBA8 bytes, with optional template flag. Bound dimensions before multiplying in a widened type. Create an AppKit-owned nonplanar RGB NSBitmapImageRep with alpha last, nonpremultiplied, eight bits per component. Check data pointer and stride, copy each row, add to NSImage with point size (width/scale, height/scale) and set template explicitly. No file lookup or borrowed pixel provider.
- `poll(handle) -> (Event, Result)` pops the oldest event or reports empty. Event contains handle, revision and ID. Full FIFO rejects newest, sets a sticky overflow bit and never overwrites pending IDs. Only a full, otherwise valid send can set overflow. Poll and dispatch preserve it. take_overflow returns the prior bit and clears it on success, preserving it on error. Successful attach, update and detach clear both FIFO and overflow. `dispatch_one(handle, proc(Event, rawptr), user)` rejects a nil proc without consuming. Otherwise pop and call once synchronously in the caller's Odin context. Never retain proc or user. Reject recursive dispatch while a callback is active. Allow polling, update, detach and new attach inside the callback. Hold no slot reference across it and clear only a process dispatch guard on return.

An external `status_item/example` main imports the facade alone for status functionality. Show accessory startup, attach with text and in-memory icon, a bounded wait per loop, dispatch by ID, replacement with changed title/checks, clearing image and title independently and deterministic detach on quit or error. Keep command meanings and stop policy there. Build the interactive example without launching it during checks. Exercise the same public surface from a finite external `--smoke` mode of that binary using only public calls and a bounded scripted path through the same handlers.

## Ownership and concurrency

Require `pthread_main_np() == 1` before any facade or action accesses mutable state, messages Objective-C, calls Foundation or creates a pool. Reject 0 and −1 without side effects. The facade owns one private instance of the caller-owned `state.Registry`. State has no mutable globals. Each caller serializes its registry, including four Boolean guards. Tests and replay use fresh instances. No worker callbacks, locks across AppKit, deferred pointer captures or hidden task queues.

An X rejects entry if that guard is already set anywhere in the registry. Combine columns by OR. A dash permits entry subject to all other checks.

| Entry | mutation | dispatch | pump | action | Guard acquired |
| --- | --- | --- | --- | --- | --- |
| attach, update, detach, begin_accessory | X | – | – | X | mutation |
| poll, take_overflow | X | – | – | X | none |
| dispatch_one | X | X | – | X | dispatch |
| pump_once | X | X | X | X | pump |
| native action | X | – | – | X | action |

Use production state enter/leave operations. Acquire after the busy check before any possible callout, release only the acquired flag on every return after cleanup and pool drain. Mutation includes startup, staging and retirement. Dispatch spans pop and synchronous callback. Pump permits ordinary action delivery and host handlers. An action does no client work, only bounded identity lookup and a queue decision. Exercise nested entries by keeping the outer production guard set until the corresponding return, including callbacks that detach and reuse the slot.

Use a fixed registry indexed by slot with per-slot monotonically increasing u64 serial, initially zero. Attach chooses the lowest vacant index with serial below U64_MAX, skipping exhausted vacancies, and assigns next serial as both lifetime and revision. Update advances revision alone. Never reset serial on detach or wrap it. Exhaustion rejects further publication but always allows detach. Handle is slot plus lifetime. Store only bounded routing metadata and FIFO values in state. Specs, strings, slices and pixels are borrowed unmodified until return. Use fixed temporary storage for validated routes and copy content into owned native objects. No persistent context allocator, temp allocator or pointer to movable client memory. Bound simultaneous package ownership to live graphs and one staged graph. Drain a local autorelease pool on every native operation and pump turn.

Register one private NSObject target subclass once. Check superclass, method signature/implementation and ivar layout or fail closed on name collision. Dispose unregistered pairs on failure. Typed `proc "c"` action restores runtime context. Each nonempty menu revision owns a fresh strongly held target with immutable numeric slot, lifetime and revision, never an Odin pointer. Menu items have non-owning targets. Require non-nil self and `object_getClass(self) == g_target_class` before reading any ivar. Validate receiver against the current target and sender by exact identity in the retained current menu, then derive ID from its bound row. Require matching tokens, actionable kind, present ID and committed enabled bit. Reject nil, unknown, foreign, disabled and retired senders, including old objects kept alive by AppKit. Never trust title, index supplied by client, tag or responder-chain fallback. Send zero messages to sender. Use a fixed table of retained menu item pointers parallel to state routes, deriving metadata only from state. For a well-formed receiver the portable send outcome order is Busy, Stale (invalid slot, dead, lifetime or revision mismatch), Foreign (receiver identity mismatch or no matching sender), Invalid_Row (separator or missing/zero ID), Disabled, Full, Accepted. Reject malformed receivers as Foreign after busy preflight. All except Accepted and Full are identity transitions, even at capacity. These outcomes are internal diagnostics. Disconnect action then target on every retired row before dropping the strong target. No tombstone list or class per revision.

### Native acquisitions

- Never use Foundation `initWithOdinString` from the window example. Its no-copy initializer borrows memory. Use `NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)` for nonempty input and `NS.String.alloc()->init()` for empty. Check alloc and initializer results separately and own the initializer result. Keep an owned non-nil empty NSString in the graph for menu title, keyEquivalent and empty button title, including cleanup if clearing the button. Release string temporaries after their consumers copy or retain them.
- Own each action from alloc/initWithTitle at +1. Immediately retain each +0 `AK.MenuItem.separatorItem()` to +1. Transfer each +1 to the table, independent of menu ownership acquired by addItem. On unwind disconnect actions, release each table reference once, release the menu and then the target. Track partial rows even before insertion.
- Initialize NSBitmapImageRep with nil planes, AK.CalibratedRGBColorSpace and the format above. Require bitmapData non-nil, isPlanar false, samplesPerPixel 4, bitsPerSample 8, bitsPerPixel 32, alpha present and expected format, bytesPerRow ≥ width × 4 and bytesPerPlane ≥ bytesPerRow × height using checked products and addressable offsets. Copy only active bytes per row with the returned stride. Set `rep->setSize(points)` and `img->initWithSize(points)` using the same floating point dimensions. After `img->addRepresentation(rep)` release the owned rep. Unwind both on earlier failure. Keep image ownership through retirement.
- Count +1 acquisitions and releases through package helpers by object kind, separately count status registrations/removals. Never query retainCount. In native tests count target deallocations with a dealloc override that finally chains to NSObject via objc_msgSendSuper. Attach retained test witnesses via objc_setAssociatedObject to owned NSMenu and NSImage, drop the local witness retain and count their deallocations with the same super chaining. Use fixed counters and restored C callback context, no references back to owners. After releasing test holds and draining pools require matching counts. AppKit caching of NSStatusItem is outside the deallocation guarantee.

### Publication

1. Validate handle, capacity, serial and complete spec with production state code. Prepare next state separately. Allocate all fallible strings, image, target, rows and menu off the live graph. Balance alloc/init, retain and autorelease on every path. Use explicit failure results for nil returns and injected failures. Clean partial graphs in reverse ownership order.
2. For attach only, obtain a variable-length item from the system status bar last, retain it explicitly and verify its button. Immediately establish removal on unwind. On update reuse the retained item and verify button before mutation. No removal/recreation on update.
3. After the last possible reported failure, commit the prepared routing state and empty FIFO, install the prepared graph under the mutation guard, then disconnect and release the old graph. No allocation, client hook or recoverable branch in the commit sequence. Atomicity covers observable API decisions and reported failures. It does not promise one compositor frame or recovery from Objective-C exceptions or process abort.
4. Detach makes the slot unroutable and clears its queue, unlinks menu and targets, calls removeStatusItem exactly once on the creating bar, releases owned graph and item and leaves the serial high-water mark. Use the same cleanup for partial attach. Never set autosave names.

### Popover

A nonempty spec can opt into a nonmodal popover. With a known primary action, left click
queues that action and closes an open popover. Right click or Control-click toggles the
popover or shows the native menu when the spec has only a primary action. With no
primary action, a click toggles the popover. Escape and key loss close the panel. A
current enabled row closes it unless its `keep_open` bit is set, including when the queue
is full. The open bit belongs to the slot and survives an update that keeps the popover.
The existing plain-menu path is used when both options are absent.

The revision stages its content and control graph before commit. Popover-to-popover
updates reuse the panel and refresh its accessibility label and position against the
status button's display. The panel is its own delegate. Retirement disconnects row
actions before releasing the target, clears the delegate before ordering out a retiring
panel, and restores the status button's event mask when returning to a plain menu.
Unattended attachments construct the same views and take the same state transitions
without presenting or activating anything. See the [migration design](../docs/migration/gekko-popover.md).

## Application ownership

Hosted clients use their initialized NSApplication and normal event loop. Attach requires an existing application and leaves its delegate, activation policy, main menu, launch state and run state alone. Only a registered host handling a click to open its popover requests activation and orders in the panel.

Offer an explicit standalone `begin_accessory` for a fresh process only. Reject existing NSApp, wrong thread and nested startup before mutation. Create sharedApplication, require successful accessory policy and finishLaunching once. Guard launch notifications against reentry. Never replace a delegate. Treat launch as process lifetime, separate from item lifetime. If setup fails report it and leave pumping disabled, without retrying launch on an existing singleton.

Only the standalone owner may call `pump_once(timeout_ms)`. Reject nested pumping, client callback recursion, an already running application loop and timeouts outside 0…1000. Use nextEventMatchingMask with `transmute(AK.EventMask)(~u64(0))`, `NS.Date.distantPast()` at zero or `dateWithTimeIntervalSinceNow(f64(timeout_ms)/1000.0)` at 1…1000, default run-loop mode and dequeue enabled, send the returned event if present and update windows. Return idle or dispatched separately from errors. The deadline bounds waiting, not native menu tracking or host handler duration. A resident caller repeats with a positive wait and drains events between turns. No spin requirement or synthetic focus event.

## Proof correspondence

Use independent Lean definitions on natural numbers, lists and Booleans in `status_item/Contract.lean`. State hypotheses explicitly, including representable input ranges and valid prior snapshots. Prove universal statements by unfolding the independent semantics and induction where needed. No admitted statements, custom axioms, generated Odin truth tables or assumptions equivalent to conclusions.

| Lean obligation | Production comparison |
| --- | --- |
| Successful publication strictly increases serial within u64, preserves lifetime only on update and clears FIFO and overflow. Rejection is identity. Detach followed by attach excludes old tokens. | Compare state prepare/commit/abort and detach results, live flag, lifetime, serial, revision, routes and pending contents, including max−1 and max. |
| Accepted action iff live, not busy, tokens match, sender bound to a unique enabled action and room remains. Successful enqueue appends exactly that ID. Full valid send changes only overflow. | Compare actual routing and FIFO decisions for every guard independently false, combinations, exact capacity and overflow reset. Native identity resolution supplies the binding input. |
| From valid routes and queue, each transition preserves bounded length and current enabled membership. Pop returns the prior head and exact tail or leaves empty unchanged. | Compare ordered events after every step including wraparound, invalidation and same-ID replacement. |
| Valid normalized menus have unique nonzero action IDs and bounded rendered count. Accepted dimensions imply exact packed length and bounded byte offsets. | Compare production validation on section/row and pixel length boundaries. Test UTF-8, floating classification and native representation separately. |
| At U64_MAX a selected live slot cannot update. Attach skips exhausted slots and rejects unchanged when all vacancies are exhausted. Full occupancy wins over exhaustion. | Test mixed vacancies, all exhausted, all live, final permitted increment and detach at max. |
| Busy, invalid, stale, foreign and disabled sends preserve overflow and FIFO. take_overflow returns and clears the bit iff valid and allowed, otherwise preserves state. | Cross both bit values with full and nonfull queues, all guard masks, invalid handles and failed versus committed updates. |
| Normalizing accepted sections yields no leading, trailing or consecutive separator. Zero sections yields the empty list. | Compare exact flattened routes including section joins and explicit separators, invalid endpoints and count overflow at joins. |

Keep Contract pure and warning-free, without IO, unsafe shortcuts or code-replacing attributes. Set `RAVEN_LEAN_OLEAN=<run_dir>/olean` to an absolute fresh directory. Run `.raven/raven lean prove status_item/Contract.lean` using the coordinator-built CLI and require compilation and axiom audit. Then run `.raven/raven lean olean status_item/Contract.lean` and `LEAN_PATH=<run_dir>/olean lean --run status_item/Eval.lean`. Only Eval handles IO. It imports status_item.Contract and calls the proved definitions directly. Feed a common deterministic input corpus to Lean and `status_item/oracle`, an external Odin driver calling production state decisions. Compare keyed, typed outputs exactly, including errors and post-state. Require distinct complete case IDs and both acceptance and rejection per decision. Include small exhaustive domains and full-width boundary vectors. Lean establishes mathematical properties only. Differential checks connect sampled Odin behavior. Neither establishes native ownership or OS behavior.

## Quint and replay

Typecheck standalone `status_item/lifecycle.qnt`. Model the 16-slot registry, four guards, live state, lifetime, serial, ordered rows, flags, queue, overflow, captured old route, operation result and delivered value independently. Include invalid operations as enabled steps with explicit outcomes. Check `safe` for capacity, uniqueness, current enabled membership, no stale delivery and preserved state on failed replacement. Use fixed directed step operators with required terminal witnesses plus independently seeded random runs. Invoke `quint run` directly with `--backend rust --invariant safe`, explicit init, step, seed, max steps, sample count, trace count and unique `--out-itf` pattern as in pinned `vendor/raven/cli/quint.odin`. Require at least 100 random traces of 60 steps plus directed traces. No evaluator fallback.

Replay every ITF through `status_item/replay` using pinned `vendor/raven/quint-odin` as in `window/replay`. Initialize fresh production state per trace. Decode only operation and arguments as stimuli, retaining actual captured tokens and using real production capacities. Never initialize or repair from expected columns. Compare init and every post-state, result, effect, delivered ID, queue order and all modeled fields. Reject malformed, truncated, unknown, duplicate or missing data. Count executed operations and outcome pairs. Compare logical FIFO order independent of ring layout. Model injected preparation failure by aborting a real prepared candidate. Drive dispatch through real pop and guard operations, recording callback effects and guard restoration. Native identity is abstracted as a binding input. For captured sends pass saved tokens to production validation even when stale, without filtering them in the driver.

For each directed row below run `quint run status_item/lifecycle.qnt --backend rust --invariant safe --init init --step <scenario> --seed <seed> --max-samples 1 --n-traces 1 --max-steps <budget> --observation <scenario>Done --out-itf <unique-dir>/{seq}.itf.json`. Require deterministic progress and an observation checking final phase and outcomes after the entire sequence. Independently require the terminal row and ordered operation/results in replay. A stall, early prefix or absent observation fails. For random runs omit observation, use step, two logged distinct seeds with 50 samples and 50 traces each and max steps 60. Require init plus 60 transitions in each random trace.

| Scenario | Budget | Required witness |
| --- | ---: | --- |
| capacity | 24 | Attach slots 0…15 in order, reject 17th with Capacity, free two and reuse the lower first. |
| rollback | 32 | Detached send and update, bad spec, queued event surviving failed preparation and delivered once. |
| routes | 32 | Disabled, unknown and cross-slot sends, stale revision after same-ID update, destroyed route and detach/reuse with stale lifetime. |
| fifo | 100 | Attach, fill 32 with distinguishable order, reject newest, reject disabled, acknowledge overflow twice, pop one, append one across wrap, drain 32, empty poll, then enqueue and pop once more. |
| callback | 40 | Nested dispatch and pump refused, callback replacement and callback detach/reuse, successful subsequent dispatch, mutation and action recursion rejected. |
| reset | 48 | Fill and overflow, failed replacement preserves both, successful update clears both, empty poll and false acknowledgement. |
| media | 64 | Reject invalid media with a full queue, keep the committed revision, then replace it and reject an old token. |
| popover | 40 | Open and toggle, keep a popover open through a row action and update, close on action and dismissal, route a primary action, retire the popover and reject old tokens. |

Use explicit state fixtures for serial exhaustion in Odin and oracle tests.

## Acceptance gate

Run `mise exec -- python -B status_item/check.py` from the checkout root. No recursive suite or build task. Use foreground children, wait through exit and retain complete stdout/stderr, argv, seeds, final exit status and absolute log paths in a unique `.raven/status-item.XXXXXXXX` run directory. Keep binaries, traces, oracle data and control copies there. Resolve `root=$(python3 -B scripts/odin_paths.py)` before any HOME change, create a private `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP and remove only that scratch run on exit. Set finite per-child timeouts (30 seconds for native scenarios, 300 seconds for other children). On timeout stop and reap the child and its owned descendants, record failure and preserve partial logs. Write and flush the run directory, commands, seeds, per-child exit codes or timeout/signal, absolute individual log paths and final checker exit status to `<run_dir>/summary.log` and atomically publish the same summary to `.raven/status-item-check.log`, including on failure. On retry before replacing the summary inspect `.raven/status-item-check.log` and individual logs. Missing tools, incomplete logs, timeouts, unexpected exits, absent checks or witnesses, skips, memory diagnostics or failed proofs fail the gate.

1. Check compiler version and dependency closures with the odin-package-design `deps.py` helper for `status_item/state`, `status_item` (facade), `status_item/replay`, `status_item/oracle` and `status_item/example`. Require state in facade, oracle and replay, facade in example, forbid window and metal throughout. Check exact source parent paths for absence of the facade in headless builds because forbidding its subtree would also forbid state. Enforce `-vet` on every odin build and test, including a run-local forwarding wrapper adding it for deps.py's object builds. Inspect direct imports, compiler source paths and linked libraries for unwanted AppKit in headless code and Metal/MetalKit in both. Build a temporary external main using a collection pointing at the checkout and a public Handle. After baseline success compile variants referencing `si.g_registry` and `si.g_target_class` individually, requiring compiler rejection specifically for the package-private symbol. Declare these with `@(private = "package")` and verify their existence internally.
2. Run every Odin test with `-vet -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_CLIPBOARD=false` in both `-debug -o:none` and `-o:speed`, with unique outputs and asserted test counts. Use worker runs (`-define:ODIN_TEST_INLINE=false`) for `odin test status_item/state` and separately `odin test status_item -define:ODIN_TEST_NAMES=status_item.worker_rejection`. Assert off-main execution and rejection of every facade entry and native action before native access, even with malformed arguments. Test every limit below, at and above, malformed UTF-8, NUL, duplicate IDs across sections, zero and maximum IDs, separator normalization, huge dimensions, short/long buffers, NaN and infinities. Exercise every refusal and rollback, independent slots, queue saturation, recursive dispatch and caller mutation after return. Cross all guard masks and multi-fault precedence cases. Build and run replay, oracle and example --smoke in both modes with mem.Tracking_Allocator installed before work. Check leaks and invalid frees after cleanup before process exit.
3. In both modes build and run one finite `odin test status_item -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_NAMES=status_item.<scenario>` process per scenario with all flags above. Require exactly one matching test and assert pthread_main_np() == 1 inside each. Tests in the facade package alone access private seams. Use hosted, fresh_accessory, fault_injection and stress_witness as separate scenarios. Hosted checks preserve a fixture delegate, policy, main menu and running state, reject accessory takeover and non-owner pump. Fresh checks reject attach before startup, require .Accessory, nil delegate and `!bool(nsapp->isActive())` after launch and pump, reject repeat startup, test zero and bounded positive waits and dispatch a process-local application-defined event. Use a bounded retry for incidental startup events. Exercise running-loop rejection via a private preflight fixture. Install cleanup immediately for each transient fixture, unwind before reporting errors or exiting and verify removal even on injected failure. No user menu traversal, visible menu opening, clicks, screen capture, accessibility, other processes' events, preference changes, network or private APIs.
4. Inspect the owned status button and actual attached menu, exact Unicode strings, tooltip, both image/title clearing orders, bitmap bytes with asymmetric translucent pixels, point size, template, sections, checks and disabled flags. Invoke the owned menu's performActionForItemAtIndex and verify exactly one event. Directly challenge the registered selector with retained old target/sender pairs, mixed current and old pairs, disabled and foreign rows and after destruction. Drain pools between operations. Inject failure at each acquisition including after status registration and midway through row construction. Verify unchanged old identities, queued events and subsequent delivery. Stress repeated attach/update/detach with balanced retain/release and registration counters, bounded live graphs and deallocation witnesses after pool drain.
5. Require the full clean baseline including Lean, oracle, directed and random replay and native checks before negative controls. In isolated copies introduce a false Lean conclusion, flip one oracle decision and corrupt one ITF post-state while retaining valid input. Also disable a production stale-token guard in an isolated build and require the corresponding directed case to catch it. Require successful preparation of each control, the specific expected nonzero exit and diagnostic identifying the intended theorem, case or row. A crash, compile error unrelated to the theorem, leak, missing evidence or surviving mutation fails verification. For control 4 copy real sources to `<run_dir>/controls/stale/status_item/{state,replay}` and symlink `<run_dir>/controls/stale/vendor/raven/quint-odin` to the pinned package. Build that replay directory with its relative ../state import, first pristine then with exactly the revision comparison removed. For each build use `-export-dependencies:json -export-dependencies-file:<unique-report>`. Resolve source_files to canonical paths, require the staged guard file and replay sources, exclude checkout state and replay files and verify the intended source digest. Run the identical routes trace first successfully then require a mismatch on the stale same-lifetime revision row. Keep originals untouched. Report baseline and control evidence separately.

## Detached attachments

`attach_unattended(spec) -> (Handle, Result)` is the explicit opt-in sibling of `attach`. It commits the same candidate and builds the same native graph, but the graph is hosted by one standalone, unpublished `NSButton` (created with a frame, no window, no superview) instead of the system status bar. It never looks up `NSStatusBar`, never registers an item, never activates, installs a Dock icon, orders a window or shows a menu. The handle is the same type; `update`, `detach`, `poll`, `take_overflow` and `dispatch_one` behave identically, with the same validation order, mutation exclusion, revision and lifetime rules, rollback and cleanup. A slot's host (registered or detached) is fixed for its lifetime; update validates the existing host before commit and moves it exactly once after the commit succeeds. Failure never falls back to the other host. Both entries still require an existing `NSApplication`.

Registered-only code is confined to `acquire_registered` and `graph_remove_item`. Package-private counters (`g_bar_lookups`, `g_item_attempts`, `g_status_registered`, `g_status_removed`, `g_status_peak`) count the call sites and the peak outstanding registrations from process start; a detached lane must leave all of them at zero. Evidence and the full contract: `impl-plans/gekko-detached-status/`. Gate: `mise run --jobs 1 verify:unattended-status-item` (never publishes or shows anything). Real registration (`attach`) and the existing live controls stay in `test:status-item` and belong on an isolated desktop.
