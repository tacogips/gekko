#+test
package status_item

// Facade tests. `worker_rejection` runs on a worker thread. The four scenarios (hosted,
// fresh_accessory, fault_injection, stress_witness) must each run alone on the main
// thread (`-define:ODIN_TEST_INLINE=true -define:ODIN_TEST_NAMES=status_item.<name>`):
// they own process-global AppKit state. They create only transient status items, always
// removed through deferred cleanup, and never open menus or touch other applications.
// Failures use testing.expect* (never fail_now) so cleanup always runs.

import "base:intrinsics"
import "core:testing"
import st "state"
import NS "core:sys/darwin/Foundation"

Fix_Spec :: struct {
	a:    [2]Row,
	b:    [1]Row,
	secs: [2]Section,
	px:   [24]u8,
}

// Two sections (three actions, one disabled, one checked) and a 3x2 translucent icon.
fix_init :: proc(f: ^Fix_Spec, title: string, checked: bool, with_icon := true, template := true) -> Spec {
	f.a = {
		{kind = .Action, id = 11, title = "Open ✓ ö", enabled = true, checked = checked},
		{kind = .Action, id = 12, title = "Disabled", enabled = false},
	}
	f.b = {{kind = .Action, id = 13, title = "Quit", enabled = true}}
	f.secs = {{f.a[:]}, {f.b[:]}}
	for i in 0 ..< 24 {
		f.px[i] = u8(10 * (i + 1))
	}
	s := Spec{title = title, tooltip = "Tip ✓", sections = f.secs[:]}
	if with_icon {
		s.icon = Icon{3, 2, 2, f.px[:], template}
	}
	return s
}

// Copies `s` into caller-owned mutable storage and returns a string aliasing that storage.
put :: proc(buf: []u8, s: string) -> string {
	n := copy(buf, s)
	return string(buf[:n])
}

// Reads the native button, tooltip, first menu item and bitmap of `h` and compares them with
// the values the caller originally supplied (the caller's own buffers may have changed since).
expect_native_copy :: proc(t: ^testing.T, h: Handle, title, tip, row_title: string, px: ^[24]u8) {
	button := button_of(h)
	testing.expect(t, button != nil)
	if button == nil {
		return
	}
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), title)
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "toolTip")), tip)
	img := intrinsics.objc_send(Id, button, "image")
	testing.expect(t, img != nil)
	if img != nil {
		reps := intrinsics.objc_send(Id, img, "representations")
		rep := intrinsics.objc_send(Id, reps, "objectAtIndex:", NS.UInteger(0))
		data := intrinsics.objc_send([^]u8, rep, "bitmapData")
		stride := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerRow"))
		testing.expect(t, data != nil && stride >= 12)
		if data != nil && stride >= 12 {
			for y in 0 ..< 2 {
				for x in 0 ..< 12 {
					testing.expectf(t, data[y * stride + x] == px[y * 12 + x], "copied pixel byte %d,%d", y, x)
				}
			}
		}
	}
	menu := g_graphs[h.slot].menu
	testing.expect(t, menu != nil)
	if menu != nil {
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(0))
		testing.expect_value(t, text(intrinsics.objc_send(Id, item, "title")), row_title)
		testing.expect(t, intrinsics.objc_send(bool, item, "isEnabled"))
	}
}

// Asserts title, imagePosition, image presence and the template flag of one item state.
expect_button :: proc(t: ^testing.T, h: Handle, title: string, pos: int, has_image, template: bool) {
	b := button_of(h)
	testing.expect(t, b != nil)
	if b == nil {
		return
	}
	testing.expect_value(t, text(intrinsics.objc_send(Id, b, "title")), title)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, b, "imagePosition"), NS.Integer(pos))
	img := intrinsics.objc_send(Id, b, "image")
	testing.expect_value(t, img != nil, has_image)
	if has_image && img != nil {
		testing.expect_value(t, intrinsics.objc_send(bool, img, "isTemplate"), template)
	}
}

Fixture :: struct {
	hs: [MAX_SLOTS]Handle,
	n:  int,
}

fx_attach :: proc(t: ^testing.T, fx: ^Fixture, spec: Spec) -> Handle {
	h, res := attach(spec)
	testing.expect_value(t, res, Result.Ok)
	if res == .Ok && fx.n < len(fx.hs) {
		fx.hs[fx.n] = h
		fx.n += 1
	}
	return h
}

// Detaches every tracked handle that is still live and verifies that no native status
// item, retained object or guard outlives the scenario.
fx_cleanup :: proc(t: ^testing.T, fx: ^Fixture) {
	for i in 0 ..< fx.n {
		if st.slot_of(&g_registry, fx.hs[i]) != nil {
			testing.expect_value(t, detach(fx.hs[i]), Result.Ok)
		}
	}
	fx.n = 0
	for i in 0 ..< MAX_SLOTS {
		testing.expectf(t, !g_registry.slots[i].live, "slot %d still live", i)
	}
	testing.expect_value(t, g_status_registered, g_status_removed)
	for k in Kind {
		testing.expectf(t, g_acquired[k] == g_released[k], "unbalanced %v: %d acquired, %d released", k, g_acquired[k], g_released[k])
	}
	testing.expect(t, !g_registry.mutation && !g_registry.dispatch && !g_registry.pump && !g_registry.action)
}

require_main :: proc(t: ^testing.T) -> bool {
	ok := on_main()
	testing.expect(t, ok, "this scenario must run with ODIN_TEST_INLINE=true on the main thread")
	return ok
}

text :: proc(s: Id) -> string {
	if s == nil {
		return ""
	}
	return string(intrinsics.objc_send(cstring, s, "UTF8String"))
}

new_object :: proc() -> Id {
	return intrinsics.objc_send(Id, intrinsics.objc_send(Id, class_id("NSObject"), "alloc"), "init")
}

new_menu_fixture :: proc() -> Id {
	return intrinsics.objc_send(Id, intrinsics.objc_send(Id, class_id("NSMenu"), "alloc"), "init")
}

drain_pool :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	pool->drain()
}

button_of :: proc(h: Handle) -> Id {
	g := &g_graphs[h.slot]
	if g.item == nil {
		return nil
	}
	return intrinsics.objc_send(Id, g.item, "button")
}

// ---- worker thread --------------------------------------------------------------------

@(test)
worker_rejection :: proc(t: ^testing.T) {
	testing.expect(t, !on_main(), "this test must run on a worker thread (ODIN_TEST_INLINE=false)")
	before := g_outcomes
	bad_spec := Spec{title = "x\x00y", sections = []Section{{}, {}}}
	h, res := attach(bad_spec)
	testing.expect_value(t, res, Result.Wrong_Thread)
	testing.expect_value(t, h, Handle{})
	testing.expect_value(t, update(Handle{99, 0}, bad_spec), Result.Wrong_Thread)
	testing.expect_value(t, detach(Handle{99, 0}), Result.Wrong_Thread)
	_, res = poll(Handle{99, 0})
	testing.expect_value(t, res, Result.Wrong_Thread)
	_, res = take_overflow(Handle{99, 0})
	testing.expect_value(t, res, Result.Wrong_Thread)
	testing.expect_value(t, dispatch_one(Handle{99, 0}, nil, nil), Result.Wrong_Thread)
	testing.expect(t, !test_perform_action(Handle{99, 0}, 11))
	testing.expect_value(t, begin_accessory(), Result.Wrong_Thread)
	_, res = pump_once(-5)
	testing.expect_value(t, res, Result.Wrong_Thread)
	// The native action refuses before any state or Objective-C access.
	imp_action(nil, nil, nil)
	testing.expect_value(t, g_outcomes, before)
	testing.expect(t, !g_registry.mutation && !g_registry.dispatch && !g_registry.pump && !g_registry.action)
	testing.expect_value(t, g_fault_n, 0)
	testing.expect_value(t, g_status_registered, 0)
}

// ---- hosted -----------------------------------------------------------------------------

Cb_Ctx :: struct {
	nested:    Result,
	pumped:    Result,
	polled:    Result,
	updated:   Result,
	detached:  Result,
	attached:  Result,
	stale:     Result,
	new_h:     Handle,
	calls:     int,
	delivered: Event,
}

reentrant_cb :: proc(ev: Event, user: rawptr) {
	c := (^Cb_Ctx)(user)
	c.calls += 1
	c.delivered = ev
	c.nested = dispatch_one(ev.handle, reentrant_cb, user)
	_, c.pumped = pump_once(0)
	_, c.polled = poll(ev.handle)
	c.updated = update(ev.handle, Spec{title = "inside"})
	c.detached = detach(ev.handle)
	c.new_h, c.attached = attach(Spec{title = "reuse"})
	c.stale = update(ev.handle, Spec{})
}

@(test)
hosted :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	testing.expect(t, existing_app() == nil)
	_, res := attach(Spec{})
	testing.expect_value(t, res, Result.Missing_App)
	// Busy still outranks a missing application.
	g_registry.mutation = true
	_, res = attach(Spec{})
	testing.expect_value(t, res, Result.Busy)
	g_registry.mutation = false

	// A host application with its own delegate, policy, menu and running state.
	app := intrinsics.objc_send(Id, class_id("NSApplication"), "sharedApplication")
	testing.expect(t, app != nil)
	if app == nil {
		return
	}
	delegate := new_object()
	defer intrinsics.objc_send(nil, delegate, "release")
	intrinsics.objc_send(nil, app, "setDelegate:", delegate)
	defer intrinsics.objc_send(nil, app, "setDelegate:", Id(nil))
	policy := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	// A non-nil transient host main menu, restored (and released) on every exit.
	prev_main := intrinsics.objc_send(Id, app, "mainMenu")
	menu0 := new_menu_fixture()
	testing.expect(t, menu0 != nil)
	intrinsics.objc_send(nil, app, "setMainMenu:", menu0)
	defer {
		intrinsics.objc_send(nil, app, "setMainMenu:", prev_main)
		intrinsics.objc_send(nil, menu0, "release")
	}
	testing.expect(t, intrinsics.objc_send(Id, app, "mainMenu") == menu0)
	active := intrinsics.objc_send(bool, app, "isActive")
	host_unchanged :: proc(tt: ^testing.T, a, d, m: Id, pol: NS.Integer, act: bool) {
		testing.expect(tt, intrinsics.objc_send(Id, a, "delegate") == d)
		testing.expect_value(tt, intrinsics.objc_send(NS.Integer, a, "activationPolicy"), pol)
		testing.expect(tt, intrinsics.objc_send(Id, a, "mainMenu") == m)
		testing.expect(tt, !intrinsics.objc_send(bool, a, "isRunning"))
		testing.expect_value(tt, intrinsics.objc_send(bool, a, "isActive"), act)
	}

	f: Fix_Spec
	h := fx_attach(t, &fx, fix_init(&f, "Title é", true))
	testing.expect_value(t, h, Handle{0, 1})
	g := &g_graphs[h.slot]
	button := button_of(h)
	testing.expect(t, button != nil)
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), "Title é")
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "toolTip")), "Tip ✓")
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, button, "imagePosition"), NS.Integer(IMAGE_LEFT))
	img := intrinsics.objc_send(Id, button, "image")
	testing.expect(t, img != nil && img == g.image)
	testing.expect(t, intrinsics.objc_send(bool, img, "isTemplate"))
	size := intrinsics.objc_send(Size, img, "size")
	testing.expect_value(t, size, Size{1.5, 1.0}) // 3x2 pixels at scale 2
	reps := intrinsics.objc_send(Id, img, "representations")
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, reps, "count"), NS.UInteger(1))
	rep := intrinsics.objc_send(Id, reps, "objectAtIndex:", NS.UInteger(0))
	data := intrinsics.objc_send([^]u8, rep, "bitmapData")
	stride := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerRow"))
	testing.expect(t, data != nil && stride >= 12)
	if data != nil && stride >= 12 {
		for y in 0 ..< 2 {
			for x in 0 ..< 12 {
				testing.expectf(t, data[y * stride + x] == f.px[y * 12 + x], "pixel byte %d,%d", y, x)
			}
		}
	}
	menu := intrinsics.objc_send(Id, g.item, "menu")
	testing.expect(t, menu != nil && menu == g.menu)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, menu, "numberOfItems"), NS.Integer(4))
	testing.expect(t, !intrinsics.objc_send(bool, menu, "autoenablesItems"))
	wants := [4]struct {
		title: string,
		sep:   bool,
		on:    bool,
		state: NS.Integer,
	}{{"Open ✓ ö", false, true, 1}, {"Disabled", false, false, 0}, {"", true, false, 0}, {"Quit", false, true, 0}}
	for w, i in wants {
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(i))
		testing.expect(t, item == g.rows[i])
		testing.expect_value(t, intrinsics.objc_send(bool, item, "isSeparatorItem"), w.sep)
		if w.sep {
			testing.expect(t, intrinsics.objc_send(Id, item, "target") == nil)
			continue
		}
		testing.expect_value(t, text(intrinsics.objc_send(Id, item, "title")), w.title)
		testing.expect_value(t, intrinsics.objc_send(bool, item, "isEnabled"), w.on)
		testing.expect_value(t, intrinsics.objc_send(NS.Integer, item, "state"), w.state)
		testing.expect(t, intrinsics.objc_send(Id, item, "target") == g.target)
	}
	host_unchanged(t, app, delegate, menu0, policy, active)

	// Caller-owned strings and pixels are copied: scribble over every caller buffer after
	// attach and after update returned, and re-read the native objects each time.
	{
		tbuf, kbuf, rbuf: [16]u8
		px: [24]u8
		rows: [1]Row
		secs: [1]Section
		for i in 0 ..< 24 {
			px[i] = u8(200 - i)
		}
		rows[0] = Row{kind = .Action, id = 21, title = put(rbuf[:], "Row ö"), enabled = true}
		secs[0] = Section{rows[:]}
		spec := Spec {
			title    = put(tbuf[:], "Mut é"),
			tooltip  = put(kbuf[:], "Tip ö"),
			sections = secs[:],
			icon     = Icon{3, 2, 2, px[:], true},
		}
		want := px
		h2 := fx_attach(t, &fx, spec)
		for i in 0 ..< 16 {
			tbuf[i], kbuf[i], rbuf[i] = 'X', 'Y', 'Z'
		}
		for i in 0 ..< 24 {
			px[i] = 0xEE
		}
		rows[0].id, rows[0].enabled = 99, false
		expect_native_copy(t, h2, "Mut é", "Tip ö", "Row ö", &want)

		spec.title = put(tbuf[:], "Upd ü")
		spec.tooltip = put(kbuf[:], "Tap ü")
		rows[0] = Row{kind = .Action, id = 22, title = put(rbuf[:], "Row ü"), enabled = true}
		for i in 0 ..< 24 {
			px[i] = u8(7 * i + 1)
		}
		want = px
		testing.expect_value(t, update(h2, spec), Result.Ok)
		for i in 0 ..< 16 {
			tbuf[i], kbuf[i], rbuf[i] = 'X', 'Y', 'Z'
		}
		for i in 0 ..< 24 {
			px[i] = 0xEE
		}
		rows[0].id, rows[0].enabled = 99, false
		expect_native_copy(t, h2, "Upd ü", "Tap ü", "Row ü", &want)
		// The native action still reports the id that was copied, not the scribbled one.
		intrinsics.objc_send(nil, g_graphs[h2.slot].menu, "performActionForItemAtIndex:", NS.Integer(0))
		e2, p2 := poll(h2)
		testing.expect_value(t, p2, Result.Ok)
		testing.expect_value(t, e2.id, u64(22))
		testing.expect_value(t, detach(h2), Result.Ok)
		host_unchanged(t, app, delegate, menu0, policy, active)
	}

	// Real target-action wiring through the owned menu.
	intrinsics.objc_send(nil, menu, "performActionForItemAtIndex:", NS.Integer(0))
	ev, pres := poll(h)
	testing.expect_value(t, pres, Result.Ok)
	testing.expect_value(t, ev, Event{h, 1, 11})
	_, pres = poll(h)
	testing.expect_value(t, pres, Result.Empty)

	// Exercise the test facade against the installed menu and its guards.
	testing.expect(t, !test_perform_action(Handle{}, 11))
	testing.expect(t, !test_perform_action(h, 12))
	testing.expect(t, !test_perform_action(h, 999))
	// Reject a graph whose menu is no longer installed or whose row target changed.
	guard_outcomes := g_outcomes
	intrinsics.objc_send(nil, g.item, "setMenu:", Id(nil))
	testing.expect(t, !test_perform_action(h, 11))
	testing.expect_value(t, g_outcomes, guard_outcomes)
	intrinsics.objc_send(nil, g.item, "setMenu:", g.menu)
	intrinsics.objc_send(nil, g.rows[0], "setTarget:", Id(nil))
	testing.expect(t, !test_perform_action(h, 11))
	testing.expect_value(t, g_outcomes, guard_outcomes)
	intrinsics.objc_send(nil, g.rows[0], "setTarget:", g.target)
	g_registry.mutation = true
	testing.expect(t, !test_perform_action(h, 11))
	testing.expect_value(t, g_outcomes, guard_outcomes)
	g_registry.mutation = false
	g_registry.action = true
	before_probe := g_outcomes
	testing.expect(t, !test_perform_action(h, 11))
	testing.expect_value(t, g_outcomes, before_probe)
	g_registry.action = false
	_, pres = poll(h)
	testing.expect_value(t, pres, Result.Empty)
	testing.expect(t, test_perform_action(h, 11))
	testing.expect(t, test_perform_action(h, 13))
	ev, pres = poll(h)
	testing.expect_value(t, pres, Result.Ok)
	testing.expect_value(t, ev, Event{h, 1, 11})
	ev, pres = poll(h)
	testing.expect_value(t, pres, Result.Ok)
	testing.expect_value(t, ev, Event{h, 1, 13})
	_, pres = poll(h)
	testing.expect_value(t, pres, Result.Empty)

	// Direct challenges with retained old pairs after a same-content replacement.
	old_target := retain(.Target, g.target)
	old_row0 := retain(.Menu_Item, g.rows[0])
	old_row2 := retain(.Menu_Item, g.rows[2])
	defer release(.Target, old_target)
	defer release(.Menu_Item, old_row0)
	defer release(.Menu_Item, old_row2)
	testing.expect_value(t, update(h, fix_init(&f, "Title é", true)), Result.Ok)
	testing.expect_value(t, g_registry.slots[0].revision, u64(2))
	g = &g_graphs[h.slot]
	cur := g.target
	testing.expect(t, cur != old_target)
	outcome := proc(self, sender: Id) -> st.Send_Outcome {return action_received(self, sender)}
	testing.expect_value(t, outcome(old_target, old_row0), st.Send_Outcome.Stale)
	testing.expect_value(t, outcome(old_target, g.rows[0]), st.Send_Outcome.Stale)
	testing.expect_value(t, outcome(cur, old_row0), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(cur, nil), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(nil, g.rows[0]), st.Send_Outcome.Foreign)
	stranger := new_object()
	defer intrinsics.objc_send(nil, stranger, "release")
	testing.expect_value(t, outcome(cur, stranger), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(stranger, g.rows[0]), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(cur, g.rows[1]), st.Send_Outcome.Disabled)
	testing.expect_value(t, outcome(cur, g.rows[2]), st.Send_Outcome.Invalid_Row)
	_, pres = poll(h)
	testing.expect_value(t, pres, Result.Empty) // nothing above delivered
	testing.expect_value(t, outcome(cur, g.rows[3]), st.Send_Outcome.Accepted)
	// A busy native action is refused before anything else.
	g_registry.mutation = true
	testing.expect_value(t, outcome(cur, g.rows[0]), st.Send_Outcome.Busy)
	g_registry.mutation = false
	ev, pres = poll(h)
	testing.expect_value(t, ev, Event{h, 2, 13})

	// Both clearing orders, with a non-template icon first (template = false is honoured) and
	// every one of the four states asserted: both, image only, title only, neither.
	testing.expect_value(t, update(h, fix_init(&f, "Both", false, true, false)), Result.Ok)
	expect_button(t, h, "Both", IMAGE_LEFT, true, false)
	testing.expect_value(t, update(h, fix_init(&f, "", false, true, false)), Result.Ok)
	expect_button(t, h, "", IMAGE_ONLY, true, false)
	testing.expect_value(t, update(h, fix_init(&f, "", false, false)), Result.Ok)
	expect_button(t, h, "", IMAGE_NONE, false, false)
	testing.expect_value(t, update(h, fix_init(&f, "Both", false, true, true)), Result.Ok)
	expect_button(t, h, "Both", IMAGE_LEFT, true, true)
	testing.expect_value(t, update(h, fix_init(&f, "Only text", false, false)), Result.Ok)
	expect_button(t, h, "Only text", IMAGE_NONE, false, false)
	testing.expect_value(t, update(h, fix_init(&f, "", false, false)), Result.Ok)
	expect_button(t, h, "", IMAGE_NONE, false, false)

	// Clearing image and title independently: image only, title only, neither.
	s := fix_init(&f, "", false)
	testing.expect_value(t, update(h, s), Result.Ok)
	button = button_of(h)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, button, "imagePosition"), NS.Integer(IMAGE_ONLY))
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), "")
	testing.expect(t, intrinsics.objc_send(Id, button, "image") != nil)
	s = fix_init(&f, "Only text", false, false)
	testing.expect_value(t, update(h, s), Result.Ok)
	testing.expect(t, intrinsics.objc_send(Id, button, "image") == nil)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, button, "imagePosition"), NS.Integer(IMAGE_NONE))
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), "Only text")
	s.title, s.tooltip, s.sections = "", "", nil
	testing.expect_value(t, update(h, s), Result.Ok)
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), "")
	testing.expect(t, intrinsics.objc_send(Id, button, "toolTip") == nil)
	testing.expect(t, intrinsics.objc_send(Id, button, "image") == nil)
	testing.expect(t, g_graphs[h.slot].menu == nil && g_graphs[h.slot].target == nil)
	testing.expect(t, intrinsics.objc_send(Id, g_graphs[h.slot].item, "menu") == nil)
	// A rejected replacement preserves the committed state.
	testing.expect_value(t, update(h, fix_init(&f, "again", true)), Result.Ok)
	rev := g_registry.slots[0].revision
	g = &g_graphs[h.slot]
	menu_before, target_before, item_before := g.menu, g.target, g.item
	bad := fix_init(&f, "bad", true)
	f.b[0].id = 11 // duplicate across sections
	testing.expect_value(t, update(h, bad), Result.Bad_Input)
	testing.expect_value(t, g_registry.slots[0].revision, rev)
	testing.expect(t, g.menu == menu_before && g.target == target_before && g.item == item_before)
	testing.expect_value(t, text(intrinsics.objc_send(Id, button_of(h), "title")), "again")
	// Precedence: invalid handle outranks a bad spec; a stale handle never indexes.
	testing.expect_value(t, update(Handle{0, 99}, bad), Result.Invalid_Handle)
	testing.expect_value(t, update(Handle{1000, 1}, bad), Result.Invalid_Handle)

	// Accessory takeover and non-owner pump are rejected; the host is untouched.
	testing.expect_value(t, begin_accessory(), Result.Existing_App)
	_, res = pump_once(0)
	testing.expect_value(t, res, Result.Not_Owner)
	host_unchanged(t, app, delegate, menu0, policy, active)

	// Callback reentrancy: nested dispatch and pump are refused, the rest is allowed.
	ev2 := fix_init(&f, "cb", false)
	testing.expect_value(t, update(h, ev2), Result.Ok)
	intrinsics.objc_send(nil, g_graphs[h.slot].menu, "performActionForItemAtIndex:", NS.Integer(0))
	ctx: Cb_Ctx
	testing.expect_value(t, dispatch_one(h, nil, &ctx), Result.Bad_Input)
	testing.expect_value(t, dispatch_one(Handle{}, nil, &ctx), Result.Invalid_Handle)
	testing.expect_value(t, dispatch_one(h, reentrant_cb, &ctx), Result.Ok)
	testing.expect_value(t, ctx.calls, 1)
	testing.expect_value(t, ctx.nested, Result.Busy)
	testing.expect_value(t, ctx.pumped, Result.Busy)
	testing.expect_value(t, ctx.polled, Result.Empty)
	testing.expect_value(t, ctx.updated, Result.Ok)
	testing.expect_value(t, ctx.detached, Result.Ok)
	testing.expect_value(t, ctx.attached, Result.Ok)
	testing.expect_value(t, ctx.stale, Result.Invalid_Handle)
	testing.expect_value(t, ctx.new_h.slot, h.slot)
	testing.expect(t, ctx.new_h.lifetime > h.lifetime)
	testing.expect_value(t, ctx.delivered.id, u64(11))
	testing.expect(t, !g_registry.dispatch)
	if fx.n < len(fx.hs) {
		fx.hs[fx.n] = ctx.new_h
		fx.n += 1
	}
	_, pres = poll(h)
	testing.expect_value(t, pres, Result.Invalid_Handle)
	// After destruction the retained old pair never routes.
	testing.expect_value(t, detach(ctx.new_h), Result.Ok)
	testing.expect_value(t, outcome(old_target, old_row0), st.Send_Outcome.Stale)
	testing.expect_value(t, detach(ctx.new_h), Result.Invalid_Handle)
	drain_pool()
	host_unchanged(t, app, delegate, menu0, policy, active)
}

// ---- fresh accessory process --------------------------------------------------------------

@(test)
fresh_accessory :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	testing.expect(t, existing_app() == nil)
	_, res := pump_once(0)
	testing.expect_value(t, res, Result.Not_Owner)
	_, res = attach(Spec{})
	testing.expect_value(t, res, Result.Missing_App)
	testing.expect_value(t, begin_accessory(), Result.Ok)
	app := existing_app()
	testing.expect(t, app != nil)
	if app == nil {
		return
	}
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, app, "activationPolicy"), NS.Integer(POLICY_ACCESSORY))
	testing.expect(t, intrinsics.objc_send(Id, app, "delegate") == nil)
	testing.expect(t, !intrinsics.objc_send(bool, app, "isActive"))
	testing.expect_value(t, begin_accessory(), Result.Existing_App)
	f: Fix_Spec
	h := fx_attach(t, &fx, fix_init(&f, "Resident", false))
	// Bounded waits; an incidental startup event is allowed but never required.
	for ms in ([?]int{0, 1, 5}) {
		status, pres := pump_once(ms)
		testing.expect_value(t, pres, Result.Ok)
		testing.expect(t, status == .Idle || status == .Dispatched)
	}
	_, res = pump_once(-1)
	testing.expect_value(t, res, Result.Bad_Input)
	_, res = pump_once(1001)
	testing.expect_value(t, res, Result.Bad_Input)
	// A process-local application-defined event reaches the pump.
	ev := intrinsics.objc_send(
		Id,
		class_id("NSEvent"),
		"otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
		NS.UInteger(15), // NSEventTypeApplicationDefined
		Size{0, 0},
		NS.UInteger(0),
		f64(0),
		NS.Integer(0),
		Id(nil),
		i16(0),
		NS.Integer(0),
		NS.Integer(0),
	)
	testing.expect(t, ev != nil)
	intrinsics.objc_send(nil, app, "postEvent:atStart:", ev, bool(true))
	dispatched := false
	for _ in 0 ..< 10 {
		status, pres := pump_once(10)
		testing.expect_value(t, pres, Result.Ok)
		if status == .Dispatched {
			dispatched = true
			break
		}
	}
	testing.expect(t, dispatched, "the posted event was never dispatched")
	// The loop never activates the application.
	testing.expect(t, !intrinsics.objc_send(bool, app, "isActive"))
	testing.expect(t, intrinsics.objc_send(Id, app, "delegate") == nil)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, app, "activationPolicy"), NS.Integer(POLICY_ACCESSORY))
	// Preflight order, including a running loop presented by a private fixture.
	testing.expect_value(t, pump_preflight(false, true, -1), Result.Not_Owner)
	testing.expect_value(t, pump_preflight(true, true, -1), Result.Running)
	testing.expect_value(t, pump_preflight(true, false, -1), Result.Bad_Input)
	testing.expect_value(t, pump_preflight(true, false, 1000), Result.Ok)
	// A busy pump reports Busy before ownership.
	g_registry.pump = true
	_, res = pump_once(0)
	testing.expect_value(t, res, Result.Busy)
	g_registry.pump = false
	// Menu activation still queues events while resident.
	intrinsics.objc_send(nil, g_graphs[h.slot].menu, "performActionForItemAtIndex:", NS.Integer(0))
	e, pres := poll(h)
	testing.expect_value(t, pres, Result.Ok)
	testing.expect_value(t, e.id, u64(11))
	drain_pool()
}

// ---- fault injection ------------------------------------------------------------------------

balance :: proc() -> [Kind]int {
	b: [Kind]int
	for k in Kind {
		b[k] = g_acquired[k] - g_released[k]
	}
	return b
}

@(test)
fault_injection :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	defer fault_reset(0)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)

	// Legacy single-image paths, exhaustively: every ordinal 1..N fails once from an
	// equivalent state, then N+1 succeeds after exactly N attempts.
	f, f2: Fix_Spec
	n_attach, _ := exhaust_attach(t, &fx, fix_init(&f, "Title", true), "legacy attach")
	testing.expect(t, n_attach >= 10, "the legacy attach path reaches its seams")
	n_noimg, _ := exhaust_attach(t, &fx, fix_init(&f, "Title", true, false), "legacy attach without icon")
	testing.expect(t, n_noimg < n_attach)
	n_update := exhaust_update(t, &fx, fix_init(&f, "Old", true), fix_init(&f2, "New", false), []int{0, 3}, "legacy update")
	testing.expect(t, n_update >= 10)
	n_remove := exhaust_update(t, &fx, fix_init(&f, "Old", true), fix_init(&f2, "New", false, false), []int{0, 3}, "legacy icon removal")
	testing.expect(t, n_remove < n_update, "removing the icon needs fewer acquisitions")

	// Deadline setup failure leaves the loop usable.
	fault_reset(1)
	_, res := pump_once(5)
	fault_reset(0)
	testing.expect_value(t, res, Result.Native_Failure)
	_, res = pump_once(0)
	testing.expect_value(t, res, Result.Ok)
	drain_pool()
}

// ---- repeated lifecycle with deallocation witnesses -------------------------------------

@(test)
stress_witness :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	f: Fix_Spec
	for i in 0 ..< 150 {
		h, res := attach(fix_init(&f, "Cycle", i % 2 == 0, i % 3 != 0))
		testing.expect_value(t, res, Result.Ok)
		if res != .Ok {
			break
		}
		fx.hs[0], fx.n = h, 1
		for j in 0 ..< 3 {
			testing.expect_value(t, update(h, fix_init(&f, "Next", j % 2 == 0, j != 1)), Result.Ok)
			testing.expect(t, g_acquired[.Menu] - g_released[.Menu] <= 1)
			testing.expect(t, g_acquired[.Image] - g_released[.Image] <= 1)
			testing.expect(t, g_acquired[.Target] - g_released[.Target] <= 1)
		}
		testing.expect_value(t, detach(h), Result.Ok)
		fx.n = 0
		testing.expect_value(t, g_acquired[.Menu], g_released[.Menu])
		testing.expect_value(t, g_status_registered - g_status_removed, 0)
		if i % 10 == 0 {
			drain_pool()
		}
	}
	// Media: repeated replacement and teardown with two-representation images.
	ma, mb := new(Small), new(Small)
	defer free(ma)
	defer free(mb)
	items_a := []Item{{id = 1, enabled = true, image = true}, {id = 2, image = true, template = true}, {sep = true}, {id = 3, enabled = true, checked = true}}
	items_b := []Item{{id = 4, enabled = true, image = true, template = true}}
	for i in 0 ..< 40 {
		mode := Mode.Pair_Template if i % 2 == 0 else Mode.Pair
		h, res := attach(small_build(ma, items_a, items_b, mode, "Cycle", "Tip ✓"))
		testing.expect_value(t, res, Result.Ok)
		if res != .Ok {
			break
		}
		fx.hs[0], fx.n = h, 1
		for j in 0 ..< 2 {
			next := Mode.Legacy if j == 0 else Mode.None
			testing.expect_value(t, update(h, small_build(mb, items_b, items_a, next, "", "")), Result.Ok)
			testing.expect_value(t, update(h, small_build(ma, items_a, items_b, mode, "Again", "")), Result.Ok)
			testing.expect(t, g_acquired[.Image] - g_released[.Image] <= 1)
			testing.expect(t, g_acquired[.Menu] - g_released[.Menu] <= 1)
		}
		testing.expect_value(t, detach(h), Result.Ok)
		fx.n = 0
		testing.expect_value(t, g_status_registered - g_status_removed, 0)
		if i % 8 == 0 {
			drain_pool()
		}
	}
	drain_pool()
	for k in Kind {
		testing.expect_value(t, g_acquired[k], g_released[k])
	}
	testing.expect(t, g_acquired[.Rep] > 0 && g_acquired[.String] > 0)
	testing.expect(t, g_acquired[.Menu] > 100 && g_acquired[.Target] > 100 && g_acquired[.Image] > 50)
	testing.expect_value(t, g_dealloc[.Menu], g_acquired[.Menu])
	testing.expect_value(t, g_dealloc[.Image], g_acquired[.Image])
	testing.expect_value(t, g_dealloc[.Target], g_acquired[.Target])
	testing.expect_value(t, g_status_registered, g_status_removed)
}

// ---- media fixtures ---------------------------------------------------------------------
//
// Expected data is always regenerated independently of the buffers handed to the API, so
// scribbling over or freeing caller storage after a call cannot change what is expected.

// Deterministic straight RGBA8 with transparent-but-colored and translucent pixels.
fill :: proc(b: []u8, seed: u32) {
	for i in 0 ..< len(b) {
		b[i] = u8((u32(i) * 31 + seed * 17 + u32(i / 4) * 7) % 251)
	}
	for p := 0; p * 4 + 3 < len(b); p += 1 {
		switch (u32(p) + seed) % 4 {
		case 0:
			b[p * 4 + 3] = 0
		case 1:
			b[p * 4 + 3] = 128
		case 2:
			b[p * 4 + 3] = u8(40 + seed % 100)
		case:
			b[p * 4 + 3] = 255
		}
	}
}

title_of :: proc(id: u64) -> string {
	switch id {
	case 1:
		return "One ✓"
	case 2:
		return "Two"
	case 3:
		return "Three"
	case 4:
		return "Four"
	case 5:
		return "Five"
	}
	return "Other"
}

Item :: struct {
	id:                                     u64,
	sep, enabled, checked, image, template: bool,
}

Mode :: enum {
	None,
	Pair,
	Pair_Template,
	Legacy,
	Legacy_Template,
}

// Caller-owned storage of one small spec: a 3x2 strip (6x4 at 2x), 2x2 row images (4x4 at 2x).
Small :: struct {
	rows: [8]Row,
	secs: [2]Section,
	s1:   [24]u8,
	s2:   [96]u8,
	r1:   [8][16]u8,
	r2:   [8][64]u8,
}

small_put :: proc(f: ^Small, j: int, it: Item) {
	if it.sep {
		f.rows[j] = Row{kind = .Separator}
		return
	}
	row := Row{kind = .Action, id = it.id, title = title_of(it.id), enabled = it.enabled, checked = it.checked}
	if it.image {
		fill(f.r1[j][:], u32(it.id) * 3)
		fill(f.r2[j][:], u32(it.id) * 3 + 1)
		row.images = Image_Pair{one = Icon{2, 2, 1, f.r1[j][:], it.template}, two = Icon{4, 4, 2, f.r2[j][:], it.template}}
	}
	f.rows[j] = row
}

small_build :: proc(f: ^Small, a, b: []Item, mode: Mode, title, tip: string) -> Spec {
	for it, i in a {
		small_put(f, i, it)
	}
	for it, i in b {
		small_put(f, len(a) + i, it)
	}
	f.secs[0] = Section{f.rows[:len(a)]}
	f.secs[1] = Section{f.rows[len(a):len(a) + len(b)]}
	spec := Spec{title = title, tooltip = tip}
	if len(a) > 0 {
		spec.sections = f.secs[:2] if len(b) > 0 else f.secs[:1]
	}
	template := mode == .Pair_Template || mode == .Legacy_Template
	switch mode {
	case .None:
	case .Pair, .Pair_Template:
		fill(f.s1[:], 101)
		fill(f.s2[:], 102)
		spec.images = Image_Pair{one = Icon{3, 2, 1, f.s1[:], template}, two = Icon{6, 4, 2, f.s2[:], template}}
	case .Legacy, .Legacy_Template:
		fill(f.s1[:], 101)
		spec.icon = Icon{3, 2, 2, f.s1[:], template}
	}
	return spec
}

// Overwrites everything the caller owned, as a client reusing its buffers would.
small_scribble :: proc(f: ^Small) {
	for i in 0 ..< len(f.s1) {
		f.s1[i] = 0xEE
	}
	for i in 0 ..< len(f.s2) {
		f.s2[i] = 0xEE
	}
	for j in 0 ..< len(f.rows) {
		for i in 0 ..< len(f.r1[j]) {
			f.r1[j][i] = 0xEE
		}
		for i in 0 ..< len(f.r2[j]) {
			f.r2[j][i] = 0xEE
		}
		f.rows[j] = Row{kind = .Action, id = 99, title = "scribbled"}
	}
}

// The rendered order including the separator inserted between sections.
rendered :: proc(a, b: []Item, out: ^[10]Item) -> int {
	n := 0
	for it in a {
		out[n] = it
		n += 1
	}
	if len(b) > 0 && len(a) > 0 {
		out[n] = Item{sep = true}
		n += 1
	}
	for it in b {
		out[n] = it
		n += 1
	}
	return n
}

Want :: struct {
	w, h: int,
	px:   []u8,
}

// Inspects a real installed NSImage: template flag, natural size, representation count,
// and for each wanted member exactly one matching representation with the right size,
// format and every active byte at the reported stride.
verify_image :: proc(t: ^testing.T, img: Id, template: bool, points: Size, want: []Want, what: string, idx: int) {
	if img == nil {
		testing.expectf(t, false, "%s [%d]: no image installed", what, idx)
		return
	}
	testing.expectf(t, intrinsics.objc_send(bool, img, "isTemplate") == template, "%s [%d]: template flag", what, idx)
	testing.expectf(t, intrinsics.objc_send(Size, img, "size") == points, "%s [%d]: image point size", what, idx)
	reps := intrinsics.objc_send(Id, img, "representations")
	count := int(intrinsics.objc_send(NS.UInteger, reps, "count"))
	testing.expectf(t, count == len(want), "%s [%d]: %d representations, want %d", what, idx, count, len(want))
	for w in want {
		matches := 0
		for i in 0 ..< count {
			rep := intrinsics.objc_send(Id, reps, "objectAtIndex:", NS.UInteger(i))
			if int(intrinsics.objc_send(NS.Integer, rep, "pixelsWide")) != w.w || int(intrinsics.objc_send(NS.Integer, rep, "pixelsHigh")) != w.h {
				continue
			}
			matches += 1
			testing.expectf(t, intrinsics.objc_send(Size, rep, "size") == points, "%s [%d]: %dx%d point size", what, idx, w.w, w.h)
			data := intrinsics.objc_send([^]u8, rep, "bitmapData")
			stride := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerRow"))
			format := intrinsics.objc_send(NS.UInteger, rep, "bitmapFormat")
			layout := !intrinsics.objc_send(bool, rep, "isPlanar") && intrinsics.objc_send(NS.Integer, rep, "samplesPerPixel") == 4 && intrinsics.objc_send(NS.Integer, rep, "bitsPerSample") == 8 && intrinsics.objc_send(NS.Integer, rep, "bitsPerPixel") == 32 && intrinsics.objc_send(bool, rep, "hasAlpha") && format & 1 == 0 && format & ALPHA_NONPREMULTIPLIED != 0
			testing.expectf(t, layout, "%s [%d]: %dx%d sample layout or alpha format", what, idx, w.w, w.h)
			row := w.w * 4
			bad := 0
			if data != nil && stride >= row {
				for y in 0 ..< w.h {
					for x in 0 ..< row {
						if data[y * stride + x] != w.px[y * row + x] {
							bad += 1
						}
					}
				}
			} else {
				bad = -1
			}
			testing.expectf(t, bad == 0, "%s [%d]: %dx%d has %d wrong bytes (-1: no data or short stride)", what, idx, w.w, w.h, bad)
		}
		testing.expectf(t, matches == 1, "%s [%d]: %d representations match %dx%d", what, idx, matches, w.w, w.h)
	}
}

check_button :: proc(t: ^testing.T, h: Handle, mode: Mode, title, tip: string, what: string) {
	button := button_of(h)
	g := &g_graphs[h.slot]
	testing.expectf(t, text(intrinsics.objc_send(Id, button, "title")) == title, "%s: button title", what)
	tip_obj := intrinsics.objc_send(Id, button, "toolTip")
	testing.expectf(t, (tip_obj == nil) == (tip == ""), "%s: tooltip presence", what)
	testing.expectf(t, text(tip_obj) == tip, "%s: tooltip text", what)
	testing.expectf(t, intrinsics.objc_send(NS.UInteger, button, "imageScaling") == NS.UInteger(IMAGE_SCALE_NONE), "%s: no image scaling", what)
	img := intrinsics.objc_send(Id, button, "image")
	pos := intrinsics.objc_send(NS.Integer, button, "imagePosition")
	e1: [24]u8
	e2: [96]u8
	fill(e1[:], 101)
	fill(e2[:], 102)
	switch mode {
	case .None:
		testing.expectf(t, img == nil && g.image == nil, "%s: no button image", what)
		testing.expectf(t, pos == NS.Integer(IMAGE_NONE), "%s: NoImage position", what)
		return
	case .Pair, .Pair_Template:
		want := [2]Want{{3, 2, e1[:]}, {6, 4, e2[:]}}
		verify_image(t, img, mode == .Pair_Template, Size{3, 2}, want[:], what, -1)
	case .Legacy, .Legacy_Template:
		want := [1]Want{{3, 2, e1[:]}}
		verify_image(t, img, mode == .Legacy_Template, Size{1.5, 1}, want[:], what, -1)
	}
	testing.expectf(t, img == g.image, "%s: button image is the graph image", what)
	expected_pos := IMAGE_LEFT if title != "" else IMAGE_ONLY
	testing.expectf(t, pos == NS.Integer(expected_pos), "%s: image position", what)
}

check_menu :: proc(t: ^testing.T, h: Handle, a, b: []Item, what: string) {
	g := &g_graphs[h.slot]
	list: [10]Item
	n := rendered(a, b, &list)
	menu := intrinsics.objc_send(Id, g.item, "menu")
	if n == 0 {
		testing.expectf(t, menu == nil && g.menu == nil && g.target == nil, "%s: menu and target removed", what)
		return
	}
	testing.expectf(t, menu != nil && menu == g.menu, "%s: installed menu", what)
	testing.expectf(t, int(intrinsics.objc_send(NS.Integer, menu, "numberOfItems")) == n, "%s: item count", what)
	testing.expectf(t, g.nrows == n, "%s: row table", what)
	for i in 0 ..< n {
		it := list[i]
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(i))
		testing.expectf(t, item == g.rows[i], "%s: row %d is in the table", what, i)
		img := intrinsics.objc_send(Id, item, "image")
		if it.sep {
			testing.expectf(t, intrinsics.objc_send(bool, item, "isSeparatorItem") && img == nil && intrinsics.objc_send(Id, item, "target") == nil, "%s: row %d is a bare separator", what, i)
			continue
		}
		testing.expectf(t, text(intrinsics.objc_send(Id, item, "title")) == title_of(it.id), "%s: row %d title", what, i)
		testing.expectf(t, intrinsics.objc_send(bool, item, "isEnabled") == it.enabled, "%s: row %d enabled", what, i)
		state := NS.Integer(1 if it.checked else 0)
		testing.expectf(t, intrinsics.objc_send(NS.Integer, item, "state") == state, "%s: row %d checked", what, i)
		testing.expectf(t, intrinsics.objc_send(Id, item, "target") == g.target, "%s: row %d target", what, i)
		if it.image {
			e1: [16]u8
			e2: [64]u8
			fill(e1[:], u32(it.id) * 3)
			fill(e2[:], u32(it.id) * 3 + 1)
			want := [2]Want{{2, 2, e1[:]}, {4, 4, e2[:]}}
			verify_image(t, img, it.template, Size{2, 2}, want[:], what, i)
		} else {
			testing.expectf(t, img == nil, "%s: row %d has no image", what, i)
		}
	}
}

// Queues MAX_EVENTS events through the real native action path, then one more that
// overflows. Returns the ids in queue order.
seed_events :: proc(t: ^testing.T, h: Handle, idxs: []int) -> [st.MAX_EVENTS]u64 {
	g := &g_graphs[h.slot]
	ids: [st.MAX_EVENTS]u64
	for i in 0 ..< st.MAX_EVENTS {
		idx := idxs[i % len(idxs)]
		ids[i] = g_registry.slots[h.slot].routes[idx].id
		testing.expect_value(t, action_received(g.target, g.rows[idx]), st.Send_Outcome.Accepted)
	}
	testing.expect_value(t, action_received(g.target, g.rows[idxs[0]]), st.Send_Outcome.Full)
	testing.expect(t, g_registry.slots[h.slot].overflow)
	return ids
}

// Delivers the whole queue in order, then checks emptiness and the sticky overflow bit.
drain_events :: proc(t: ^testing.T, h: Handle, ids: [st.MAX_EVENTS]u64, what: string) {
	for i in 0 ..< st.MAX_EVENTS {
		ev, res := poll(h)
		testing.expectf(t, res == .Ok && ev.id == ids[i] && ev.handle == h && ev.revision == g_registry.slots[h.slot].revision, "%s: event %d", what, i)
	}
	_, res := poll(h)
	testing.expectf(t, res == .Empty, "%s: queue empty after delivery", what)
	ov, _ := take_overflow(h)
	testing.expectf(t, ov, "%s: sticky overflow survived", what)
	ov, _ = take_overflow(h)
	testing.expectf(t, !ov, "%s: overflow acknowledged once", what)
}

// ---- media_content -------------------------------------------------------------------------

// The required large fixture: 1533x18 strip, nine disabled actions with 110x18 images, and
// a long multibyte tooltip. `Large` owns its storage so tests can free it after a call.
Large :: struct {
	s1, s2: []u8,
	r1, r2: [9][]u8,
	rows:   [9]Row,
	secs:   [1]Section,
	tip:    []u8,
}

large_make :: proc(f: ^Large, strip_template: bool, tip_len: int) -> Spec {
	f.s1 = make([]u8, 1533 * 18 * 4)
	f.s2 = make([]u8, 3066 * 36 * 4)
	fill(f.s1[:], 7)
	fill(f.s2[:], 8)
	for i in 0 ..< 9 {
		f.r1[i] = make([]u8, 110 * 18 * 4)
		f.r2[i] = make([]u8, 220 * 36 * 4)
		fill(f.r1[i], u32(i) * 5 + 1)
		fill(f.r2[i], u32(i) * 5 + 2)
		tmpl := i % 2 == 0
		f.rows[i] = Row {
			kind = .Action,
			id = u64(i + 1),
			title = title_of(u64(i + 1)),
			images = Image_Pair{one = Icon{110, 18, 1, f.r1[i], tmpl}, two = Icon{220, 36, 2, f.r2[i], tmpl}},
		}
	}
	f.secs[0] = Section{f.rows[:]}
	f.tip = make([]u8, tip_len)
	if tip_len == 16384 { // four-byte scalars end exactly at the limit
		for i := 0; i < tip_len; i += 4 {
			f.tip[i], f.tip[i + 1], f.tip[i + 2], f.tip[i + 3] = 0xF0, 0x9F, 0x98, 0x80
		}
	} else { // 15,950 bytes of two-byte scalars
		for i := 0; i + 1 < tip_len; i += 2 {
			f.tip[i], f.tip[i + 1] = 0xC3, 0xA9
		}
	}
	return Spec{tooltip = string(f.tip), images = Image_Pair{one = Icon{1533, 18, 1, f.s1, strip_template}, two = Icon{3066, 36, 2, f.s2, strip_template}}, sections = f.secs[:]}
}

large_free :: proc(f: ^Large) {
	delete(f.s1)
	delete(f.s2)
	for i in 0 ..< 9 {
		delete(f.r1[i])
		delete(f.r2[i])
	}
	delete(f.tip)
	f^ = {}
}

large_scribble :: proc(f: ^Large) {
	for i in 0 ..< len(f.s1) {
		f.s1[i] = 0xEE
	}
	for i in 0 ..< len(f.s2) {
		f.s2[i] = 0xEE
	}
	for j in 0 ..< 9 {
		for i in 0 ..< len(f.r1[j]) {
			f.r1[j][i] = 0xEE
		}
		for i in 0 ..< len(f.r2[j]) {
			f.r2[j][i] = 0xEE
		}
		f.tip[0] = 0xFF
	}
}

verify_large :: proc(t: ^testing.T, h: Handle, ref: ^Large, strip_template: bool, what: string) {
	g := &g_graphs[h.slot]
	button := button_of(h)
	testing.expect_value(t, text(intrinsics.objc_send(Id, button, "title")), "")
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, button, "imagePosition"), NS.Integer(IMAGE_ONLY))
	want := [2]Want{{1533, 18, ref.s1}, {3066, 36, ref.s2}}
	verify_image(t, intrinsics.objc_send(Id, button, "image"), strip_template, Size{1533, 18}, want[:], what, -1)
	tip := intrinsics.objc_send(Id, button, "toolTip")
	got := text(tip)
	testing.expectf(t, len(got) == len(ref.tip), "%s: tooltip is %d bytes, want %d", what, len(got), len(ref.tip))
	same := len(got) == len(ref.tip)
	for i in 0 ..< min(len(got), len(ref.tip)) {
		if got[i] != ref.tip[i] {
			same = false
			break
		}
	}
	testing.expectf(t, same, "%s: tooltip bytes round-trip", what)
	menu := intrinsics.objc_send(Id, g.item, "menu")
	testing.expectf(t, menu != nil && int(intrinsics.objc_send(NS.Integer, menu, "numberOfItems")) == 9, "%s: nine rows", what)
	for i in 0 ..< 9 {
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(i))
		testing.expectf(t, item == g.rows[i] && !intrinsics.objc_send(bool, item, "isEnabled"), "%s: row %d is a disabled table row", what, i)
		w := [2]Want{{110, 18, ref.r1[i]}, {220, 36, ref.r2[i]}}
		verify_image(t, intrinsics.objc_send(Id, item, "image"), i % 2 == 0, Size{110, 18}, w[:], what, i)
	}
}

@(test)
media_content :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	testing.expect_value(t, begin_accessory(), Result.Ok)

	// The required fixture, then the caller's storage is overwritten and freed.
	src, ref := new(Large), new(Large)
	defer free(src)
	defer free(ref)
	_ = large_make(ref, true, 15950)
	defer large_free(ref)
	h := fx_attach(t, &fx, large_make(src, true, 15950))
	large_scribble(src)
	large_free(src)
	drain_pool()
	verify_large(t, h, ref, true, "large attach")

	// Replacement with the other template flag and a tooltip of exactly 16,384 bytes.
	src2, ref2 := new(Large), new(Large)
	defer free(src2)
	defer free(ref2)
	_ = large_make(ref2, false, 16384)
	defer large_free(ref2)
	testing.expect_value(t, update(h, large_make(src2, false, 16384)), Result.Ok)
	large_scribble(src2)
	large_free(src2)
	drain_pool()
	verify_large(t, h, ref2, false, "large update")
	testing.expect_value(t, detach(h), Result.Ok)

	// Small asymmetric translucent patterns on both destinations.
	f := new(Small)
	defer free(f)
	a := []Item{{id = 1, enabled = true, image = true}, {id = 2, image = true, template = true}, {id = 3, enabled = true}}
	b := []Item{{id = 4, checked = true, image = true, template = true}, {sep = true}, {id = 5, enabled = true, image = true}}
	h = fx_attach(t, &fx, small_build(f, a, b, .Pair, "Name ✓", "Tip ✓"))
	small_scribble(f)
	drain_pool()
	check_button(t, h, .Pair, "Name ✓", "Tip ✓", "small pair")
	check_menu(t, h, a, b, "small pair")
	// Every mode in turn, including template on and off for both destinations.
	modes := [?]Mode{.Pair_Template, .Legacy, .Legacy_Template, .None, .Pair}
	for mode in modes {
		testing.expect_value(t, update(h, small_build(f, a, b, mode, "", "Tip ✓")), Result.Ok)
		small_scribble(f)
		drain_pool()
		check_button(t, h, mode, "", "Tip ✓", "small mode")
		check_menu(t, h, a, b, "small mode")
	}
	testing.expect_value(t, detach(h), Result.Ok)
}

// ---- media_actions ---------------------------------------------------------------------------

Media_Cb :: struct {
	spec_update: Spec,
	spec_attach: Spec,
	updated:     Result,
	detached:    Result,
	attached:    Result,
	new_h:       Handle,
	calls:       int,
	event:       Event,
}

media_cb :: proc(ev: Event, user: rawptr) {
	c := (^Media_Cb)(user)
	c.calls += 1
	c.event = ev
	c.updated = update(ev.handle, c.spec_update)
	c.detached = detach(ev.handle)
	c.new_h, c.attached = attach(c.spec_attach)
}

@(test)
media_actions :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	testing.expect_value(t, begin_accessory(), Result.Ok)
	f, f2 := new(Small), new(Small)
	defer free(f)
	defer free(f2)
	outcome := proc(self, sender: Id) -> st.Send_Outcome {return action_received(self, sender)}

	a := []Item{{id = 1, enabled = true, image = true}, {id = 2, image = true}, {sep = true}, {id = 3, enabled = true, checked = true}}
	b := []Item{{id = 4, enabled = true, image = true, template = true}}
	h := fx_attach(t, &fx, small_build(f, a, b, .Pair, "Title", "Tip"))
	check_button(t, h, .Pair, "Title", "Tip", "initial")
	check_menu(t, h, a, b, "initial")
	g := &g_graphs[h.slot]

	// Real owned NSMenu activation: imaged items deliver exactly their own event.
	menu := g.menu
	intrinsics.objc_send(nil, menu, "performActionForItemAtIndex:", NS.Integer(0))
	ev, res := poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev, Event{h, 1, 1})
	_, res = poll(h)
	testing.expect_value(t, res, Result.Empty)
	intrinsics.objc_send(nil, menu, "performActionForItemAtIndex:", NS.Integer(5))
	ev, res = poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.id, u64(4))
	_, res = poll(h)
	testing.expect_value(t, res, Result.Empty)
	intrinsics.objc_send(nil, menu, "performActionForItemAtIndex:", NS.Integer(3)) // an action without an image
	ev, res = poll(h)
	testing.expect_value(t, ev.id, u64(3))
	intrinsics.objc_send(nil, menu, "performActionForItemAtIndex:", NS.Integer(1)) // disabled, imaged
	_, res = poll(h)
	testing.expect_value(t, res, Result.Empty)
	testing.expect_value(t, outcome(g.target, g.rows[1]), st.Send_Outcome.Disabled)
	testing.expect_value(t, outcome(g.target, g.rows[2]), st.Send_Outcome.Invalid_Row)

	// Retained pairs from this revision must lose all authority after a replacement.
	old_target := retain(.Target, g.target)
	old_row0 := retain(.Menu_Item, g.rows[0])
	old_row1 := retain(.Menu_Item, g.rows[1])
	defer release(.Target, old_target)
	defer release(.Menu_Item, old_row0)
	defer release(.Menu_Item, old_row1)

	// Templates toggled on every pair.
	a1 := []Item{{id = 1, enabled = true, image = true, template = true}, {id = 2, image = true, template = true}, {sep = true}, {id = 3, enabled = true, checked = true}}
	b1 := []Item{{id = 4, enabled = true, image = true}}
	testing.expect_value(t, update(h, small_build(f, a1, b1, .Pair_Template, "Title", "Tip")), Result.Ok)
	check_button(t, h, .Pair_Template, "Title", "Tip", "templates on")
	check_menu(t, h, a1, b1, "templates on")
	g = &g_graphs[h.slot]
	cur := g.target
	testing.expect(t, cur != old_target)
	testing.expect_value(t, outcome(old_target, old_row0), st.Send_Outcome.Stale)
	testing.expect_value(t, outcome(old_target, g.rows[0]), st.Send_Outcome.Stale) // mixed old target, current row
	testing.expect_value(t, outcome(cur, old_row0), st.Send_Outcome.Foreign) // mixed current target, retired row
	testing.expect_value(t, outcome(cur, old_row1), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(cur, nil), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(nil, g.rows[0]), st.Send_Outcome.Foreign)
	stranger := new_object()
	defer intrinsics.objc_send(nil, stranger, "release")
	testing.expect_value(t, outcome(cur, stranger), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(stranger, g.rows[0]), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(cur, g.rows[1]), st.Send_Outcome.Disabled)
	testing.expect_value(t, g_registry.slots[h.slot].count, 0)

	// A second attachment: its target and rows are foreign to the first, and vice versa.
	other := fx_attach(t, &fx, small_build(f2, a, b, .None, "", ""))
	og := &g_graphs[other.slot]
	other_target, other_row := retain(.Target, og.target), retain(.Menu_Item, og.rows[0])
	defer release(.Target, other_target)
	defer release(.Menu_Item, other_row)
	testing.expect(t, other.slot != h.slot)
	testing.expect_value(t, outcome(cur, og.rows[0]), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(og.target, g.rows[0]), st.Send_Outcome.Foreign)
	testing.expect_value(t, outcome(og.target, og.rows[0]), st.Send_Outcome.Accepted)
	ev, res = poll(other)
	testing.expect_value(t, ev.id, u64(1))
	check_button(t, other, .None, "", "", "second attachment")
	testing.expect_value(t, detach(other), Result.Ok)
	testing.expect_value(t, outcome(other_target, other_row), st.Send_Outcome.Stale) // a detached attachment's pair
	testing.expect_value(t, outcome(other_target, g.rows[0]), st.Send_Outcome.Stale)
	testing.expect_value(t, outcome(cur, other_row), st.Send_Outcome.Foreign)

	// Checked and enabled flips; the disabled imaged row becomes enabled and the reverse.
	a2 := []Item{{id = 1, enabled = false, checked = true, image = true, template = true}, {id = 2, enabled = true, image = true, template = true}, {sep = true}, {id = 3}}
	testing.expect_value(t, update(h, small_build(f, a2, b1, .Pair_Template, "Title", "Tip")), Result.Ok)
	check_menu(t, h, a2, b1, "state flips")
	g = &g_graphs[h.slot]
	intrinsics.objc_send(nil, g.menu, "performActionForItemAtIndex:", NS.Integer(1))
	ev, res = poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.id, u64(2))
	testing.expect_value(t, outcome(g.target, g.rows[0]), st.Send_Outcome.Disabled)

	// Reorder across separators: identities, images and routes follow the rows.
	a3 := []Item{{id = 4, enabled = true, image = true, template = true}, {id = 3, enabled = true}}
	b3 := []Item{{id = 2, enabled = true, image = true}, {sep = true}, {id = 1, enabled = true, image = true, template = true}}
	testing.expect_value(t, update(h, small_build(f, a3, b3, .Pair, "Title", "Tip")), Result.Ok)
	check_menu(t, h, a3, b3, "reordered")
	g = &g_graphs[h.slot]
	testing.expect_value(t, g_registry.slots[h.slot].routes[3].id, u64(2))
	testing.expect_value(t, g_registry.slots[h.slot].routes[5].id, u64(1))
	intrinsics.objc_send(nil, g.menu, "performActionForItemAtIndex:", NS.Integer(5))
	ev, res = poll(h)
	testing.expect_value(t, ev.id, u64(1))

	// Pair, legacy, absence and back, on the button.
	for mode in ([?]Mode{.Legacy, .None, .Pair, .Legacy_Template, .Pair_Template}) {
		testing.expect_value(t, update(h, small_build(f, a3, b3, mode, "Title", "Tip")), Result.Ok)
		check_button(t, h, mode, "Title", "Tip", "source replacement")
		check_menu(t, h, a3, b3, "source replacement")
	}
	// Row image cleared while the action stays; tooltip cleared; menu cleared.
	a4 := []Item{{id = 4, enabled = true}, {id = 3, enabled = true}}
	testing.expect_value(t, update(h, small_build(f, a4, b3, .Pair, "Title", "")), Result.Ok)
	check_menu(t, h, a4, b3, "row image cleared")
	check_button(t, h, .Pair, "Title", "", "tooltip cleared")
	testing.expect_value(t, update(h, small_build(f, nil, nil, .Pair, "Title", "")), Result.Ok)
	check_menu(t, h, nil, nil, "menu cleared")
	check_button(t, h, .Pair, "Title", "", "menu cleared button")

	// Queue saturation, sticky overflow and a rejected media replacement.
	testing.expect_value(t, update(h, small_build(f, a3, b3, .Pair, "Title", "Tip")), Result.Ok)
	g = &g_graphs[h.slot]
	ids := seed_events(t, h, []int{0, 1})
	before := g_registry
	bad := small_build(f2, a3, b3, .Pair, "Bad", "Tip")
	bad.images.two.scale = 3
	testing.expect_value(t, update(h, bad), Result.Bad_Input)
	both := small_build(f2, a3, b3, .Pair, "Bad", "Tip")
	both.icon = Icon{3, 2, 2, f2.s1[:], false}
	testing.expect_value(t, update(h, both), Result.Bad_Input)
	testing.expect_value(t, g_registry, before)
	check_menu(t, h, a3, b3, "after rejected replacements")
	check_button(t, h, .Pair, "Title", "Tip", "after rejected replacements")
	drain_events(t, h, ids, "rejected replacement")
	// A successful replacement discards queue and overflow; old tokens cannot enqueue.
	_ = seed_events(t, h, []int{0, 1})
	old_t, old_r := retain(.Target, g.target), retain(.Menu_Item, g.rows[0])
	defer release(.Target, old_t)
	defer release(.Menu_Item, old_r)
	testing.expect_value(t, update(h, small_build(f, a3, b3, .Pair_Template, "Title", "Tip")), Result.Ok)
	testing.expect_value(t, g_registry.slots[h.slot].count, 0)
	ov, ores := take_overflow(h)
	testing.expect(t, !ov && ores == .Ok)
	testing.expect_value(t, outcome(old_t, old_r), st.Send_Outcome.Stale)
	g = &g_graphs[h.slot]
	testing.expect_value(t, outcome(g.target, g.rows[0]), st.Send_Outcome.Accepted)

	// Callback update, detach and reuse with media specs; guards are restored.
	f3, f4 := new(Small), new(Small)
	defer free(f3)
	defer free(f4)
	ctx: Media_Cb
	ctx.spec_update = small_build(f3, a1, b1, .Pair_Template, "cb", "Tip")
	ctx.spec_attach = small_build(f4, a3, b3, .Legacy, "reuse", "")
	testing.expect_value(t, dispatch_one(h, media_cb, &ctx), Result.Ok)
	testing.expect_value(t, ctx.calls, 1)
	testing.expect_value(t, ctx.updated, Result.Ok)
	testing.expect_value(t, ctx.detached, Result.Ok)
	testing.expect_value(t, ctx.attached, Result.Ok)
	testing.expect_value(t, ctx.new_h.slot, h.slot)
	testing.expect(t, ctx.new_h.lifetime > h.lifetime)
	testing.expect_value(t, ctx.event.id, u64(4)) // the event queued through g.rows[0] above
	testing.expect(t, !g_registry.mutation && !g_registry.dispatch && !g_registry.pump && !g_registry.action)
	fx.hs[fx.n] = ctx.new_h
	fx.n += 1
	check_button(t, ctx.new_h, .Legacy, "reuse", "", "reused slot")
	check_menu(t, ctx.new_h, a3, b3, "reused slot")
	_, res = poll(h)
	testing.expect_value(t, res, Result.Invalid_Handle)
	testing.expect_value(t, outcome(old_t, old_r), st.Send_Outcome.Stale) // retired target and row after reuse
	rg := &g_graphs[ctx.new_h.slot]
	testing.expect_value(t, outcome(old_t, rg.rows[0]), st.Send_Outcome.Stale)
	testing.expect_value(t, outcome(rg.target, old_r), st.Send_Outcome.Foreign)
	testing.expect_value(t, detach(ctx.new_h), Result.Ok)
	drain_pool()
}

// ---- media_faults ------------------------------------------------------------------------------

// Measures N on a successful attach with injection off, then fails every ordinal 1..N from
// an equivalent state and requires N+1 to succeed after exactly N attempts. Returns N and
// the ordered seam trace of the successful run.
exhaust_attach :: proc(t: ^testing.T, fx: ^Fixture, spec: Spec, label: string) -> (n: int, trace: [SEAM_MAX]Seam) {
	fault_reset(0)
	g_seam_trace, g_seam_n = true, 0
	h, res := attach(spec)
	g_seam_trace = false
	n = g_fault_n
	trace = g_seams
	testing.expectf(t, res == .Ok, "%s: baseline attach", label)
	testing.expectf(t, g_seam_n == n && n >= 1 && n <= SEAM_MAX, "%s: %d traced seams, %d attempts", label, g_seam_n, n)
	if res == .Ok {
		testing.expect_value(t, detach(h), Result.Ok)
	}
	drain_pool()
	for k in 1 ..= n {
		before := balance()
		reg := g_registry
		acquired, dealloc := g_acquired, g_dealloc
		fault_reset(k)
		h2, res2 := attach(spec)
		seen := g_fault_n
		fault_reset(0)
		testing.expectf(t, res2 == .Native_Failure, "%s: ordinal %d of %d did not fail", label, k, n)
		testing.expectf(t, seen == k, "%s: ordinal %d stopped after %d attempts", label, k, seen)
		testing.expect_value(t, h2, Handle{})
		testing.expectf(t, balance() == before, "%s: ordinal %d leaked or double-released", label, k)
		testing.expectf(t, g_status_registered == g_status_removed, "%s: ordinal %d left a registration", label, k)
		testing.expectf(t, g_registry == reg, "%s: ordinal %d changed the registry", label, k)
		drain_pool()
		for kind in ([?]Kind{.Image, .Menu, .Target}) {
			testing.expectf(t, g_dealloc[kind] - dealloc[kind] == g_acquired[kind] - acquired[kind], "%s: ordinal %d %v deallocation witnesses", label, k, kind)
		}
	}
	fault_reset(n + 1)
	h3, res3 := attach(spec)
	attempts := g_fault_n
	fault_reset(0)
	testing.expectf(t, res3 == .Ok && attempts == n, "%s: N+1 succeeds after exactly %d attempts (%d)", label, n, attempts)
	if res3 == .Ok && fx.n < len(fx.hs) {
		fx.hs[fx.n] = h3
		fx.n += 1
		testing.expect_value(t, detach(h3), Result.Ok)
	}
	drain_pool()
	return
}

// The same for an update of a live handle. Every failure keeps the old identities,
// contents, queued events and sticky overflow, and the old menu stays usable.
exhaust_update :: proc(t: ^testing.T, fx: ^Fixture, from, to: Spec, idxs: []int, label: string) -> int {
	h := fx_attach(t, fx, from)
	fault_reset(0)
	g_seam_trace, g_seam_n = true, 0
	res := update(h, to)
	g_seam_trace = false
	n := g_fault_n
	testing.expectf(t, res == .Ok && n >= 1, "%s: baseline update (%d attempts)", label, n)
	testing.expect_value(t, update(h, from), Result.Ok) // back to the starting content
	drain_pool()
	for k in 1 ..= n {
		ids := seed_events(t, h, idxs)
		g := &g_graphs[h.slot]
		snap := g^
		before := balance()
		reg := g_registry
		acquired, dealloc := g_acquired, g_dealloc
		button := button_of(h)
		image_before := intrinsics.objc_send(Id, button, "image")
		fault_reset(k)
		ures := update(h, to)
		seen := g_fault_n
		fault_reset(0)
		testing.expectf(t, ures == .Native_Failure, "%s: ordinal %d of %d did not fail", label, k, n)
		testing.expectf(t, seen == k, "%s: ordinal %d stopped after %d attempts", label, k, seen)
		testing.expectf(t, balance() == before, "%s: ordinal %d leaked or double-released", label, k)
		testing.expectf(t, g_registry == reg, "%s: ordinal %d changed generations, routes or queue", label, k)
		g = &g_graphs[h.slot]
		testing.expectf(t, g.item == snap.item && g.bar == snap.bar && g.menu == snap.menu && g.target == snap.target && g.image == snap.image && g.rows == snap.rows && g.nrows == snap.nrows, "%s: ordinal %d changed installed identities", label, k)
		testing.expectf(t, intrinsics.objc_send(Id, button_of(h), "image") == image_before, "%s: ordinal %d changed the button image", label, k)
		testing.expectf(t, intrinsics.objc_send(Id, g.item, "menu") == snap.menu, "%s: ordinal %d changed the installed menu", label, k)
		drain_events(t, h, ids, label)
		// The retained old menu still dispatches after a failed replacement.
		testing.expect_value(t, action_received(g.target, g.rows[idxs[0]]), st.Send_Outcome.Accepted)
		_, pres := poll(h)
		testing.expect_value(t, pres, Result.Ok)
		drain_pool()
		for kind in ([?]Kind{.Image, .Menu, .Target}) {
			testing.expectf(t, g_dealloc[kind] - dealloc[kind] == g_acquired[kind] - acquired[kind], "%s: ordinal %d %v deallocation witnesses", label, k, kind)
		}
	}
	_ = seed_events(t, h, idxs)
	fault_reset(n + 1)
	res = update(h, to)
	attempts := g_fault_n
	fault_reset(0)
	testing.expectf(t, res == .Ok && attempts == n, "%s: N+1 succeeds after exactly %d attempts (%d)", label, n, attempts)
	testing.expect_value(t, g_registry.slots[h.slot].count, 0) // success clears the old queue
	testing.expect(t, !g_registry.slots[h.slot].overflow)
	testing.expect_value(t, detach(h), Result.Ok)
	drain_pool()
	return n
}

seam_count :: proc(trace: ^[SEAM_MAX]Seam, n: int, name: string, row_needed, member_needed: int) -> int {
	c := 0
	for i in 0 ..< min(n, SEAM_MAX) {
		s := trace[i]
		if s.name != name {
			continue
		}
		// row_needed: -1 outside rows, -2 any row, otherwise that row index.
		if row_needed == -1 && s.row >= 0 {
			continue
		}
		if row_needed == -2 && s.row < 0 {
			continue
		}
		if row_needed >= 0 && s.row != row_needed {
			continue
		}
		if member_needed >= 0 && s.member != member_needed {
			continue
		}
		c += 1
	}
	return c
}

@(test)
media_faults :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	fx: Fixture
	defer fx_cleanup(t, &fx)
	defer fault_reset(0)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	s0, s1, s2, s3 := new(Small), new(Small), new(Small), new(Small)
	defer free(s0)
	defer free(s1)
	defer free(s2)
	defer free(s3)
	a := []Item{{id = 1, enabled = true, image = true}, {id = 2, image = true, template = true}, {sep = true}, {id = 3, enabled = true, checked = true}}
	b := []Item{{id = 4, enabled = true, image = true, template = true}}
	c := []Item{{id = 5, enabled = true, image = true}, {sep = true}, {id = 2, image = true, template = true}, {id = 3, enabled = true}}
	pair := small_build(s0, a, b, .Pair, "Old", "Tip ✓")
	changed := small_build(s1, c, b, .Pair_Template, "New", "")
	legacy := small_build(s2, a, b, .Legacy_Template, "Old", "Tip ✓")
	rows_only := small_build(s3, a, b, .None, "", "Tip ✓")

	// Attach with a strip pair and rows: record and cover every seam class.
	n, trace := exhaust_attach(t, &fx, pair, "strip attach")
	strings := seam_count(&trace, n, "ns_string", -1, -1)
	testing.expect(t, strings >= 4, "empty, title, tooltip, color space")
	testing.expect(t, seam_count(&trace, n, "ns_string", -2, -1) >= 1, "row title strings, per row index")
	testing.expect(t, seam_count(&trace, n, "assemble_image", -1, -1) >= 1, "button NSImage")
	testing.expect(t, seam_count(&trace, n, "assemble_image", -2, -1) >= 1, "row NSImage")
	testing.expect(t, seam_count(&trace, n, "make_rep", -1, 0) >= 2, "first rep: acquisition and layout")
	testing.expect(t, seam_count(&trace, n, "make_rep", -1, 1) >= 2, "second rep: acquisition and layout")
	testing.expect(t, seam_count(&trace, n, "make_rep", -2, 1) >= 2, "row second rep")
	testing.expect(t, seam_count(&trace, n, "make_row", -2, -1) >= 1, "partial rows")
	testing.expect(t, seam_count(&trace, n, "make_target", -1, -1) == 1, "target")
	testing.expect(t, seam_count(&trace, n, "build_menu", -1, -1) == 1, "menu")
	testing.expect(t, seam_count(&trace, n, "acquire_registered", -1, -1) == 3, "status bar, status item and button after registration")
	// A row index is recorded for each imaged row in order.
	for want_row in ([?]int{0, 1, 5}) { // rendered positions of the imaged actions
		testing.expectf(t, seam_count(&trace, n, "assemble_image", want_row, -1) == 1, "row %d image seam", want_row)
	}

	n_legacy, _ := exhaust_attach(t, &fx, legacy, "legacy attach with row images")
	n_rows, _ := exhaust_attach(t, &fx, rows_only, "rows-only attach")
	testing.expect(t, n_rows < n && n_legacy < n, "a single representation needs fewer seams than a pair")
	n_empty, _ := exhaust_attach(t, &fx, Spec{}, "empty attach")
	testing.expect(t, n_empty >= 1)

	idxs := []int{0, 3}
	u1 := exhaust_update(t, &fx, pair, changed, idxs, "pair to pair")
	u2 := exhaust_update(t, &fx, pair, legacy, idxs, "pair to legacy")
	u3 := exhaust_update(t, &fx, legacy, pair, idxs, "legacy to pair")
	u4 := exhaust_update(t, &fx, rows_only, pair, idxs, "rows only to pair")
	u5 := exhaust_update(t, &fx, pair, rows_only, idxs, "pair to rows only")
	u6 := exhaust_update(t, &fx, pair, Spec{}, idxs, "pair to empty")
	testing.expect(t, u1 > 0 && u2 > 0 && u3 > 0 && u4 > 0 && u5 > 0 && u6 > 0)
	testing.expect(t, u2 < u1 && u5 < u1, "fewer representations, fewer acquisitions")

	// Invalid media never reaches an acquisition seam, even with a fault armed.
	over := make([]Row, 13)
	defer delete(over)
	px1, px2 := make([]u8, 256 * 256 * 4), make([]u8, 512 * 512 * 4)
	defer delete(px1)
	defer delete(px2)
	for i in 0 ..< 13 {
		over[i] = Row {
			kind = .Action,
			id = u64(i + 1),
			title = "x",
			images = Image_Pair{one = Icon{256, 256, 1, px1, false}, two = Icon{512, 512, 2, px2, false}},
		}
	}
	rejected := [?]Spec{
		Spec{sections = []Section{{over}}}, // 13 maximal rows: over the 16 MiB budget
		Spec{icon = Icon{3, 2, 2, s0.s1[:], false}, images = pair.images},
		Spec{images = Image_Pair{one = pair.images.one}},
		Spec{tooltip = "x\x00y"},
	}
	for spec, i in rejected {
		fault_reset(1)
		h, res := attach(spec)
		testing.expectf(t, res == .Bad_Input && h == Handle{} && g_fault_n == 0, "rejected attach %d reaches no seam", i)
		fault_reset(0)
	}
	live := fx_attach(t, &fx, pair)
	reg := g_registry
	for spec, i in rejected {
		fault_reset(1)
		res := update(live, spec)
		testing.expectf(t, res == .Bad_Input && g_fault_n == 0, "rejected update %d reaches no seam", i)
		fault_reset(0)
		testing.expect_value(t, g_registry, reg)
	}
	testing.expect_value(t, detach(live), Result.Ok)
	drain_pool()
}
