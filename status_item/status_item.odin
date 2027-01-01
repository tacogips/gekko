#+build darwin
package status_item

// Generic macOS menu-bar status items. Main thread only. Attach, update and detach are
// explicit; every successful publication invalidates the previous routes and queued
// events; a rejected replacement changes nothing. Decisions live in `state` (shared
// with the replay and oracle drivers); this package adds the AppKit side and the
// resident event pump for accessory-only clients. See status_item/design.md.

import "base:intrinsics"
import st "state"
import NS "core:sys/darwin/Foundation"

MAX_SLOTS :: st.MAX_SLOTS
Icon :: st.Icon
Image_Pair :: st.Image_Pair
Row_Kind :: st.Row_Kind
Row :: st.Row
Section :: st.Section
Spec :: st.Spec
Handle :: st.Handle
Event :: st.Event
Result :: st.Result
Pump_Status :: st.Pump_Status

// The application that `begin_accessory` created, if any.
@(private = "file")
g_owner: Id

// ---- guarded entry ------------------------------------------------------------------

// Runs the checks every operation starts with: the thread, then the busy matrix. On Ok
// the guard of the class is held and the caller must `leave` it after draining its pool.
@(private = "file")
begin :: proc(e: st.Entry) -> Result {
	if !on_main() {
		return .Wrong_Thread
	}
	return st.enter(&g_registry, e)
}

// ---- attach / update / detach ---------------------------------------------------------

// Publishes `spec` as a system status item. Requires an existing NSApplication.
attach :: proc(spec: Spec) -> (Handle, Result) {
	return attach_host(spec, .Registered)
}

// Commits `spec` as a detached native graph: a standalone, unpublished NSButton owns the
// menu, images and target/action. Never reaches the system status bar, registers nothing,
// activates nothing and presents nothing. Requires an existing NSApplication. The handle
// works with update, detach, poll, take_overflow and dispatch_one exactly as `attach`'s.
attach_unattended :: proc(spec: Spec) -> (Handle, Result) {
	return attach_host(spec, .Detached)
}

@(private = "file")
attach_host :: proc(spec: Spec, host: Host) -> (Handle, Result) {
	if res := begin(.Mutation); res != .Ok {
		return {}, res
	}
	defer st.leave(&g_registry, .Mutation)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	if existing_app() == nil {
		return {}, .Missing_App
	}
	cand: st.Candidate
	if res := st.prepare_attach(&g_registry, spec, &cand); res != .Ok {
		return {}, res
	}
	staged: Graph
	tok := st.Token{cand.slot, cand.lifetime, cand.revision}
	if !build_graph(&staged, spec, &cand.plan, tok) {
		graph_destroy(&staged)
		st.abort(&cand)
		return {}, .Native_Failure
	}
	// The host is acquired last; any later failure releases it again.
	staged.host = host
	button: Id
	switch host {
	case .Registered:
		button = acquire_registered(&staged)
	case .Detached:
		button = acquire_detached(&staged)
	case .None:
	}
	if button == nil {
		graph_destroy(&staged)
		st.abort(&cand)
		return {}, .Native_Failure
	}
	// Commit: no allocation, client hook or recoverable branch from here.
	h, ok := st.commit(&g_registry, &cand)
	if !ok {
		graph_destroy(&staged)
		return {}, .Native_Failure
	}
	install_graph(menu_owner(&staged), button, &staged)
	popover_install(&staged, button, g_registry.slots[h.slot].open)
	graph_release_temps(&staged)
	g_graphs[h.slot] = staged
	return h, .Ok
}

update :: proc(h: Handle, spec: Spec) -> Result {
	if res := begin(.Mutation); res != .Ok {
		return res
	}
	defer st.leave(&g_registry, .Mutation)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	cand: st.Candidate
	if res := st.prepare_update(&g_registry, h, spec, &cand); res != .Ok {
		return res
	}
	old := &g_graphs[h.slot]
	staged: Graph
	tok := st.Token{cand.slot, cand.lifetime, cand.revision}
	if !build_graph(&staged, spec, &cand.plan, tok, old.panel != nil) {
		graph_destroy(&staged)
		st.abort(&cand)
		return .Native_Failure
	}
	// The existing host is validated before commit and never touched by staging.
	button: Id
	switch old.host {
	case .Registered:
		if old.item != nil && !fault() {
			button = intrinsics.objc_send(Id, old.item, "button")
		}
	case .Detached:
		if old.button != nil && !fault() {
			button = old.button
		}
	case .None:
	}
	if button == nil {
		graph_destroy(&staged)
		st.abort(&cand)
		return .Native_Failure
	}
	if _, ok := st.commit(&g_registry, &cand); !ok {
		graph_destroy(&staged)
		return .Native_Failure
	}
	// The host moves to the new revision exactly once, after the commit succeeded.
	staged.host = old.host
	staged.item, staged.bar, staged.button = old.item, old.bar, old.button
	old.item, old.bar, old.button, old.host = nil, nil, nil, .None
	staged.mask, staged.masked, staged.labelled = old.mask, old.masked, old.labelled
	if staged.content != nil && old.panel != nil {
		staged.panel, staged.effect = old.panel, old.effect
		old.panel, old.effect = nil, nil
	}
	install_graph(menu_owner(&staged), button, &staged)
	popover_install(&staged, button, g_registry.slots[h.slot].open)
	graph_release_temps(&staged)
	retired := old^
	old^ = staged
	graph_release_parts(&retired) // disconnect, then release the previous revision
	return .Ok
}

detach :: proc(h: Handle) -> Result {
	if res := begin(.Mutation); res != .Ok {
		return res
	}
	defer st.leave(&g_registry, .Mutation)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	if res := st.detach(&g_registry, h); res != .Ok {
		return res
	}
	g := &g_graphs[h.slot]
	retired := g^
	g^ = {}
	graph_destroy(&retired)
	return .Ok
}

// ---- events ---------------------------------------------------------------------------

poll :: proc(h: Handle) -> (Event, Result) {
	if res := begin(.Observe); res != .Ok {
		return {}, res
	}
	return st.poll(&g_registry, h)
}

take_overflow :: proc(h: Handle) -> (bool, Result) {
	if res := begin(.Observe); res != .Ok {
		return false, res
	}
	return st.take_overflow(&g_registry, h)
}

// Pops one event and calls `callback` synchronously before returning. The callback may
// poll, update, detach or attach, but not dispatch or pump.
dispatch_one :: proc(h: Handle, callback: proc(Event, rawptr), user: rawptr) -> Result {
	if res := begin(.Dispatch); res != .Ok {
		return res
	}
	defer st.leave(&g_registry, .Dispatch)
	ev, res := st.dispatch_pop(&g_registry, h, callback != nil)
	if res != .Ok {
		return res
	}
	callback(ev, user) // the value is historical: it carries no authority
	return .Ok
}

// ---- accessory application and resident pump -------------------------------------------

// Creates the shared application of a fresh process as an accessory (no Dock icon, no
// activation, no delegate). Rejects an existing application.
begin_accessory :: proc() -> Result {
	if res := begin(.Mutation); res != .Ok {
		return res
	}
	defer st.leave(&g_registry, .Mutation)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	if existing_app() != nil {
		return .Existing_App
	}
	app := intrinsics.objc_send(Id, class_id("NSApplication"), "sharedApplication")
	if app == nil {
		return .Native_Failure
	}
	// LSUIElement bundles can already be accessories. AppKit may return
	// false for a redundant policy change even on a fresh application.
	policy := NS.Integer(POLICY_ACCESSORY)
	if intrinsics.objc_send(NS.Integer, app, "activationPolicy") != policy &&
	   !intrinsics.objc_send(bool, app, "setActivationPolicy:", policy) {
		return .Native_Failure // pumping stays disabled; launch is never retried on the singleton
	}
	intrinsics.objc_send(nil, app, "finishLaunching")
	g_owner = app
	return .Ok
}

// Ordered pump refusals; a package seam so tests can present a running loop.
@(private = "package")
pump_preflight :: proc(owned, running: bool, timeout_ms: int) -> Result {
	if !owned {
		return .Not_Owner
	}
	if running {
		return .Running
	}
	if !st.valid_timeout(timeout_ms) {
		return .Bad_Input
	}
	return .Ok
}

// One bounded turn of the event loop for the application `begin_accessory` created.
pump_once :: proc(timeout_ms: int) -> (Pump_Status, Result) {
	if res := begin(.Pump); res != .Ok {
		return .Idle, res
	}
	defer st.leave(&g_registry, .Pump)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	app := existing_app()
	owned := g_owner != nil && app == g_owner
	running := owned && intrinsics.objc_send(bool, app, "isRunning")
	if res := pump_preflight(owned, running, timeout_ms); res != .Ok {
		return .Idle, res
	}
	date: Id
	if timeout_ms == 0 {
		date = intrinsics.objc_send(Id, class_id("NSDate"), "distantPast")
	} else {
		date = intrinsics.objc_send(Id, class_id("NSDate"), "dateWithTimeIntervalSinceNow:", f64(timeout_ms) / 1000.0)
	}
	if fault() {
		date = nil // injected deadline-setup failure
	}
	mode := ns_string("kCFRunLoopDefaultMode") // NSDefaultRunLoopMode
	if date == nil || mode == nil {
		release(.String, mode)
		return .Idle, .Native_Failure
	}
	defer release(.String, mode)
	ev := intrinsics.objc_send(Id, app, "nextEventMatchingMask:untilDate:inMode:dequeue:", NS.UInteger(~u64(0)), date, mode, bool(true))
	if ev == nil {
		return .Idle, .Ok
	}
	intrinsics.objc_send(nil, app, "sendEvent:", ev)
	intrinsics.objc_send(nil, app, "updateWindows")
	return .Dispatched, .Ok
}

when ODIN_TEST {
	test_perform_action :: proc(h: Handle, id: u64) -> bool {
		return test_perform_action_native(h, id)
	}
}
