#+build darwin
#+private
package status_item

// Non-modal floating popover panel for status items with `Spec.popover = true`.
// Unlike NSMenu, this panel never enters NSEventTrackingRunLoopMode, so the
// main loop keeps pumping while open, rows with `keep_open = true` (e.g. Refresh)
// stay open, and `update()` refreshes all rows in-place.

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import st "state"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

POP_PANEL_CLASS_NAME: cstring : "GekkoPopoverPanel"
POP_W :: f64(284)
POP_PAD_X :: f64(12)
POP_PAD_Y :: f64(10)
POP_BTN_H :: f64(28)
POP_INFO_H :: f64(21)
POP_SUB_H :: f64(18)
POP_SEP_H :: f64(12)
POP_LEVEL :: NS.Integer(101) // NSPopUpMenuWindowLevel
POP_MAT_HUD :: NS.Integer(13) // NSVisualEffectMaterialHUDWindow

@(private = "file")
srgb_color :: proc(r, g, b, a: f64) -> Id {
	return intrinsics.objc_send(
		Id,
		class_id("NSColor"),
		"colorWithSRGBRed:green:blue:alpha:",
		r, g, b, a,
	)
}

@(private = "file")
g_pop_panel_class: NS.Class

@(private = "package")
Popover_Slot :: struct {
	panel:   Id, // GekkoPopoverPanel (+1)
	effect:  Id, // NSVisualEffectView (retained by panel)
	open:    bool,
	last_h:  f64,
}

@(private = "package")
g_popovers: [st.MAX_SLOTS]Popover_Slot

@(private = "file")
pop_can_become_key :: proc "c" (self: ^NS.Object, _: NS.SEL) -> bool {
	return true
}

@(private = "file")
pop_cancel_op :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) {
	if !on_main() { return }
	context = runtime.default_context()
	for i in 0 ..< st.MAX_SLOTS {
		if g_popovers[i].panel == self {
			popover_close(u32(i))
			break
		}
	}
}

@(private = "file")
pop_did_resign_key :: proc "c" (self: ^NS.Object, _: NS.SEL, notif: ^NS.Object) {
	if !on_main() { return }
	context = runtime.default_context()
	for i in 0 ..< st.MAX_SLOTS {
		if g_popovers[i].panel == self {
			popover_close(u32(i))
			break
		}
	}
}

@(private = "file")
ensure_popover_panel_class :: proc() -> bool {
	if g_pop_panel_class != nil { return true }
	if existing := intrinsics.objc_find_class(POP_PANEL_CLASS_NAME); existing != nil {
		g_pop_panel_class = existing
		return true
	}
	super := intrinsics.objc_find_class("NSPanel")
	if super == nil { return false }
	c := ObjC.objc_allocateClassPair(super, POP_PANEL_CLASS_NAME, 0)
	if c == nil { return false }
	ok := true
	ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("canBecomeKeyWindow"), auto_cast pop_can_become_key, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("cancelOperation:"), auto_cast pop_cancel_op, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("windowDidResignKey:"), auto_cast pop_did_resign_key, "v@:@")) && ok
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return false
	}
	ObjC.objc_registerClassPair(c)
	g_pop_panel_class = c
	return true
}

@(private = "file")
popover_ensure :: proc(slot: u32) -> bool {
	if slot >= st.MAX_SLOTS { return false }
	ps := &g_popovers[slot]
	if ps.panel != nil { return true }
	if !ensure_popover_panel_class() { return false }

	raw := intrinsics.objc_send(Id, (Id)(g_pop_panel_class), "alloc")
	rect := NS.Rect{{0, 0}, {POP_W, 100}}
	// Borderless (0) | NonactivatingPanel (1<<7) = 128
	panel := intrinsics.objc_send(Id, raw, "initWithContentRect:styleMask:backing:defer:", rect, NS.UInteger(128), NS.UInteger(2), bool(false))
	if panel == nil { return false }
	intrinsics.objc_send(nil, panel, "setLevel:", POP_LEVEL)
	intrinsics.objc_send(nil, panel, "setOpaque:", bool(false))
	clear := intrinsics.objc_send(Id, class_id("NSColor"), "clearColor")
	intrinsics.objc_send(nil, panel, "setBackgroundColor:", clear)
	intrinsics.objc_send(nil, panel, "setHasShadow:", bool(true))
	intrinsics.objc_send(nil, panel, "setHidesOnDeactivate:", bool(false))
	intrinsics.objc_send(nil, panel, "setReleasedWhenClosed:", bool(false))
	// CanJoinAllSpaces (1) | FullScreenAuxiliary (256)
	intrinsics.objc_send(nil, panel, "setCollectionBehavior:", NS.UInteger(257))
	intrinsics.objc_send(nil, panel, "setDelegate:", panel)
	if dark := intrinsics.objc_send(Id, class_id("NSAppearance"), "appearanceNamed:", NS.AT("NSAppearanceNameDarkAqua")); dark != nil {
		intrinsics.objc_send(nil, panel, "setAppearance:", dark)
	}

	vraw := intrinsics.objc_send(Id, class_id("NSVisualEffectView"), "alloc")
	effect := intrinsics.objc_send(Id, vraw, "initWithFrame:", rect)
	if effect == nil {
		intrinsics.objc_send(nil, panel, "release")
		return false
	}
	intrinsics.objc_send(nil, effect, "setMaterial:", POP_MAT_HUD)
	intrinsics.objc_send(nil, effect, "setBlendingMode:", NS.Integer(0)) // BehindWindow
	intrinsics.objc_send(nil, effect, "setState:", NS.Integer(1)) // Active
	intrinsics.objc_send(nil, effect, "setWantsLayer:", bool(true))
	if layer := intrinsics.objc_send(Id, effect, "layer"); layer != nil {
		intrinsics.objc_send(nil, layer, "setCornerRadius:", f64(11.0))
		intrinsics.objc_send(nil, layer, "setMasksToBounds:", bool(true))
		intrinsics.objc_send(nil, layer, "setBorderWidth:", f64(1.0))
		if bg := srgb_color(0.12, 0.13, 0.16, 0.62); bg != nil {
			intrinsics.objc_send(nil, layer, "setBackgroundColor:", intrinsics.objc_send(rawptr, bg, "CGColor"))
		}
		if border := srgb_color(1.0, 1.0, 1.0, 0.14); border != nil {
			intrinsics.objc_send(nil, layer, "setBorderColor:", intrinsics.objc_send(rawptr, border, "CGColor"))
		}
	}
	intrinsics.objc_send(nil, panel, "setContentView:", effect)
	intrinsics.objc_send(nil, effect, "release")

	ps.panel = panel
	ps.effect = effect
	return true
}

@(private = "file")
popover_row_height :: proc(f: st.Flat) -> f64 {
	if f.kind == .Separator { return POP_SEP_H }
	if f.enabled { return POP_BTN_H }
	if strings.has_prefix(f.title, "Reset:") || strings.has_prefix(f.title, "Refreshing") {
		return POP_SUB_H
	}
	return POP_INFO_H
}

@(private = "file")
popover_position :: proc(slot: u32, h: f64) {
	if slot >= st.MAX_SLOTS { return }
	ps := &g_popovers[slot]
	g := &g_graphs[slot]
	if ps.panel == nil || g.item == nil { return }
	btn := intrinsics.objc_send(Id, g.item, "button")
	if btn == nil { return }
	btn_win := intrinsics.objc_send(Id, btn, "window")
	if btn_win == nil { return }
	bf := intrinsics.objc_send(NS.Rect, btn, "frame")
	screen_r := intrinsics.objc_send(NS.Rect, btn_win, "convertRectToScreen:", bf)

	x := screen_r.origin.x
	y := screen_r.origin.y - h - 4.0
	if scr := intrinsics.objc_send(Id, btn_win, "screen"); scr != nil {
		vf := intrinsics.objc_send(NS.Rect, scr, "visibleFrame")
		if x + POP_W > vf.origin.x + vf.size.width - 6.0 {
			x = vf.origin.x + vf.size.width - POP_W - 6.0
		}
		if x < vf.origin.x + 6.0 {
			x = vf.origin.x + 6.0
		}
		if y < vf.origin.y + 6.0 {
			y = vf.origin.y + 6.0
		}
	}
	frame := NS.Rect{{x, y}, {POP_W, h}}
	intrinsics.objc_send(nil, ps.panel, "setFrame:display:", frame, bool(true))
	if ps.effect != nil {
		intrinsics.objc_send(nil, ps.effect, "setFrame:", NS.Rect{{0, 0}, {POP_W, h}})
	}
	ps.last_h = h
}

// Rebuilds the popover's subviews from `plan` and `g` (preserving open state).
// Returns false if the panel or any required command control could not be built.
@(private = "package")
popover_rebuild :: proc(slot: u32, g: ^Graph, plan: ^st.Plan) -> bool {
	if slot >= st.MAX_SLOTS || !g.popover { return false }
	if !popover_ensure(slot) { return false }
	ps := &g_popovers[slot]
	if ps.effect == nil { return false }

	// Remove prior subviews cleanly.
	if subs := intrinsics.objc_send(Id, ps.effect, "subviews"); subs != nil {
		copied := intrinsics.objc_send(Id, subs, "copy")
		if copied != nil {
			cnt := int(intrinsics.objc_send(NS.UInteger, copied, "count"))
			for i in 0 ..< cnt {
				v := intrinsics.objc_send(Id, copied, "objectAtIndex:", NS.UInteger(i))
				if v != nil {
					intrinsics.objc_send(nil, v, "removeFromSuperview")
				}
			}
			intrinsics.objc_send(nil, copied, "release")
		}
	}

	total_h := POP_PAD_Y * 2
	for i in 0 ..< plan.n {
		total_h += popover_row_height(plan.rows[i])
	}
	total_h = max(total_h, 40.0)

	// Update panel frame (keeps top edge anchored below status item).
	if ps.open {
		popover_position(slot, total_h)
	} else {
		intrinsics.objc_send(nil, ps.panel, "setFrame:display:", NS.Rect{{0, 0}, {POP_W, total_h}}, bool(false))
		intrinsics.objc_send(nil, ps.effect, "setFrame:", NS.Rect{{0, 0}, {POP_W, total_h}})
		ps.last_h = total_h
	}

	font_cmd := intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:weight:", f64(12.5), f64(0.0))
	font_info := intrinsics.objc_send(Id, class_id("NSFont"), "monospacedDigitSystemFontOfSize:weight:", f64(12.5), f64(0.0))
	font_head := intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:weight:", f64(11.5), f64(0.23)) // semibold
	font_sub := intrinsics.objc_send(Id, class_id("NSFont"), "systemFontOfSize:", f64(11.0))
	col_label := srgb_color(0.97, 0.97, 0.99, 1.0) // dashboard INK
	col_sec := srgb_color(0.80, 0.82, 0.86, 1.0) // dashboard DIM
	col_sep := srgb_color(1.0, 1.0, 1.0, 0.12) // dashboard DIVIDER
	col_btn := srgb_color(0.17, 0.18, 0.20, 0.88) // dashboard BUTTON
	sel := ObjC.sel_registerName("popoverAction:")

	// AppKit NSView default coordinates have y=0 at bottom, so lay out from top downward.
	cur_y := total_h - POP_PAD_Y
	for i in 0 ..< plan.n {
		f := plan.rows[i]
		rh := popover_row_height(f)
		cur_y -= rh
		if f.kind == .Separator {
			braw := intrinsics.objc_send(Id, class_id("NSBox"), "alloc")
			sep := intrinsics.objc_send(Id, braw, "initWithFrame:", NS.Rect{{POP_PAD_X, cur_y + rh/2.0}, {POP_W - 2*POP_PAD_X, 1.0}})
			if sep != nil {
				intrinsics.objc_send(nil, sep, "setBoxType:", NS.UInteger(4)) // NSBoxCustom
				intrinsics.objc_send(nil, sep, "setBorderWidth:", f64(0.0))
				intrinsics.objc_send(nil, sep, "setFillColor:", col_sep)
				intrinsics.objc_send(nil, ps.effect, "addSubview:", sep)
				intrinsics.objc_send(nil, sep, "release")
			}
			continue
		}

		title := ns_string(f.title)
		if title == nil { return false }
		defer release(.String, title)

		if f.enabled {
			braw := intrinsics.objc_send(Id, class_id("NSButton"), "alloc")
			btn := intrinsics.objc_send(Id, braw, "initWithFrame:", NS.Rect{{POP_PAD_X, cur_y + 2.0}, {POP_W - 2*POP_PAD_X, rh - 4.0}})
			if btn == nil { return false }
			intrinsics.objc_send(nil, btn, "setTitle:", title)
			intrinsics.objc_send(nil, btn, "setBordered:", bool(false))
			intrinsics.objc_send(nil, btn, "setButtonType:", NS.UInteger(0)) // MomentaryLight
			intrinsics.objc_send(nil, btn, "setAlignment:", NS.Integer(0)) // Left
			intrinsics.objc_send(nil, btn, "setFont:", font_cmd)
			intrinsics.objc_send(nil, btn, "setContentTintColor:", col_label)
			intrinsics.objc_send(nil, btn, "setWantsLayer:", bool(true))
			if blayer := intrinsics.objc_send(Id, btn, "layer"); blayer != nil {
				intrinsics.objc_send(nil, blayer, "setCornerRadius:", f64(5.0))
				intrinsics.objc_send(nil, blayer, "setMasksToBounds:", bool(true))
				if col_btn != nil {
					intrinsics.objc_send(nil, blayer, "setBackgroundColor:", intrinsics.objc_send(rawptr, col_btn, "CGColor"))
				}
			}
			intrinsics.objc_send(nil, btn, "setTarget:", g.target)
			intrinsics.objc_send(nil, btn, "setAction:", sel)
			intrinsics.objc_send(nil, btn, "setTag:", NS.Integer(i))
			intrinsics.objc_send(nil, ps.effect, "addSubview:", btn)
			intrinsics.objc_send(nil, btn, "release")
		} else {
			tx := POP_PAD_X + 2.0
			if !st.pair_absent(f.images) && g.space != nil {
				img := make_pair_image(f.images, g.space)
				if img != nil {
					sz := intrinsics.objc_send(Size, img, "size")
					iw := sz.width if sz.width > 0 else 16.0
					ih := sz.height if sz.height > 0 else 16.0
					iraw := intrinsics.objc_send(Id, class_id("NSImageView"), "alloc")
					iv := intrinsics.objc_send(Id, iraw, "initWithFrame:", NS.Rect{{tx, cur_y + (rh - ih)/2.0}, {iw, ih}})
					if iv != nil {
						intrinsics.objc_send(nil, iv, "setImage:", img)
						intrinsics.objc_send(nil, ps.effect, "addSubview:", iv)
						intrinsics.objc_send(nil, iv, "release")
					}
					release(.Image, img)
					tx += iw + 6.0
				}
			}
			lbl := intrinsics.objc_send(Id, class_id("NSTextField"), "labelWithString:", title)
			if lbl != nil {
				is_sub := strings.has_prefix(f.title, "Reset:") || strings.has_prefix(f.title, "Refreshing")
				is_hdr := !is_sub && st.pair_absent(f.images) && !strings.has_prefix(f.title, "Daily ") && !strings.has_prefix(f.title, "Weekly ")
				intrinsics.objc_send(nil, lbl, "setFrame:", NS.Rect{{tx, cur_y + 1.0}, {POP_W - tx - POP_PAD_X, rh - 2.0}})
				if is_sub {
					intrinsics.objc_send(nil, lbl, "setFont:", font_sub)
					intrinsics.objc_send(nil, lbl, "setTextColor:", col_sec)
				} else if is_hdr {
					intrinsics.objc_send(nil, lbl, "setFont:", font_head)
					intrinsics.objc_send(nil, lbl, "setTextColor:", col_sec)
				} else {
					intrinsics.objc_send(nil, lbl, "setFont:", font_info)
					intrinsics.objc_send(nil, lbl, "setTextColor:", col_label)
				}
				intrinsics.objc_send(nil, ps.effect, "addSubview:", lbl)
			}
		}
	}
	return true
}

@(private = "package")
popover_close :: proc(slot: u32) {
	if slot >= st.MAX_SLOTS { return }
	ps := &g_popovers[slot]
	if ps.panel != nil && ps.open {
		ps.open = false
		intrinsics.objc_send(nil, ps.panel, "orderOut:", Id(nil))
	}
}

@(private = "package")
popover_destroy :: proc(slot: u32) {
	if slot >= st.MAX_SLOTS { return }
	ps := &g_popovers[slot]
	if ps.panel != nil {
		ps.open = false
		intrinsics.objc_send(nil, ps.panel, "setDelegate:", Id(nil))
		intrinsics.objc_send(nil, ps.panel, "orderOut:", Id(nil))
		intrinsics.objc_send(nil, ps.panel, "release")
		ps.panel = nil
		ps.effect = nil
		ps.last_h = 0
	}
}

@(private = "file")
is_secondary_click :: proc() -> bool {
	app := existing_app()
	if app == nil { return false }
	ev := intrinsics.objc_send(Id, app, "currentEvent")
	if ev == nil { return false }
	// NSEventTypeRightMouseDown = 3, NSEventTypeRightMouseUp = 4
	etype := intrinsics.objc_send(NS.UInteger, ev, "type")
	if etype == 3 || etype == 4 { return true }
	// Control + Left click (NSEventModifierFlagControl = 1 << 18)
	flags := intrinsics.objc_send(NS.UInteger, ev, "modifierFlags")
	return (flags & (1 << 18)) != 0
}

@(private = "package")
imp_toggle_popover :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) {
	if !on_main() { return }
	context = runtime.default_context()
	p := token_slot(self)
	if p == nil || p.slot >= st.MAX_SLOTS { return }
	slot := p.slot
	g := &g_graphs[slot]
	if g.target != self { return }
	if g.primary_idx >= 0 && g.primary_idx < g.nrows && !is_secondary_click() {
		popover_close(slot)
		_ = action_received(self, g.rows[g.primary_idx])
		return
	}
	if !g.popover {
		if g.item != nil && g.menu != nil {
			if btn := intrinsics.objc_send(Id, g.item, "button"); btn != nil {
				intrinsics.objc_send(nil, g.item, "setMenu:", g.menu)
				intrinsics.objc_send(nil, btn, "performClick:", Id(nil))
				intrinsics.objc_send(nil, g.item, "setMenu:", Id(nil))
			}
		}
		return
	}
	ps := &g_popovers[slot]
	if ps.open {
		popover_close(slot)
		return
	}
	if !popover_ensure(slot) { return }
	popover_position(slot, ps.last_h if ps.last_h > 0 else 120.0)
	if app := existing_app(); app != nil {
		intrinsics.objc_send(nil, app, "activateIgnoringOtherApps:", bool(true))
	}
	ps.open = true
	intrinsics.objc_send(nil, ps.panel, "makeKeyAndOrderFront:", Id(nil))
}

@(private = "package")
imp_popover_action :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) {
	if !on_main() || sender == nil { return }
	context = runtime.default_context()
	p := token_slot(self)
	if p == nil || p.slot >= st.MAX_SLOTS { return }
	slot := p.slot
	g := &g_graphs[slot]
	if g.target != self || !g.popover { return }
	idx := int(intrinsics.objc_send(NS.Integer, sender, "tag"))
	if idx < 0 || idx >= g.nrows { return }
	keep := g.keep_open[idx]
	row_item := g.rows[idx]
	if !keep {
		popover_close(slot)
	}
	_ = action_received(self, row_item)
}
