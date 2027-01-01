#+test
package status_item

import "base:intrinsics"
import "core:fmt"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Popover_Fixture :: struct {
	info: [3]Row,
	actions: [2]Row,
	sections: [2]Section,
	one: [24]u8,
	two: [96]u8,
}

// lifetime: the caller owns f until the returned spec has been used by attach/update.
popover_spec :: proc(f: ^Popover_Fixture) -> Spec {
	det_fill(f.one[:], 4)
	det_fill(f.two[:], 5)
	f.info = {
		{id = 1, title = "AI usage"},
		{id = 2, title = "Daily 42%", images = {{3,2,1,f.one[:],false}, {6,4,2,f.two[:],false}}},
		{id = 3, title = "Reset: 3h"},
	}
	f.actions = {
		{id = 4, title = "Refresh", enabled = true, keep_open = true},
		{id = 5, title = "Quit", enabled = true},
	}
	f.sections = {{f.info[:]}, {f.actions[:]}}
	return {title = "Usage", tooltip = "Gauge", popover = true, sections = f.sections[:]}
}

// lifetime: color is borrowed from the retained native graph or the local pool.
expect_srgb :: proc(t: ^testing.T, color: Id, want: [4]f64) {
	if !testing.expect(t, color != nil, "missing color") { return }
	space := intrinsics.objc_send(Id, class_id("NSColorSpace"), "sRGBColorSpace")
	rgb := intrinsics.objc_send(Id, color, "colorUsingColorSpace:", space)
	if !testing.expect(t, rgb != nil, "sRGB conversion failed") { return }
	got: [4]f64
	intrinsics.objc_send(nil, rgb, "getRed:green:blue:alpha:", &got[0], &got[1], &got[2], &got[3])
	for x, i in got {
		testing.expectf(t, abs(x - want[i]) < 0.0001, "color component %d is %v, want %v", i, x, want[i])
	}
}

@(test)
popover_views :: proc(t: ^testing.T) {
	if !require_main(t) { return }
	fx: Fixture
	defer det_marker("views")
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	baseline := app_snapshot()
	pool := NS.AutoreleasePool.alloc()->init()
	if !testing.expect(t, pool != nil) { return }
	defer pool->drain()
	f: Popover_Fixture
	h := det_attach(t, &fx, popover_spec(&f))
	g := &g_graphs[h.slot]
	if !testing.expect(t, g.panel != nil && g.effect != nil && g.content != nil, "popover graph incomplete") { return }
	det_no_visible_windows(t, baseline)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, g.panel, "frame").size.height, 148)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, g.effect, "frame").size.height, 148)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, g.content, "frame"), NS.Rect{{0,0},{284,148}})
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, g.panel, "level"), 101)
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, g.panel, "styleMask"), 128)
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, g.panel, "collectionBehavior"), 257)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, g.effect, "material"), 13)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, g.effect, "blendingMode"), 0)
	testing.expect_value(t, intrinsics.objc_send(NS.Integer, g.effect, "state"), 1)
	testing.expect_value(t, intrinsics.objc_send(Id, g.panel, "delegate"), g.panel)
	testing.expect_value(t, text(intrinsics.objc_send(Id, g.panel, "accessibilityLabel")), "Usage")
	testing.expect_value(t, text(intrinsics.objc_send(Id, g.button, "accessibilityLabel")), "Usage")
	appearance := intrinsics.objc_send(Id, g.panel, "appearance")
	testing.expect_value(t, text(intrinsics.objc_send(Id, appearance, "name")), "NSAppearanceNameDarkAqua")

	layer := intrinsics.objc_send(Id, g.effect, "layer")
	testing.expect_value(t, intrinsics.objc_send(f64, layer, "cornerRadius"), 11)
	testing.expect_value(t, intrinsics.objc_send(f64, layer, "borderWidth"), 1)
	testing.expect(t, intrinsics.objc_send(bool, layer, "masksToBounds"))
	bg := intrinsics.objc_send(rawptr, layer, "backgroundColor")
	border := intrinsics.objc_send(rawptr, layer, "borderColor")
	if testing.expect(t, bg != nil && border != nil) {
		expect_srgb(t, intrinsics.objc_send(Id, class_id("NSColor"), "colorWithCGColor:", bg), {0.12, 0.13, 0.16, 0.62})
		expect_srgb(t, intrinsics.objc_send(Id, class_id("NSColor"), "colorWithCGColor:", border), {1, 1, 1, 0.14})
	}
	subviews := intrinsics.objc_send(Id, g.content, "subviews")
	want := [?]struct {frame: NS.Rect, label: string, font: f64, color: [4]f64}{
		{{{14,118},{258,19}}, "AI usage", 11.5, {0.80,0.82,0.86,1}},
		{{{14,105.5},{3,2}}, "", 0, {}},
		{{{23,97},{249,19}}, "Daily 42%", 12.5, {0.97,0.97,0.99,1}},
		{{{14,79},{258,16}}, "Reset: 3h", 11, {0.80,0.82,0.86,1}},
		{{{12,72},{260,1}}, "", 0, {1,1,1,0.12}},
		{{{12,40},{260,24}}, "Refresh", 12.5, {0.97,0.97,0.99,1}},
		{{{12,12},{260,24}}, "Quit", 12.5, {0.97,0.97,0.99,1}},
	}
	if !testing.expect_value(t, intrinsics.objc_send(NS.UInteger, subviews, "count"), len(want)) { return }
	for ref, i in want {
		view := intrinsics.objc_send(Id, subviews, "objectAtIndex:", NS.UInteger(i))
		testing.expect_value(t, intrinsics.objc_send(NS.Rect, view, "frame"), ref.frame)
		if ref.label == "" {
			testing.expect(t, !intrinsics.objc_send(bool, view, "isAccessibilityElement"))
			if i == 1 {
				testing.expect_value(t, intrinsics.objc_send(Id, view, "image"), intrinsics.objc_send(Id, g.rows[1], "image"))
			} else {
				expect_srgb(t, intrinsics.objc_send(Id, view, "fillColor"), ref.color)
			}
			continue
		}
		testing.expect_value(t, text(intrinsics.objc_send(Id, view, "accessibilityLabel")), ref.label)
		font := intrinsics.objc_send(Id, view, "font")
		testing.expect_value(t, intrinsics.objc_send(f64, font, "pointSize"), ref.font)
		color: Id
		if i < 5 {
			color = intrinsics.objc_send(Id, view, "textColor")
		} else {
			color = intrinsics.objc_send(Id, view, "contentTintColor")
		}
		expect_srgb(t, color, ref.color)
	}
	det_no_visible_windows(t, baseline)
}

@(test)
popover_lifecycle :: proc(t: ^testing.T) {
	if !require_main(t) { return }
	fx: Fixture
	defer det_marker("lifecycle")
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	baseline := app_snapshot()
	pool := NS.AutoreleasePool.alloc()->init()
	if !testing.expect(t, pool != nil) { return }
	defer pool->drain()
	f: Popover_Fixture
	spec := popover_spec(&f)
	h := det_attach(t, &fx, spec)
	g := &g_graphs[h.slot]
	testing.expect_value(t, g.mask, 4)
	testing.expect_value(t, intrinsics.objc_send(Id, g.button, "menu"), Id(nil))
	testing.expect_value(t, intrinsics.objc_send(NS.SEL, g.button, "action"), ObjC.sel_registerName("togglePopover:"))
	det_no_visible_windows(t, baseline)
	testing.expect(t, det_click(g) && g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	// lifetime: the test holds the retired target and views across update/detach.
	old_target := g.target
	raw_retain(old_target)
	defer raw_release(old_target)
	old, content, panel := g.buttons[4], g.content, g.panel
	if !testing.expect(t, old != nil && content != nil && panel != nil) { return }
	raw_retain(old)
	defer raw_release(old)
	raw_retain(content)
	defer raw_release(content)
	raw_retain(panel)
	defer raw_release(panel)
	intrinsics.objc_send(nil, old, "performClick:", Id(nil))
	ev, res := poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.id, 4)
	testing.expect(t, g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)

	f.sections[0].rows = f.info[:2]
	spec.title = ""
	testing.expect_value(t, update(h, spec), Result.Ok)
	testing.expect(t, g.panel == panel && g.content != content && g_registry.slots[h.slot].open)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, panel, "frame").size.height, 130)
	testing.expect_value(t, text(intrinsics.objc_send(Id, panel, "accessibilityLabel")), "Gauge")
	testing.expect_value(t, text(intrinsics.objc_send(Id, g.button, "accessibilityLabel")), "Gauge")
	testing.expect_value(t, intrinsics.objc_send(Id, content, "superview"), Id(nil))
	testing.expect(t, intrinsics.objc_send(Id, old, "target") == nil, "retired row must have nil target")
	testing.expect(t, intrinsics.objc_send(NS.SEL, old, "action") == nil, "retired row must have nil action")
	intrinsics.objc_send(nil, old, "performClick:", Id(nil))
	_, res = poll(h)
	testing.expect_value(t, res, Result.Empty)
	det_no_visible_windows(t, baseline)

	intrinsics.objc_send(nil, g.buttons[4], "performClick:", Id(nil))
	ev, res = poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.id, 5)
	testing.expect(t, !g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)

	testing.expect(t, det_click(g) && g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	intrinsics.objc_send(nil, panel, "cancelOperation:", g.button)
	testing.expect(t, !g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	testing.expect(t, det_click(g) && g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	name := ns_string("NSWindowDidResignKeyNotification")
	if !testing.expect(t, name != nil) { return }
	defer release(.String, name)
	notif := intrinsics.objc_send(Id, class_id("NSNotification"), "notificationWithName:object:", name, panel)
	testing.expect(t, notif != nil)
	intrinsics.objc_send(nil, panel, "windowDidResignKey:", notif)
	testing.expect(t, !g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)

	testing.expect(t, det_click(g) && g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	spec.popover = false
	testing.expect_value(t, update(h, spec), Result.Ok)
	testing.expect(t, !g_registry.slots[h.slot].open && g.panel == nil)
	testing.expect_value(t, intrinsics.objc_send(Id, panel, "delegate"), Id(nil))
	testing.expect_value(t, intrinsics.objc_send(Id, g.button, "menu"), g.menu)
	testing.expect_value(t, intrinsics.objc_send(Id, g.button, "target"), Id(nil))
	testing.expect_value(t, intrinsics.objc_send(NS.SEL, g.button, "action"), NS.SEL(nil))
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, g.button, "sendActionOn:", NS.UInteger(4)), 4)
	det_no_visible_windows(t, baseline)

	spec.primary_action_id = 4
	testing.expect_value(t, update(h, spec), Result.Ok)
	testing.expect(t, det_click(g))
	ev, res = poll(h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, ev.id, 4)
	det_no_visible_windows(t, baseline)

	spec.popover, spec.primary_action_id = true, 0
	testing.expect_value(t, update(h, spec), Result.Ok)
	testing.expect(t, det_click(g) && g_registry.slots[h.slot].open)
	det_no_visible_windows(t, baseline)
	detaching_panel := g.panel
	raw_retain(detaching_panel)
	defer raw_release(detaching_panel)
	testing.expect_value(t, detach(h), Result.Ok)
	testing.expect(t, !g_registry.slots[h.slot].open)
	testing.expect_value(t, intrinsics.objc_send(Id, detaching_panel, "delegate"), Id(nil))
	det_no_visible_windows(t, baseline)
}

@(test)
popover_faults :: proc(t: ^testing.T) {
	if !require_main(t) { return }
	fx: Fixture
	defer det_marker("faults")
	defer fx_cleanup(t, &fx)
	defer fault_reset(0)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	baseline := app_snapshot()
	f1, f2: Det
	from := det_spec(&f1, "Old", 0, true, true, 5)
	to := det_spec(&f2, "", 0, false, true, 31)
	f1.a[0].keep_open, f2.a[0].keep_open = true, true
	from.popover, to.popover = true, true
	attach_attempts := det_exhaust_attach(t, &fx, from, "popover attach")
	popup_to_popup := det_exhaust_update(t, &fx, from, to, "popover to popover")
	from.popover = false
	menu_to_popover := det_exhaust_update(t, &fx, from, to, "menu to popover")
	from.popover, to.popover = true, false
	popover_to_menu := det_exhaust_update(t, &fx, from, to, "popover to menu")
	g_marker = {attach_attempts, min(popup_to_popup, menu_to_popover, popover_to_menu)}
	fmt.printfln("POPOVER_FAULTS attach=%d popover_to_popover=%d menu_to_popover=%d popover_to_menu=%d",
	             attach_attempts, popup_to_popup, menu_to_popover, popover_to_menu)
	testing.expect(t, attach_attempts > 0 && g_marker[1] > 0)
	det_no_visible_windows(t, baseline)
}

@(test)
popover_plain_unchanged :: proc(t: ^testing.T) {
	if !require_main(t) { return }
	fx: Fixture
	defer det_marker("plain_unchanged")
	defer fx_cleanup(t, &fx)
	g_witness_on = true
	defer g_witness_on = false
	testing.expect_value(t, begin_accessory(), Result.Ok)
	baseline := app_snapshot()
	acquired := g_acquired
	f: Det
	h := det_attach(t, &fx, det_spec(&f, "Plain", 0, true, true, 5))
	g := &g_graphs[h.slot]
	testing.expect_value(t, intrinsics.objc_send(Id, g.button, "target"), Id(nil))
	testing.expect_value(t, intrinsics.objc_send(NS.SEL, g.button, "action"), NS.SEL(nil))
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, g.button, "sendActionOn:", NS.UInteger(4)), 4)
	testing.expect_value(t, intrinsics.objc_send(Id, g.button, "menu"), g.menu)
	for k in ([?]Kind{.Panel, .Effect, .Content, .Pop_Button}) {
		testing.expect_value(t, g_acquired[k], acquired[k])
	}
	det_no_visible_windows(t, baseline)
}
