#+build darwin
package main

// Example: a window with one three-row menu, built from public API only. popup owns the
// menu, shapes paints the panel, accessibility publishes the rows, window.KEY_ESCAPE
// dismisses it and the visibility hook closes it when the window goes away.
//
//   consumer                    opens a window. Escape closes the menu, M opens it again.
//   consumer --scenario NAME    visibility, cover or rows, scripted by driver.odin

import "core:fmt"
import "core:os"
import ax "../../../accessibility"
import gm "../../../metal"
import "../../../popup"
import shapes "../../../shapes"
import "../../../window"
import gpu "../../../gpu"
import MTL "vendor:darwin/Metal"

ROWS :: 3
ROW_HEIGHT :: 24.0
MENU_RECT :: popup.Rect{10, 10, 160, ROWS * ROW_HEIGHT + 8}
NAMES := [ROWS]string{"Open", "Rename", "Delete"}
DISABLED_ROW :: 1
CONTENT_FOCUS :: popup.Focus(1)
MENU_ID :: popup.ID(1)
FRAMES :: 3 // one painter per frame that may be in flight

App :: struct {
	w:          ^window.Window,
	popups:     popup.Owner,
	menu:       popup.Token,
	closed_why: popup.Reason,
	bridge:     ax.Bridge,
	painters:   [FRAMES]shapes.Painter,
	generation: u64,
	selected:   int,
	role:       ax.Role,
	heard:      [16]window.Visibility,
	heard_n:    int,
	script:     Script, // driver.odin
}

menu_open :: proc(a: ^App) -> bool {return popup.live(&a.popups, a.menu)}

publish_rows :: proc(a: ^App) -> bool {
	rows: [ROWS]ax.Element
	count := 0
	if menu_open(a) {
		for i in 0 ..< ROWS {
			rows[i] = {
				id = u64(i + 1), name = NAMES[i], x = MENU_RECT.x, y = MENU_RECT.y + 4 + f64(i) * ROW_HEIGHT,
				width = MENU_RECT.w, height = ROW_HEIGHT, enabled = i != DISABLED_ROW,
				role = a.role, selected = i == a.selected,
			}
		}
		count = ROWS
	}
	a.generation += 1
	return ax.publish(&a.bridge, a.generation, rows[:count])
}

open_menu :: proc(a: ^App) -> bool {
	token, err := popup.open(&a.popups, {
		id = MENU_ID, rect = MENU_RECT, policy = {dismiss = true}, focus = CONTENT_FOCUS,
	})
	if err != .None {return false}
	a.menu, a.closed_why = token, .None
	ok := publish_rows(a)
	window.request_display(a.w)
	return ok
}

menu_closed :: proc(a: ^App, c: popup.Closed) {
	if c.count == 0 {return}
	a.closed_why = c.reason
	if !publish_rows(a) {fmt.eprintln("menu: could not clear the rows")}
	window.request_display(a.w)
}

on_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
	a := (^App)(user)
	a.w = w
	a.role = .Menu_Item
	for &p in a.painters {
		if !shapes.init(&p, renderer) {return false}
	}
	if !ax.attach(&a.bridge, w) {return false}
	if !open_menu(a) {return false}
	return script_start(a)
}

// The panel, then a highlight behind the selected row.
menu_records :: proc(a: ^App, m: window.Metrics, out: ^[4]shapes.Inst) -> (n: int) {
	clip := gpu.Rect{0, 0, m.width, m.height}
	pixels := [2]int{m.pixel_w, m.pixel_h}
	panel := shapes.Panel{
		rect = {MENU_RECT.x, MENU_RECT.y, MENU_RECT.w, MENU_RECT.h}, radius = 8, border = 1,
		fill = {0.16, 0.16, 0.18, 1}, border_color = {0.4, 0.4, 0.45, 1},
		shadow = {offset = {0, 4}, blur = 8, color = {0, 0, 0, 0.45}},
	}
	row := shapes.Panel{
		rect = {MENU_RECT.x + 4, MENU_RECT.y + 4 + f64(a.selected) * ROW_HEIGHT, MENU_RECT.w - 8, ROW_HEIGHT},
		radius = 5, fill = {0.2, 0.4, 0.85, 1},
	}
	for p in ([2]shapes.Panel{panel, row}) {
		recs: [3]shapes.Inst
		count, ok := shapes.panel_records(p, clip, m.scale, pixels, &recs)
		if !ok {continue}
		for r in recs[:count] {
			if n < len(out) {
				out[n] = r
				n += 1
			}
		}
	}
	return
}

on_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	a := (^App)(user)
	att := f.pass->colorAttachments()->object(0)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(MTL.ClearColor{0.85, 0.85, 0.87, 1})
	painter := &a.painters[f.sequence % FRAMES]
	records: [4]shapes.Inst
	n := menu_records(a, f.metrics, &records) if menu_open(a) else 0
	if _, err := shapes.upload(painter, records[:n]); err != .None {return false}
	enc := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if enc == nil {return false}
	defer enc->endEncoding()
	return n == 0 || shapes.emit(painter, enc, {f.metrics.pixel_w, f.metrics.pixel_h}, 0, n)
}

on_key :: proc(w: ^window.Window, user: rawptr, k: window.Key) -> bool {
	a := (^App)(user)
	up := k.kind == .Up
	if k.key_code == window.KEY_ESCAPE {
		r := popup.key(&a.popups, {code = k.key_code, key = .Escape, up = up})
		menu_closed(a, r.closed)
		return r.consumed
	}
	if !up && k.key_code == window.KEY_M && !menu_open(a) {
		open_menu(a)
		return true
	}
	return false
}

// Hidden closes the menu. Covered leaves it open.
on_visibility :: proc(w: ^window.Window, user: rawptr, visibility: window.Visibility) {
	a := (^App)(user)
	if a.heard_n < len(a.heard) {a.heard[a.heard_n] = visibility}
	a.heard_n += 1
	if visibility == .Hidden {menu_closed(a, popup.interrupt(&a.popups, .Hide))}
}

on_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	a := (^App)(user)
	script_cleanup(a)
	ax.detach(&a.bridge)
}

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "--cover-window" {os.exit(cover_window(os.args[2:]))}
	scenario := ""
	if len(os.args) == 3 && os.args[1] == "--scenario" {scenario = os.args[2]}
	if scenario != "" && scenario != "visibility" && scenario != "cover" && scenario != "rows" {
		fmt.eprintln("unknown scenario", scenario)
		os.exit(2)
	}
	a: App
	a.script.name = scenario
	hooks := window.Hooks{init = on_init, draw = on_draw, key = on_key, close = on_close, visibility = on_visibility}
	res := window.run({title = "Menu: Escape closes, M opens", width = 320, height = 200, nonactivating = scenario != ""}, hooks, &a)
	for &p in a.painters {shapes.destroy(&p)}
	if scenario != "" {os.exit(script_finish(&a, res))}
	fmt.printfln("closed: %v", res.reason)
	os.exit(0 if window.result_ok(res) else 1)
}
