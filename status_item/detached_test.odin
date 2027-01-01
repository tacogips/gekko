#+test
package status_item

MIN_FAULT_ATTEMPTS :: 10

// Detached (unpublished) graph tests, see impl-plans/gekko-detached-status/design.md.
// Each main-thread scenario runs alone (`-define:ODIN_TEST_INLINE=true`,
// `-define:ODIN_TEST_NAMES=status_item.<name>`) in a private accessory process. Nothing
// here registers a status item, shows a menu, orders a window or activates an application:
// every assertion reads native objects that were never presented. The registration counters
// (lookups, attempts, cumulative registrations, removals, peak) must stay zero from process
// start and are never reset. AppKit properties are read here directly, not through the
// production observation helpers.

import "base:intrinsics"
import "core:testing"
import "core:fmt"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

g_marker: [2]int // scenario-specific evidence counts, read when the marker prints

// Printed by a defer registered BEFORE fx_cleanup, so it runs after cleanup and reports the
// final per-kind release balance and the registration high-water evidence. The gate requires it
// in addition to the runner's own pass line; it never decides pass or fail by itself.
det_marker :: proc(name: string) {
	balanced := true
	for k in Kind {
		if g_acquired[k] != g_released[k] {
			balanced = false
		}
	}
	fmt.printfln("DETACHED_MARKER name=%s a=%d b=%d balanced=%v button_acquired=%d button_dealloc=%d lookups=%d attempts=%d registered=%d removed=%d peak=%d", name, g_marker[0], g_marker[1], balanced, g_acquired[.Button], g_dealloc[.Button], g_bar_lookups, g_item_attempts, g_status_registered, g_status_removed, g_status_peak)
}

Det :: struct {
	a:      [3]Row,
	b:      [1]Row,
	secs:   [2]Section,
	strip1: [24]u8, // 3x2 at 1x
	strip2: [96]u8, // 6x4 at 2x
	row1:   [16]u8, // 2x2 at 1x
	row2:   [64]u8, // 4x4 at 2x
}

det_fill :: proc(buf: []u8, seed: u32) {
	for i in 0 ..< len(buf) {
		buf[i] = u8((u32(i) * 7 + seed * 13 + 1) % 251) // asymmetric: no two rows or channels alike
	}
}

// Two sections (a checked action with a row image, a disabled action, a separator-free
// second section), a Unicode title and tooltip and a template strip. `base` shifts every ID.
det_spec :: proc(f: ^Det, title: string, base: u64, checked, first_enabled: bool, seed: u32) -> Spec {
	det_fill(f.strip1[:], seed)
	det_fill(f.strip2[:], seed + 1)
	det_fill(f.row1[:], seed + 2)
	det_fill(f.row2[:], seed + 3)
	f.a = {
		{kind = .Action, id = base + 1, title = "Öpen ✓ 日本", enabled = first_enabled, checked = checked, images = Image_Pair{one = Icon{2, 2, 1, f.row1[:], true}, two = Icon{4, 4, 2, f.row2[:], true}}},
		{kind = .Action, id = base + 2, title = "Disabled"},
		{kind = .Separator},
	}
	f.b = {{kind = .Action, id = base + 3, title = "Quit", enabled = true}}
	f.secs = {{f.a[:2]}, {f.b[:]}}
	return Spec{title = title, tooltip = "Tip ✓ ö", sections = f.secs[:], images = Image_Pair{one = Icon{3, 2, 1, f.strip1[:], true}, two = Icon{6, 4, 2, f.strip2[:], true}}}
}

Det_Snapshot :: struct {
	policy:  NS.Integer,
	active:  bool,
	windows: int,
}

app_snapshot :: proc() -> Det_Snapshot {
	app := existing_app()
	if app == nil {
		return {}
	}
	return {
		policy = intrinsics.objc_send(NS.Integer, app, "activationPolicy"),
		active = intrinsics.objc_send(bool, app, "isActive"),
		windows = int(intrinsics.objc_send(NS.Integer, intrinsics.objc_send(Id, app, "windows"), "count")),
	}
}

// Everything registered must be zero, always: attempts at both call sites, cumulative
// registrations, removals and the peak outstanding count, and no bar or item acquisition.
expect_unpublished :: proc(t: ^testing.T, what: string) {
	testing.expectf(t, g_bar_lookups == 0, "%s: %d status bar lookups", what, g_bar_lookups)
	testing.expectf(t, g_item_attempts == 0, "%s: %d status item attempts", what, g_item_attempts)
	testing.expectf(t, g_status_registered == 0, "%s: %d registrations", what, g_status_registered)
	testing.expectf(t, g_status_removed == 0, "%s: %d removals", what, g_status_removed)
	testing.expectf(t, g_status_peak == 0, "%s: peak %d", what, g_status_peak)
	testing.expectf(t, g_acquired[.Status_Bar] == 0 && g_acquired[.Status_Item] == 0, "%s: bar or item acquired", what)
}

det_attach :: proc(t: ^testing.T, fx: ^Fixture, spec: Spec) -> Handle {
	h, res := attach_unattended(spec)
	testing.expect_value(t, res, Result.Ok)
	if res == .Ok {
		if fx.n < len(fx.hs) {
			fx.hs[fx.n] = h
			fx.n += 1
		}
		g := &g_graphs[h.slot]
		testing.expect_value(t, g.host, Host.Detached)
		testing.expect(t, g.button != nil && g.item == nil && g.bar == nil)
	}
	return h
}

// Compares one representation with the caller's original bytes, row by row at its stride.
expect_rep :: proc(t: ^testing.T, rep: Id, w, h: int, src: []u8, what: string) {
	if !testing.expectf(t, rep != nil, "%s: representation present", what) {
		return
	}
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, rep, "pixelsWide")), w)
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, rep, "pixelsHigh")), h)
	data := intrinsics.objc_send([^]u8, rep, "bitmapData")
	stride := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerRow"))
	if !testing.expectf(t, data != nil && stride >= w * 4, "%s: bitmap layout", what) {
		return
	}
	for y in 0 ..< h {
		for x in 0 ..< w * 4 {
			if data[y * stride + x] != src[y * w * 4 + x] {
				testing.expectf(t, false, "%s: pixel byte %d,%d", what, y, x)
				return
			}
		}
	}
}

// Reads a two-representation image: 1x member then its 2x sibling, template flag and point size.
expect_image :: proc(t: ^testing.T, img: Id, w, h: int, one, two: []u8, template: bool, what: string) {
	if !testing.expectf(t, img != nil, "%s: image present", what) {
		return
	}
	testing.expect_value(t, intrinsics.objc_send(bool, img, "isTemplate"), template)
	size := intrinsics.objc_send(Size, img, "size")
	testing.expect_value(t, size, Size{f64(w), f64(h)})
	reps := intrinsics.objc_send(Id, img, "representations")
	testing.expect_value(t, int(intrinsics.objc_send(NS.UInteger, reps, "count")), 2)
	expect_rep(t, intrinsics.objc_send(Id, reps, "objectAtIndex:", NS.UInteger(0)), w, h, one, what)
	expect_rep(t, intrinsics.objc_send(Id, reps, "objectAtIndex:", NS.UInteger(1)), w * 2, h * 2, two, what)
}

// Independent read of one committed detached revision from the standalone button and its
// menu. `ref` is a pristine copy of the caller's data (the caller's own buffers are overwritten).
expect_detached :: proc(t: ^testing.T, h: Handle, ref: ^Det, title: string, checked, first_enabled: bool) {
	g := &g_graphs[h.slot]
	b := g.button
	if !testing.expect(t, b != nil && g.menu != nil && g.target != nil) {
		return
	}
	testing.expect(t, intrinsics.objc_send(Id, b, "superview") == nil)
	testing.expect(t, intrinsics.objc_send(Id, b, "window") == nil)
	testing.expect_value(t, text(intrinsics.objc_send(Id, b, "title")), title)
	testing.expect_value(t, text(intrinsics.objc_send(Id, b, "toolTip")), "Tip ✓ ö")
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, b, "imagePosition"), NS.Integer(IMAGE_LEFT if len(title) > 0 else IMAGE_ONLY))
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, b, "imageScaling"), NS.UInteger(IMAGE_SCALE_NONE))
	expect_image(t, intrinsics.objc_send(Id, b, "image"), 3, 2, ref.strip1[:], ref.strip2[:], true, "button")
	menu := intrinsics.objc_send(Id, b, "menu")
	testing.expect(t, menu == g.menu)
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, menu, "numberOfItems")), 4)
	testing.expect(t, !intrinsics.objc_send(bool, menu, "autoenablesItems"))
	want := [4]string{"Öpen ✓ 日本", "Disabled", "", "Quit"}
	for i in 0 ..< 4 {
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(i))
		testing.expectf(t, item == g.rows[i], "row %d identity", i)
		sep := intrinsics.objc_send(bool, item, "isSeparatorItem")
		testing.expectf(t, sep == (i == 2), "row %d separator", i)
		if sep {
			testing.expect(t, intrinsics.objc_send(Id, item, "target") == nil)
			continue
		}
		testing.expect_value(t, text(intrinsics.objc_send(Id, item, "title")), want[i])
		testing.expect(t, intrinsics.objc_send(Id, item, "target") == g.target)
		testing.expect(t, intrinsics.objc_send(NS.SEL, item, "action") == ObjCsel())
		on := first_enabled if i == 0 else (i == 3)
		testing.expectf(t, intrinsics.objc_send(bool, item, "isEnabled") == on, "row %d enabled", i)
		testing.expect_value(t, intrinsics.objc_send(NS.Integer, item, "state"), NS.Integer(1 if (i == 0 && checked) else 0))
		img := intrinsics.objc_send(Id, item, "image")
		if i == 0 {
			expect_image(t, img, 2, 2, ref.row1[:], ref.row2[:], true, "row image")
		} else {
			testing.expect(t, img == nil)
		}
	}
}

ObjCsel :: proc() -> NS.SEL {
	return ObjC.sel_registerName("menuAction:")
}

// Retains/releases through the runtime without touching the production counters.
raw_retain :: proc(o: Id) {
	intrinsics.objc_send(Id, o, "retain")
}

raw_release :: proc(o: Id) {
	intrinsics.objc_send(nil, o, "release")
}

// ---- lifecycle ---------------------------------------------------------------------------------

@(test)
detached_lifecycle :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer det_marker("lifecycle")
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	_, res0 := attach_unattended(Spec{})
	testing.expect_value(t, res0, Result.Missing_App)
	testing.expect_value(t, begin_accessory(), Result.Ok)
	before := app_snapshot()
	testing.expect_value(t, before.policy, NS.Integer(POLICY_ACCESSORY))
	testing.expect(t, !before.active)
	testing.expect_value(t, before.windows, 0)

	// Two simultaneous attachments sharing row IDs 1..3; they differ in which actions are enabled.
	f1, f2, ref1, ref2 := new(Det), new(Det), new(Det), new(Det)
	defer free(f1)
	defer free(f2)
	defer free(ref1)
	defer free(ref2)
	spec1 := det_spec(f1, "Détaché", 0, true, true, 5)
	ref1^ = f1^
	h1 := det_attach(t, &fx, spec1)
	spec2 := det_spec(f2, "", 0, false, false, 9) // ID 1 is disabled here, enabled in the first
	ref2^ = f2^
	h2 := det_attach(t, &fx, spec2)
	testing.expect(t, h1.slot != h2.slot && h1 != Handle{})
	// The caller's buffers are overwritten after return.
	for i in 0 ..< len(f1.strip1) { f1.strip1[i] = 0xEE }
	for i in 0 ..< len(f1.row2) { f1.row2[i] = 0xEE }
	expect_detached(t, h1, ref1, "Détaché", true, true)
	b1 := g_graphs[h1.slot].button
	// The second attachment has an empty title: image only.
	g2 := &g_graphs[h2.slot]
	testing.expect_value(t, text(intrinsics.objc_send(Id, g2.button, "title")), "")
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, g2.button, "imagePosition"), NS.Integer(IMAGE_ONLY))

	// Action probes through the real menu.
	testing.expect(t, test_perform_action(h1, 1))
	testing.expect(t, !test_perform_action(h1, 2)) // disabled
	testing.expect(t, !test_perform_action(h1, 999)) // unknown
	testing.expect(t, !test_perform_action(h2, 1)) // enabled only in the peer attachment
	testing.expect(t, !test_perform_action(Handle{h1.slot, h1.lifetime + 1}, 1)) // stale lifetime
	testing.expect(t, test_perform_action(h2, 3))
	ev, res := poll(h1)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev, Event{h1, 1, 1})
	_, res = poll(h1)
	testing.expect_value(t, res, Result.Empty)
	ev, res = poll(h2)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev, Event{h2, 1, 3})

	// Replace with identical content: new revision, same handle and button, stale pair rejected.
	old_target, old_row, old_row2 := g_graphs[h1.slot].target, g_graphs[h1.slot].rows[0], g_graphs[h1.slot].rows[3]
	raw_retain(old_target)
	raw_retain(old_row)
	raw_retain(old_row2)
	spec1 = det_spec(f1, "Détaché", 0, true, true, 5)
	testing.expect_value(t, update(h1, spec1), Result.Ok)
	testing.expect(t, g_graphs[h1.slot].button == b1, "button identity survives the update")
	testing.expect_value(t, g_registry.slots[h1.slot].revision, u64(2))
	g := &g_graphs[h1.slot]
	pre_count := g_registry.slots[h1.slot].count
	testing.expect(t, action_received(old_target, old_row) != .Accepted)
	testing.expect(t, action_received(old_target, g.rows[0]) != .Accepted) // mixed
	testing.expect(t, action_received(g.target, old_row) != .Accepted) // mixed
	testing.expect(t, action_received(g.target, old_row2) != .Accepted)
	testing.expect_value(t, g_registry.slots[h1.slot].count, pre_count)
	raw_release(old_target)
	raw_release(old_row)
	raw_release(old_row2)
	testing.expect(t, test_perform_action(h1, 1))
	ev, res = poll(h1)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev, Event{h1, 2, 1})
	_, res = poll(h2) // the peer is unaffected
	testing.expect_value(t, res, Result.Empty)
	expect_detached(t, h1, ref1, "Détaché", true, true)

	// Changed content: the old enabled action becomes disabled; unchanged others still work.
	spec1 = det_spec(f1, "Neu", 0, false, false, 17)
	ref1^ = f1^
	testing.expect_value(t, update(h1, spec1), Result.Ok)
	testing.expect_value(t, g_registry.slots[h1.slot].revision, u64(3))
	testing.expect(t, !test_perform_action(h1, 1))
	testing.expect(t, test_perform_action(h1, 3))
	ev, _ = poll(h1)
	testing.expect_value(t, ev, Event{h1, 3, 3})
	expect_detached(t, h1, ref1, "Neu", false, false)

	// Queue: 32 alternating events, a rejected 33rd, FIFO order, sticky acknowledgement, replacement reset.
	spec1 = det_spec(f1, "Neu", 0, false, true, 17)
	ref1^ = f1^
	testing.expect_value(t, update(h1, spec1), Result.Ok)
	idxs := []int{0, 3}
	ids := seed_events(t, h1, idxs)
	drain_events(t, h1, ids, "detached queue")
	_ = seed_events(t, h1, idxs)
	testing.expect_value(t, update(h1, spec1), Result.Ok)
	_, res = poll(h1)
	testing.expect_value(t, res, Result.Empty)
	ov, _ := take_overflow(h1)
	testing.expect(t, !ov, "replacement clears sticky overflow")

	// Mutation exclusion and cleared fields: an empty replacement installs a nil menu.
	g_registry.mutation = true
	_, res = attach_unattended(Spec{})
	testing.expect_value(t, res, Result.Busy)
	testing.expect_value(t, update(h1, Spec{}), Result.Busy)
	_, res = poll(h1) // mutation excludes observation too
	testing.expect_value(t, res, Result.Busy)
	testing.expect(t, !test_perform_action(h1, 1), "the probe is rejected while a mutation is active")
	g_registry.mutation = false
	testing.expect_value(t, update(h1, Spec{}), Result.Ok)
	gb := &g_graphs[h1.slot]
	testing.expect(t, gb.button == b1 && gb.menu == nil && gb.target == nil && gb.nrows == 0)
	testing.expect_value(t, text(intrinsics.objc_send(Id, b1, "title")), "")
	testing.expect_value(t, text(intrinsics.objc_send(Id, b1, "toolTip")), "")
	testing.expect(t, intrinsics.objc_send(Id, b1, "image") == nil)
	testing.expect(t, intrinsics.objc_send(Id, b1, "menu") == nil)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, b1, "imagePosition"), NS.Integer(IMAGE_NONE))

	// Detach and reuse: old handle and routes die, a fresh attachment is accepted.
	old := h1
	testing.expect_value(t, detach(h1), Result.Ok)
	testing.expect_value(t, detach(old), Result.Invalid_Handle)
	_, res = poll(old)
	testing.expect_value(t, res, Result.Invalid_Handle)
	testing.expect(t, !test_perform_action(old, 1))
	fresh := det_attach(t, &fx, spec1)
	testing.expect(t, fresh != old)
	testing.expect(t, !test_perform_action(old, 1))
	testing.expect(t, test_perform_action(fresh, 1))
	ev, res = poll(fresh)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.handle, fresh)

	after := app_snapshot()
	testing.expect_value(t, after, before)
	expect_unpublished(t, "lifecycle")
	g_marker = {int(g_registry.slots[fresh.slot].revision), int(g_registry.slots[h2.slot].revision)}
}

// ---- worker thread -------------------------------------------------------------------------------

@(test)
detached_worker_rejection :: proc(t: ^testing.T) {
	testing.expect(t, !on_main(), "this test must run on a worker thread (ODIN_TEST_INLINE=false)")
	reg := g_registry
	h, res := attach_unattended(Spec{title = "x\x00y", sections = []Section{{}, {}}})
	testing.expect_value(t, res, Result.Wrong_Thread)
	testing.expect_value(t, h, Handle{})
	testing.expect(t, !test_perform_action(Handle{1, 1}, 1))
	testing.expect(t, g_registry == reg)
	testing.expect_value(t, g_acquired, [Kind]int{})
	expect_unpublished(t, "worker")
}

// ---- failure injection -----------------------------------------------------------------------------

// lifetime: the published graph owns the button except for the duration of attach/update/detach.
det_click :: proc(g: ^Graph) -> bool {
	action := intrinsics.objc_send(NS.SEL, g.button, "action")
	target := intrinsics.objc_send(Id, g.button, "target")
	return action != nil && target != nil && intrinsics.objc_send(bool, g.button, "sendAction:to:", action, target)
}

det_no_visible_windows :: proc(t: ^testing.T, baseline: Det_Snapshot) {
	after := app_snapshot()
	testing.expect(t, after.active == baseline.active && after.policy == baseline.policy, "activation changed")
	app := existing_app()
	windows := intrinsics.objc_send(Id, app, "windows")
	testing.expect(t, windows != nil, "NSApp.windows must be available")
	for i in 0 ..< after.windows {
		win := intrinsics.objc_send(Id, windows, "objectAtIndex:", NS.UInteger(i))
		testing.expect(t, win != nil && !intrinsics.objc_send(bool, win, "isVisible"), "a window became visible")
	}
	expect_unpublished(t, "window check")
}

det_snapshot_ok :: proc(t: ^testing.T, h: Handle, snap: Graph, label: string, k: int) {
	g := &g_graphs[h.slot]
	testing.expectf(t, g^ == snap, "%s: ordinal %d changed installed identities", label, k)
	testing.expectf(t, intrinsics.objc_send(Id, g.button, "menu") == (nil if snap.clicks else snap.menu), "%s: ordinal %d changed the installed menu", label, k)
	if snap.clicks {
		testing.expect_value(t, intrinsics.objc_send(Id, g.button, "target"), snap.target)
		testing.expect_value(t, intrinsics.objc_send(NS.SEL, g.button, "action"), ObjC.sel_registerName("togglePopover:"))
	}
}

// Fails every reached acquisition ordinal of a detached attach once from an equivalent state.
det_exhaust_attach :: proc(t: ^testing.T, fx: ^Fixture, spec: Spec, label: string) -> int {
	baseline := app_snapshot()
	fault_reset(0)
	g_seam_trace, g_seam_n = true, 0
	h, res := attach_unattended(spec)
	g_seam_trace = false
	n := g_fault_n
	testing.expectf(t, res == .Ok && n >= MIN_FAULT_ATTEMPTS && n <= SEAM_MAX, "%s: baseline attach (%d attempts)", label, n)
	host_seam := false
	for i in 0 ..< min(g_seam_n, SEAM_MAX) {
		host_seam = host_seam || g_seams[i].name == "acquire_detached"
		testing.expectf(t, g_seams[i].name != "acquire_registered", "%s: registered seam reached", label)
	}
	testing.expectf(t, host_seam, "%s: button acquisition seam", label)
	det_no_visible_windows(t, baseline)
	if res == .Ok {
		testing.expect_value(t, detach(h), Result.Ok)
	}
	drain_pool()
	for k in 1 ..= n {
		before := balance()
		reg := g_registry
		acquired, dealloc := g_acquired, g_dealloc
		fault_reset(k)
		h2, res2 := attach_unattended(spec)
		seen := g_fault_n
		fault_reset(0)
		testing.expectf(t, res2 == .Native_Failure, "%s: ordinal %d of %d did not fail", label, k, n)
		testing.expectf(t, seen == k, "%s: ordinal %d stopped after %d attempts", label, k, seen)
		testing.expect_value(t, h2, Handle{})
		testing.expectf(t, balance() == before, "%s: ordinal %d leaked or double-released", label, k)
		testing.expectf(t, g_registry == reg, "%s: ordinal %d changed the registry", label, k)
		det_no_visible_windows(t, baseline)
		drain_pool()
		for kind in ([?]Kind{.Image, .Menu, .Target, .Button, .Panel, .Effect, .Content, .Pop_Button}) {
			testing.expectf(t, g_dealloc[kind] - dealloc[kind] == g_acquired[kind] - acquired[kind], "%s: ordinal %d %v deallocation witnesses", label, k, kind)
		}
	}
	fault_reset(n + 1)
	h3, res3 := attach_unattended(spec)
	attempts := g_fault_n
	fault_reset(0)
	testing.expectf(t, res3 == .Ok && attempts == n, "%s: N+1 succeeds after exactly %d attempts (%d)", label, n, attempts)
	det_no_visible_windows(t, baseline)
	if res3 == .Ok {
		testing.expect_value(t, detach(h3), Result.Ok)
	}
	drain_pool()
	det_no_visible_windows(t, baseline)
	return n
}

// The same for an update; every failure keeps the old publication and its queue.
det_exhaust_update :: proc(t: ^testing.T, fx: ^Fixture, from, to: Spec, label: string) -> int {
	baseline := app_snapshot()
	h := det_attach(t, fx, from)
	det_no_visible_windows(t, baseline)
	fault_reset(0)
	g_seam_trace, g_seam_n = true, 0
	res := update(h, to)
	g_seam_trace = false
	n := g_fault_n
	det_no_visible_windows(t, baseline)
	testing.expectf(t, res == .Ok && n >= MIN_FAULT_ATTEMPTS, "%s: baseline update (%d attempts)", label, n)
	testing.expect_value(t, update(h, from), Result.Ok)
	if from.popover {
		testing.expect(t, det_click(&g_graphs[h.slot]))
		testing.expect(t, g_registry.slots[h.slot].open)
	}
	det_no_visible_windows(t, baseline)
	drain_pool()
	idxs := []int{0, 3}
	for k in 1 ..= n {
		ids := seed_events(t, h, idxs)
		g := &g_graphs[h.slot]
		snap := g^
		before := balance()
		reg := g_registry
		acquired, dealloc := g_acquired, g_dealloc
		image_before := intrinsics.objc_send(Id, g.button, "image")
		frame: NS.Rect
		if snap.panel != nil {
			frame = intrinsics.objc_send(NS.Rect, snap.panel, "frame")
		}
		fault_reset(k)
		ures := update(h, to)
		seen := g_fault_n
		fault_reset(0)
		testing.expectf(t, ures == .Native_Failure, "%s: ordinal %d of %d did not fail", label, k, n)
		testing.expectf(t, seen == k, "%s: ordinal %d stopped after %d attempts", label, k, seen)
		testing.expectf(t, balance() == before, "%s: ordinal %d leaked or double-released", label, k)
		testing.expectf(t, g_registry == reg, "%s: ordinal %d changed generations, routes or queue", label, k)
		det_snapshot_ok(t, h, snap, label, k)
		if snap.panel != nil && g_graphs[h.slot].panel == snap.panel {
			testing.expect_value(t, intrinsics.objc_send(NS.Rect, snap.panel, "frame"), frame)
		}
		det_no_visible_windows(t, baseline)
		testing.expectf(t, intrinsics.objc_send(Id, g_graphs[h.slot].button, "image") == image_before, "%s: ordinal %d changed the button image", label, k)
		drain_events(t, h, ids, label)
		// The retained old menu still dispatches through the real selector.
		testing.expectf(t, test_perform_action(h, g_registry.slots[h.slot].routes[0].id), "%s: ordinal %d old menu dead", label, k)
		_, pres := poll(h)
		testing.expect_value(t, pres, Result.Ok)
		drain_pool()
		for kind in ([?]Kind{.Image, .Menu, .Target, .Button, .Panel, .Effect, .Content, .Pop_Button}) {
			testing.expectf(t, g_dealloc[kind] - dealloc[kind] == g_acquired[kind] - acquired[kind], "%s: ordinal %d %v deallocation witnesses", label, k, kind)
		}
	}
	fault_reset(n + 1)
	revision := g_registry.slots[h.slot].revision
	res = update(h, to)
	attempts := g_fault_n
	fault_reset(0)
	testing.expectf(t, res == .Ok && attempts == n, "%s: N+1 succeeds after exactly %d attempts (%d)", label, n, attempts)
	testing.expect_value(t, g_registry.slots[h.slot].revision, revision + 1)
	det_no_visible_windows(t, baseline)
	return n
}

@(test)
detached_faults :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer det_marker("faults")
	defer fx_cleanup(t, &fx)
	defer fault_reset(0)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	before := app_snapshot()
	f1, f2 := new(Det), new(Det)
	defer free(f1)
	defer free(f2)
	n_attach := det_exhaust_attach(t, &fx, det_spec(f1, "Détaché", 0, true, true, 5), "detached attach")
	n_update := det_exhaust_update(t, &fx, det_spec(f1, "Old", 0, true, true, 5), det_spec(f2, "New", 0, false, true, 31), "detached update")
	testing.expect(t, n_attach >= MIN_FAULT_ATTEMPTS && n_update >= MIN_FAULT_ATTEMPTS)
	g_marker = {n_attach, n_update}
	// Invalid specs report Bad_Input without acquiring anything.
	acquired := g_acquired
	bad := Spec{title = "x\x00y"}
	_, res := attach_unattended(bad)
	testing.expect_value(t, res, Result.Bad_Input)
	testing.expect_value(t, g_acquired, acquired)
	testing.expect_value(t, app_snapshot(), before)
	expect_unpublished(t, "faults")
}

// ---- capacity, slot reuse and dispatch ---------------------------------------------------------------

Cb_Seen :: struct {
	n:  int,
	ev: Event,
}

det_cb :: proc(ev: Event, user: rawptr) {
	s := (^Cb_Seen)(user)
	s.n += 1
	s.ev = ev
}

// Fills every slot with detached attachments, rejects one more without side effects, frees a
// middle slot and reuses it under a new lifetime, and delivers a real menu action through
// dispatch_one. Detaching one attachment must never disturb another.
@(test)
detached_capacity :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer det_marker("capacity")
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	before := app_snapshot()
	f := new(Det)
	defer free(f)
	spec := det_spec(f, "Cap", 0, true, true, 3)
	hs: [MAX_SLOTS]Handle
	for i in 0 ..< MAX_SLOTS {
		hs[i] = det_attach(t, &fx, spec)
	}
	testing.expect_value(t, int(g_acquired[.Button]), MAX_SLOTS)
	acquired, reg := g_acquired, g_registry
	extra, res := attach_unattended(spec)
	testing.expect_value(t, res, Result.Capacity)
	testing.expect_value(t, extra, Handle{})
	testing.expect_value(t, g_acquired, acquired)
	testing.expect(t, g_registry == reg, "a rejected attach changes nothing")

	// A pending event of a neighbour survives a detach of the middle slot.
	mid := hs[MAX_SLOTS / 2]
	next := hs[MAX_SLOTS / 2 + 1]
	testing.expect(t, test_perform_action(next, 1))
	testing.expect_value(t, detach(mid), Result.Ok)
	ev, pres := poll(next)
	testing.expect_value(t, pres, Result.Ok)
	testing.expect_value(t, ev, Event{next, 1, 1})
	testing.expect(t, !test_perform_action(mid, 1))
	testing.expect(t, test_perform_action(hs[0], 3))

	// The vacated slot is reused with a fresh lifetime; the old handle stays dead.
	again := det_attach(t, &fx, spec)
	testing.expect_value(t, again.slot, mid.slot)
	testing.expect(t, again.lifetime != mid.lifetime)
	testing.expect_value(t, update(mid, spec), Result.Invalid_Handle)
	testing.expect(t, !test_perform_action(mid, 1))

	// dispatch_one delivers the real action synchronously, then reports an empty queue.
	testing.expect(t, test_perform_action(again, 3))
	seen: Cb_Seen
	testing.expect_value(t, dispatch_one(again, det_cb, &seen), Result.Ok)
	testing.expect_value(t, seen.n, 1)
	testing.expect_value(t, seen.ev, Event{again, u64(again.lifetime), 3})
	testing.expect_value(t, dispatch_one(again, det_cb, &seen), Result.Empty)
	testing.expect_value(t, seen.n, 1)
	testing.expect_value(t, dispatch_one(mid, det_cb, &seen), Result.Invalid_Handle)

	// The reused attachment is the 17th handle and does not fit the fixture's tracking
	// array, so it is detached explicitly.
	testing.expect_value(t, detach(again), Result.Ok)
	testing.expect_value(t, app_snapshot(), before)
	expect_unpublished(t, "capacity")
	g_marker = {MAX_SLOTS, int(again.slot)}
}
