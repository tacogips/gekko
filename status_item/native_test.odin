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
	testing.expect_value(t, begin_accessory(), Result.Ok)
	f: Fix_Spec

	// Attach: every acquisition fails once; nothing leaks or stays registered.
	failures := 0
	for n in 1 ..= 400 {
		before := balance()
		reg := g_registry
		fault_reset(n)
		h, res := attach(fix_init(&f, "Title", true))
		fault_reset(0)
		if res == .Ok {
			testing.expect(t, h.lifetime != 0)
			fx.hs[0], fx.n = h, 1
			testing.expectf(t, failures >= 10, "only %d injected failures reached", failures)
			testing.expect_value(t, detach(h), Result.Ok)
			break
		}
		failures += 1
		testing.expect_value(t, res, Result.Native_Failure)
		testing.expect_value(t, h, Handle{})
		testing.expect_value(t, balance(), before)
		testing.expect_value(t, g_status_registered, g_status_removed)
		testing.expect_value(t, g_registry, reg)
		drain_pool()
	}
	testing.expect(t, failures >= 10)

	// Update: failures anywhere preserve identities, queued events and later delivery.
	h := fx_attach(t, &fx, fix_init(&f, "Old", true))
	attempts := 0
	for n in 1 ..= 400 {
		g := &g_graphs[h.slot]
		intrinsics.objc_send(nil, g.menu, "performActionForItemAtIndex:", NS.Integer(0))
		testing.expect_value(t, g_registry.slots[0].count, 1)
		snap := g^
		before := balance()
		reg := g_registry
		fault_reset(n)
		res := update(h, fix_init(&f, "New", false))
		fault_reset(0)
		if res == .Ok {
			testing.expect(t, attempts >= 10)
			testing.expect_value(t, g_registry.slots[0].count, 0) // success clears old events
			break
		}
		attempts += 1
		testing.expect_value(t, res, Result.Native_Failure)
		testing.expect_value(t, balance(), before)
		testing.expect_value(t, g_registry, reg)
		g = &g_graphs[h.slot]
		testing.expect(t, g.item == snap.item && g.bar == snap.bar && g.menu == snap.menu && g.target == snap.target && g.image == snap.image)
		testing.expect(t, g.rows == snap.rows)
		testing.expect_value(t, text(intrinsics.objc_send(Id, button_of(h), "title")), "Old")
		dres := dispatch_one(h, proc(e: Event, user: rawptr) {(^Event)(user)^ = e}, &Event{})
		testing.expect_value(t, dres, Result.Ok) // delivered exactly once
		_, pres := poll(h)
		testing.expect_value(t, pres, Result.Empty)
		drain_pool()
	}
	testing.expect(t, attempts >= 10)
	testing.expect_value(t, detach(h), Result.Ok)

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
	drain_pool()
	for k in Kind {
		testing.expect_value(t, g_acquired[k], g_released[k])
	}
	testing.expect(t, g_acquired[.Menu] > 100 && g_acquired[.Target] > 100 && g_acquired[.Image] > 50)
	testing.expect_value(t, g_dealloc[.Menu], g_acquired[.Menu])
	testing.expect_value(t, g_dealloc[.Image], g_acquired[.Image])
	testing.expect_value(t, g_dealloc[.Target], g_acquired[.Target])
	testing.expect_value(t, g_status_registered, g_status_removed)
}
