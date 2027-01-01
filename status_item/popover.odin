#+build darwin
#+private
package status_item

import "base:intrinsics"
import "base:runtime"
import st "state"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

POP_PANEL_CLASS_NAME: cstring : "GekkoPopoverPanel"
POP_W :: st.PANEL_WIDTH
POP_PAD_X :: f64(12)
POP_PAD_Y :: f64(10)
POP_LEVEL :: NS.Integer(101) // NSPopUpMenuWindowLevel
POP_MAT_HUD :: NS.Integer(13) // NSVisualEffectMaterialHUDWindow

g_pop_panel_class: NS.Class

srgb_color :: proc(r, g, b, a: f64) -> Id {
	return intrinsics.objc_send(Id, class_id("NSColor"), "colorWithSRGBRed:green:blue:alpha:", r, g, b, a)
}

pop_can_become_key :: proc "c" (_: Id, _: NS.SEL) -> bool {
	return true
}

// lifetime: AppKit holds self for the callback. The registry keeps its panel only
// while published, and panel_dismiss compares identity before changing any slot.
pop_cancel_op :: proc "c" (self: Id, _: NS.SEL, _: Id) {
	if !on_main() { return }
	context = runtime.default_context()
	panel_dismiss(self)
}

// lifetime: AppKit holds self for this delegate call. Retirement clears the delegate.
pop_did_resign_key :: proc "c" (self: Id, _: NS.SEL, _: Id) {
	if !on_main() { return }
	context = runtime.default_context()
	panel_dismiss(self)
}

ensure_popover_panel_class :: proc() -> bool {
	if g_pop_panel_class != nil { return true }
	if ObjC.objc_lookUpClass(POP_PANEL_CLASS_NAME) != nil { return false }
	super := intrinsics.objc_find_class("NSPanel")
	if super == nil { return false }
	c := ObjC.objc_allocateClassPair(super, POP_PANEL_CLASS_NAME, 0)
	if c == nil { return false }
	methods := [?]struct {name: cstring, imp: rawptr, encoding: cstring}{
		{"canBecomeKeyWindow", rawptr(pop_can_become_key), "B@:"},
		{"cancelOperation:", rawptr(pop_cancel_op), "v@:@"},
		{"windowDidResignKey:", rawptr(pop_did_resign_key), "v@:@"},
	}
	ok := native_superclass_matches(c, super)
	for method in methods {
		sel := ObjC.sel_registerName(method.name)
		if sel == nil || !ObjC.class_addMethod(c, sel, auto_cast method.imp, method.encoding) {
			ok = false
			break
		}
	}
	for method in methods {
		ok = ok && native_method_matches(c, ObjC.sel_registerName(method.name), method.imp)
	}
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return false
	}
	ObjC.objc_registerClassPair(c)
	g_pop_panel_class = c
	return true
}

// lifetime: the caller owns the staged graph; on success the panel owns its effect view.
popover_build_panel :: proc(g: ^Graph) -> bool {
	if fault() || !ensure_popover_panel_class() { return false }
	raw := intrinsics.objc_send(Id, (Id)(g_pop_panel_class), "alloc")
	if raw == nil { return false }
	rect := NS.Rect{{0, 0}, {POP_W, g.height}}
	// Borderless | NonactivatingPanel.
	panel := intrinsics.objc_send(Id, raw, "initWithContentRect:styleMask:backing:defer:", rect, NS.UInteger(128), NS.UInteger(2), bool(false))
	if panel == nil { return false }
	g.panel = own(.Panel, panel)
	attach_witness(panel, .Panel)
	intrinsics.objc_send(nil, panel, "setReleasedWhenClosed:", bool(false))

	appearance_name := ns_string("NSAppearanceNameDarkAqua")
	if appearance_name == nil { return false }
	defer release(.String, appearance_name)
	dark := intrinsics.objc_send(Id, class_id("NSAppearance"), "appearanceNamed:", appearance_name)
	clear := intrinsics.objc_send(Id, class_id("NSColor"), "clearColor")
	if dark == nil || clear == nil { return false }
	intrinsics.objc_send(nil, panel, "setAppearance:", dark)
	intrinsics.objc_send(nil, panel, "setLevel:", POP_LEVEL)
	intrinsics.objc_send(nil, panel, "setOpaque:", bool(false))
	intrinsics.objc_send(nil, panel, "setBackgroundColor:", clear)
	intrinsics.objc_send(nil, panel, "setHasShadow:", bool(true))
	intrinsics.objc_send(nil, panel, "setHidesOnDeactivate:", bool(false))
	intrinsics.objc_send(nil, panel, "setCollectionBehavior:", NS.UInteger(257)) // CanJoinAllSpaces | FullScreenAuxiliary
	intrinsics.objc_send(nil, panel, "setDelegate:", panel)

	if fault() { return false }
	view := popover_view("NSVisualEffectView", rect)
	if view == nil { return false }
	effect := own(.Effect, view)
	defer release(.Effect, effect)
	attach_witness(effect, .Effect)
	intrinsics.objc_send(nil, effect, "setMaterial:", POP_MAT_HUD)
	intrinsics.objc_send(nil, effect, "setBlendingMode:", NS.Integer(0)) // BehindWindow
	intrinsics.objc_send(nil, effect, "setState:", NS.Integer(1)) // Active
	intrinsics.objc_send(nil, effect, "setWantsLayer:", bool(true))

	layer := intrinsics.objc_send(Id, effect, "layer")
	bg := srgb_color(0.12, 0.13, 0.16, 0.62)
	border := srgb_color(1.0, 1.0, 1.0, 0.14)
	if layer == nil || bg == nil || border == nil { return false }
	bg_color := intrinsics.objc_send(rawptr, bg, "CGColor")
	border_color := intrinsics.objc_send(rawptr, border, "CGColor")
	if bg_color == nil || border_color == nil { return false }
	intrinsics.objc_send(nil, layer, "setCornerRadius:", f64(11))
	intrinsics.objc_send(nil, layer, "setMasksToBounds:", bool(true))
	intrinsics.objc_send(nil, layer, "setBorderWidth:", f64(1))
	intrinsics.objc_send(nil, layer, "setBackgroundColor:", bg_color)
	intrinsics.objc_send(nil, layer, "setBorderColor:", border_color)
	intrinsics.objc_send(nil, panel, "setContentView:", effect)
	g.effect = effect
	return true
}

// Returns a +1 view. AppKit's init consumes the allocated receiver on failure.
popover_view :: proc(name: cstring, frame: NS.Rect) -> Id {
	raw := intrinsics.objc_send(Id, class_id(name), "alloc")
	if raw == nil { return nil }
	return intrinsics.objc_send(Id, raw, "initWithFrame:", frame)
}

// lifetime: the staged content owns each new subview after addSubview.
popover_add_decoration :: proc(content, view: Id) {
	intrinsics.objc_send(nil, view, "setAccessibilityElement:", bool(false))
	intrinsics.objc_send(nil, content, "addSubview:", view)
	intrinsics.objc_send(nil, view, "release")
}

// lifetime: caller owns the staged graph and the validated plan; neither is published here.
popover_build_content :: proc(g: ^Graph, plan: ^st.Plan) -> bool {
	if fault() { return false }
	g.content = own(.Content, popover_view("NSView", NS.Rect{{0, 0}, {POP_W, g.height}}))
	if g.content == nil { return false }
	attach_witness(g.content, .Content)

	fonts := #partial [st.Look]Id{
		.Command = intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:weight:", f64(12.5), f64(0)),
		.Value = intrinsics.objc_send(Id, class_id("NSFont"), "monospacedDigitSystemFontOfSize:weight:", f64(12.5), f64(0)),
		.Header = intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:weight:", f64(11.5), f64(0.23)),
		.Detail = intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:", f64(11)),
	}
	ink := srgb_color(0.97, 0.97, 0.99, 1)
	dim := srgb_color(0.80, 0.82, 0.86, 1)
	divider := srgb_color(1, 1, 1, 0.12)
	sel := ObjC.sel_registerName("popoverAction:")
	if fonts[.Command] == nil || fonts[.Value] == nil || fonts[.Header] == nil ||
	   fonts[.Detail] == nil || ink == nil || dim == nil || divider == nil || sel == nil {
		return false
	}

	y := g.height - POP_PAD_Y
	defer g_ctx_row = -1
	for i in 0 ..< plan.n {
		g_ctx_row = i
		f := plan.rows[i]
		look := st.look_of(f)
		rh := st.look_height(look)
		y -= rh
		if look == .Separator {
			sep := popover_view("NSBox", NS.Rect{{POP_PAD_X, y + rh/2}, {POP_W - 2*POP_PAD_X, 1}})
			if sep == nil { return false }
			intrinsics.objc_send(nil, sep, "setBoxType:", NS.UInteger(4)) // NSBoxCustom
			intrinsics.objc_send(nil, sep, "setBorderWidth:", f64(0))
			intrinsics.objc_send(nil, sep, "setFillColor:", divider)
			popover_add_decoration(g.content, sep)
			continue
		}
		title := intrinsics.objc_send(Id, g.rows[i], "title")
		if title == nil { return false }
		if look == .Command {
			if fault() { return false }
			btn := own(.Pop_Button, popover_view("NSButton", NS.Rect{{POP_PAD_X, y+2}, {POP_W-2*POP_PAD_X, rh-4}}))
			if btn == nil { return false }
			g.buttons[i] = btn
			attach_witness(btn, .Pop_Button)
			intrinsics.objc_send(nil, btn, "setTitle:", title)
			intrinsics.objc_send(nil, btn, "setAccessibilityLabel:", title)
			intrinsics.objc_send(nil, btn, "setBordered:", bool(false))
			intrinsics.objc_send(nil, btn, "setButtonType:", NS.UInteger(0)) // MomentaryLight
			intrinsics.objc_send(nil, btn, "setAlignment:", NS.Integer(0)) // Left
			intrinsics.objc_send(nil, btn, "setFont:", fonts[look])
			intrinsics.objc_send(nil, btn, "setContentTintColor:", ink)
			intrinsics.objc_send(nil, btn, "setTarget:", g.target)
			intrinsics.objc_send(nil, btn, "setAction:", sel)
			intrinsics.objc_send(nil, g.content, "addSubview:", btn)
			continue
		}

		x := POP_PAD_X + 2
		if !st.pair_absent(f.images) {
			img := intrinsics.objc_send(Id, g.rows[i], "image")
			if img == nil { return false }
			sz := intrinsics.objc_send(Size, img, "size")
			iw := sz.width if sz.width > 0 else 16.0
			ih := sz.height if sz.height > 0 else 16.0
			view := popover_view("NSImageView", NS.Rect{{x, y + (rh-ih)/2}, {iw, ih}})
			if view == nil { return false }
			intrinsics.objc_send(nil, view, "setImage:", img)
			popover_add_decoration(g.content, view)
			x += iw + 6
		}
		label := intrinsics.objc_send(Id, class_id("NSTextField"), "labelWithString:", title)
		if label == nil { return false }
		intrinsics.objc_send(nil, label, "setFrame:", NS.Rect{{x, y+1}, {POP_W-x-POP_PAD_X, rh-2}})
		intrinsics.objc_send(nil, label, "setFont:", fonts[look])
		intrinsics.objc_send(nil, label, "setTextColor:", ink if look == .Value else dim)
		intrinsics.objc_send(nil, label, "setAccessibilityLabel:", title)
		intrinsics.objc_send(nil, g.content, "addSubview:", label)
	}
	return true
}

// lifetime: the graph owns its title, tooltip and empty fallback through installation.
graph_label :: proc(g: ^Graph) -> Id {
	return g.title if g.title != nil else (g.tip if g.tip != nil else g.empty)
}

// lifetime: the caller owns g and keeps its panel and button live through the position change.
popover_position :: proc(g: ^Graph, button: Id) -> bool {
	win := intrinsics.objc_send(Id, button, "window")
	if win == nil { return false }
	bounds := intrinsics.objc_send(NS.Rect, button, "bounds")
	local := intrinsics.objc_send(NS.Rect, button, "convertRect:toView:", bounds, Id(nil))
	frame := intrinsics.objc_send(NS.Rect, win, "convertRectToScreen:", local)
	visible: st.Rect
	if screen := intrinsics.objc_send(Id, win, "screen"); screen != nil {
		vf := intrinsics.objc_send(NS.Rect, screen, "visibleFrame")
		visible = {vf.origin.x, vf.origin.y, vf.size.width, vf.size.height}
	}
	x, y := st.place({frame.origin.x, frame.origin.y, frame.size.width, frame.size.height}, visible, g.height)
	intrinsics.objc_send(nil, g.panel, "setFrame:display:", NS.Rect{{x, y}, {POP_W, g.height}}, bool(true))
	return true
}

// lifetime: called under mutation guard with the staged graph and both revisions alive.
popover_install :: proc(g: ^Graph, button: Id, open: bool) {
	if g.panel == nil { return }
	intrinsics.objc_send(nil, g.panel, "setAccessibilityLabel:", graph_label(g))
	intrinsics.objc_send(nil, g.effect, "addSubview:", g.content)
	if open && g.host == .Registered && popover_position(g, button) {
		return
	}
	frame := NS.Rect{{0, 0}, {POP_W, g.height}}
	if open && g.host == .Registered {
		old := intrinsics.objc_send(NS.Rect, g.panel, "frame")
		frame.origin = {old.origin.x, old.origin.y + old.size.height - g.height}
	}
	intrinsics.objc_send(nil, g.panel, "setFrame:display:", frame, bool(false))
}

// lifetime: g owns the buttons, content and any retiring panel until their releases.
popover_retire :: proc(g: ^Graph) {
	for i in 0 ..< g.nrows {
		if btn := g.buttons[i]; btn != nil {
			intrinsics.objc_send(nil, btn, "setAction:", NS.SEL(nil))
			intrinsics.objc_send(nil, btn, "setTarget:", Id(nil))
			release(.Pop_Button, btn)
			g.buttons[i] = nil
		}
	}
	if g.panel != nil {
		intrinsics.objc_send(nil, g.panel, "setDelegate:", Id(nil))
		intrinsics.objc_send(nil, g.panel, "orderOut:", Id(nil))
	}
	if g.content != nil {
		intrinsics.objc_send(nil, g.content, "removeFromSuperview")
		release(.Content, g.content)
	}
	release(.Panel, g.panel)
	g.panel, g.effect, g.content = nil, nil, nil
}

popover_show :: proc(t: st.Token, sender: Id) -> bool {
	g := &g_graphs[t.slot]
	if g.host != .Registered { return true }
	app := existing_app()
	if app == nil || g.panel == nil { return false }
	// lifetime: this retain spans AppKit calls that can reenter the facade.
	panel := retain(.Panel, g.panel)
	defer release(.Panel, panel)
	if !popover_position(g, sender) { return false }
	if g.panel == panel && g_registry.slots[t.slot].open {
		intrinsics.objc_send(nil, app, "activateIgnoringOtherApps:", bool(true))
	}
	if g.panel == panel && g_registry.slots[t.slot].open {
		intrinsics.objc_send(nil, panel, "makeKeyAndOrderFront:", Id(nil))
	}
	return true
}

// lifetime: the currently published graph owns the panel when the close begins.
popover_hide :: proc(slot: u32) {
	g := &g_graphs[slot]
	if g.host == .Registered && g.panel != nil {
		panel := retain(.Panel, g.panel)
		intrinsics.objc_send(nil, panel, "orderOut:", Id(nil))
		release(.Panel, panel)
	}
}

panel_dismiss :: proc(panel: Id) {
	if panel == nil { return }
	for slot in 0 ..< st.MAX_SLOTS {
		if g_graphs[slot].panel == panel {
			if st.dismiss(&g_registry, u32(slot)) == .Ok {
				popover_hide(u32(slot))
			}
			return
		}
	}
}

menu_show :: proc(slot: u32, button: Id) {
	g := &g_graphs[slot]
	if g.host != .Registered || g.item == nil || g.menu == nil || g.target == nil { return }
	// lifetime: the local retains survive the nested tracking loop, including update/detach.
	item := retain(.Status_Item, g.item)
	menu := retain(.Menu, g.menu)
	target := retain(.Target, g.target)
	defer release(.Status_Item, item)
	defer release(.Menu, menu)
	defer release(.Target, target)
	intrinsics.objc_send(nil, item, "setMenu:", menu)
	intrinsics.objc_send(nil, button, "performClick:", Id(nil))
	if g.item == item && g.target == target {
		intrinsics.objc_send(nil, item, "setMenu:", Id(nil))
	}
}

current_click_secondary :: proc() -> bool {
	app := existing_app()
	if app == nil { return false }
	event := intrinsics.objc_send(Id, app, "currentEvent")
	if event == nil { return false }
	typ := intrinsics.objc_send(NS.UInteger, event, "type")
	flags := intrinsics.objc_send(NS.UInteger, event, "modifierFlags")
	return st.secondary_click(u64(typ), u64(flags))
}

// lifetime: self's ivar is copied before presentation; the published host owns sender.
imp_toggle_popover :: proc "c" (self: Id, _: NS.SEL, sender: Id) {
	if !on_main() || sender == nil { return }
	context = runtime.default_context()
	p := token_slot(self)
	if p == nil || p.slot >= st.MAX_SLOTS { return }
	t := p^
	g := &g_graphs[t.slot]
	if g.target != self || !g.clicks { return }
	button := g.button
	if g.host == .Registered {
		button = intrinsics.objc_send(Id, g.item, "button")
	}
	if sender != button { return }
	was_open := g_registry.slots[t.slot].open
	out, sent := st.click(&g_registry, t, true, current_click_secondary())
	switch out {
	case .Opened:
		if !popover_show(t, button) {
			_ = st.dismiss(&g_registry, t.slot)
		}
	case .Closed:
		popover_hide(t.slot)
	case .Primary:
		g_outcomes[sent] += 1
		if was_open { popover_hide(t.slot) }
	case .Menu:
		menu_show(t.slot, button)
	case .Busy, .Ignored:
	}
}

// lifetime: the published graph owns the receiver and row controls, and these
// borrowed identities are used only for comparison before any AppKit close call.
imp_popover_action :: proc "c" (self: Id, _: NS.SEL, sender: Id) {
	if !on_main() || sender == nil { return }
	context = runtime.default_context()
	p := token_slot(self)
	if p == nil || p.slot >= st.MAX_SLOTS { return }
	t := p^
	g := &g_graphs[t.slot]
	if g.target != self { return }
	row := -1
	for i in 0 ..< g.nrows {
		if g.buttons[i] == sender {
			row = i
			break
		}
	}
	out, closed := st.press(&g_registry, t, true, row)
	g_outcomes[out] += 1
	if closed { popover_hide(t.slot) }
}
