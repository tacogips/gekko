package main

// External consumer of the status_item facade. Command meanings, labels and the stop
// policy live here, not in the library. Interactive mode runs a resident accessory
// loop until "Quit" is chosen; `--smoke` runs a finite scripted path through the same
// handlers using only public calls. The interactive loop is built by checks but never
// launched by them.

import "core:fmt"
import "core:mem"
import "core:os"
import si "../"

CMD_TOGGLE :: 1
CMD_ICON :: 2
CMD_TITLE :: 3
CMD_DISABLED :: 4
CMD_QUIT :: 9

ICON_SIZE :: 16

App :: struct {
	h:          si.Handle,
	checked:    bool,
	show_icon:  bool,
	show_title: bool,
	quit:       bool,
	updates:    int,
	last:       si.Result,
	sec_a:      [3]si.Row,
	sec_b:      [1]si.Row,
	secs:       [2]si.Section,
	px:         [ICON_SIZE * ICON_SIZE * 4]u8,
}

// Fills the caller-owned storage and returns a spec that borrows it until the call returns.
build_spec :: proc(a: ^App) -> si.Spec {
	a.sec_a = {
		{kind = .Action, id = CMD_TOGGLE, title = "Checked", enabled = true, checked = a.checked},
		{kind = .Action, id = CMD_ICON, title = "Toggle icon", enabled = true},
		{kind = .Action, id = CMD_TITLE, title = "Toggle title", enabled = true},
	}
	a.sec_b = {{kind = .Action, id = CMD_QUIT, title = "Quit", enabled = true}}
	a.secs = {{a.sec_a[:]}, {a.sec_b[:]}}
	spec := si.Spec{tooltip = "Gekko status item example", sections = a.secs[:]}
	if a.show_title {
		spec.title = "Gekko"
	}
	if a.show_icon {
		for y in 0 ..< ICON_SIZE {
			for x in 0 ..< ICON_SIZE {
				i := (y * ICON_SIZE + x) * 4
				a.px[i + 0] = u8(x * 255 / (ICON_SIZE - 1))
				a.px[i + 1] = u8(y * 255 / (ICON_SIZE - 1))
				a.px[i + 2] = 128
				a.px[i + 3] = 200 // translucent
			}
		}
		spec.icon = si.Icon{ICON_SIZE, ICON_SIZE, 2, a.px[:], true}
	}
	return spec
}

apply :: proc(a: ^App) -> si.Result {
	res := si.update(a.h, build_spec(a))
	a.last = res
	if res == .Ok {
		a.updates += 1
	}
	return res
}

// The same handler serves the loop and the smoke path.
on_event :: proc(ev: si.Event, user: rawptr) {
	a := (^App)(user)
	switch ev.id {
	case CMD_TOGGLE:
		a.checked = !a.checked
		_ = apply(a)
	case CMD_ICON:
		a.show_icon = !a.show_icon
		_ = apply(a)
	case CMD_TITLE:
		a.show_title = !a.show_title
		_ = apply(a)
	case CMD_QUIT:
		a.quit = true
	}
}

drain :: proc(a: ^App) {
	for _ in 0 ..< 64 {
		if si.dispatch_one(a.h, on_event, a) != .Ok {
			return
		}
	}
}

run_loop :: proc() -> int {
	if res := si.begin_accessory(); res != .Ok {
		fmt.eprintln("begin_accessory:", res)
		return 1
	}
	a := new(App)
	defer free(a)
	a.show_icon, a.show_title = true, true
	h, res := si.attach(build_spec(a))
	if res != .Ok {
		fmt.eprintln("attach:", res)
		return 1
	}
	a.h = h
	defer _ = si.detach(a.h)
	for !a.quit {
		if _, r := si.pump_once(100); r != .Ok {
			fmt.eprintln("pump_once:", r)
			return 1
		}
		drain(a)
		if over, _ := si.take_overflow(a.h); over {
			fmt.eprintln("events were dropped")
		}
	}
	return 0
}

// Caller-owned storage of the media smoke spec: a 4x2 strip (8x4 at 2x), two actions,
// the first disabled with a 2x2 image pair (4x4 at 2x), and a long multibyte tooltip.
Media_App :: struct {
	rows: [2]si.Row,
	secs: [1]si.Section,
	s1:   [4 * 2 * 4]u8,
	s2:   [8 * 4 * 4]u8,
	r1:   [2 * 2 * 4]u8,
	r2:   [4 * 4 * 4]u8,
	tip:  []u8,
}

media_spec :: proc(m: ^Media_App, template: bool, strip: bool) -> si.Spec {
	for i in 0 ..< len(m.s1) {
		m.s1[i] = u8(i * 7)
	}
	for i in 0 ..< len(m.s2) {
		m.s2[i] = u8(255 - i)
	}
	for i in 0 ..< len(m.r1) {
		m.r1[i] = u8(i * 13 + 1)
	}
	for i in 0 ..< len(m.r2) {
		m.r2[i] = u8(i * 3 + 2)
	}
	m.rows = {
		{
			kind = .Action,
			id = 1,
			title = "Warning",
			images = si.Image_Pair{one = si.Icon{2, 2, 1, m.r1[:], template}, two = si.Icon{4, 4, 2, m.r2[:], template}},
		},
		{kind = .Action, id = 2, title = "Plain", enabled = true},
	}
	m.secs = {{m.rows[:]}}
	spec := si.Spec{tooltip = string(m.tip), sections = m.secs[:]}
	if strip {
		spec.images = si.Image_Pair{one = si.Icon{4, 2, 1, m.s1[:], template}, two = si.Icon{8, 4, 2, m.s2[:], template}}
	}
	return spec
}

// Public-API media path: both destinations, a 15,950-byte tooltip, a rejected update that
// leaves the item working, a successful clear and detach. Returns steps and failures.
media_smoke :: proc() -> (steps: int, fail: int) {
	check :: proc(n_steps, n_fail: ^int, ok: bool, what: string) {
		n_steps^ += 1
		if !ok {
			n_fail^ += 1
			fmt.eprintln("MEDIA_SMOKE check failed:", what)
		}
	}
	m := new(Media_App)
	defer free(m)
	m.tip = make([]u8, 15950)
	defer delete(m.tip)
	for i := 0; i < len(m.tip); i += 2 {
		m.tip[i], m.tip[i + 1] = 0xC3, 0xA9
	}
	h, res := si.attach(media_spec(m, true, true))
	check(&steps, &fail, res == .Ok && h.lifetime != 0, "attach with strip pair and row images")
	// A second source, then an unpaired member: both rejected, nothing changes.
	both := media_spec(m, true, true)
	both.icon = si.Icon{4, 2, 2, m.s1[:], false}
	check(&steps, &fail, si.update(h, both) == .Bad_Input, "legacy and pair together")
	partial := media_spec(m, true, true)
	partial.images.two = si.Icon{}
	check(&steps, &fail, si.update(h, partial) == .Bad_Input, "pair with a missing sibling")
	check(&steps, &fail, si.update(h, media_spec(m, false, true)) == .Ok, "update with the other template flag")
	check(&steps, &fail, si.update(h, media_spec(m, false, false)) == .Ok, "update with row images only")
	check(&steps, &fail, si.update(h, si.Spec{}) == .Ok, "successful clear")
	check(&steps, &fail, si.detach(h) == .Ok, "detach")
	check(&steps, &fail, si.detach(h) == .Invalid_Handle, "repeated detach")
	return
}

// Finite scripted path: every public entry point, success and rejection.
smoke :: proc() -> int {
	steps := 0
	fail := 0
	check :: proc(n_steps, n_fail: ^int, ok: bool, what: string) {
		n_steps^ += 1
		if !ok {
			n_fail^ += 1
			fmt.eprintln("SMOKE check failed:", what)
		}
	}
	check(&steps, &fail, si.begin_accessory() == .Ok, "begin_accessory")
	check(&steps, &fail, si.begin_accessory() == .Existing_App, "second begin_accessory")
	a := new(App)
	defer free(a)
	a.show_icon, a.show_title = true, true
	h, res := si.attach(build_spec(a))
	check(&steps, &fail, res == .Ok && h.lifetime != 0, "attach")
	a.h = h
	for ms in ([?]int{0, 1, 5}) {
		_, r := si.pump_once(ms)
		check(&steps, &fail, r == .Ok, "pump_once")
	}
	_, r := si.pump_once(1001)
	check(&steps, &fail, r == .Bad_Input, "pump_once timeout")
	_, r = si.poll(h)
	check(&steps, &fail, r == .Empty, "poll empty")
	over, r2 := si.take_overflow(h)
	check(&steps, &fail, r2 == .Ok && !over, "take_overflow")
	check(&steps, &fail, si.dispatch_one(h, on_event, a) == .Empty, "dispatch empty")
	check(&steps, &fail, si.dispatch_one(h, nil, a) == .Bad_Input, "dispatch nil callback")
	// The handlers that real menu events reach, driven with historical values.
	for id in ([?]u64{CMD_TOGGLE, CMD_ICON, CMD_TITLE, CMD_ICON, CMD_TITLE, CMD_ICON, CMD_TITLE, 99}) {
		before := a.updates
		on_event(si.Event{h, 0, id}, a)
		if id != 99 {
			check(&steps, &fail, a.updates == before + 1 && a.last == .Ok, "handler update")
		} else {
			check(&steps, &fail, a.updates == before, "unknown command ignored")
		}
	}
	// Image and title are now both clear: a blank item is allowed.
	check(&steps, &fail, !a.show_icon && !a.show_title, "cleared both")
	// A rejected replacement reports Bad_Input and the item keeps working.
	bad := build_spec(a)
	a.sec_b[0].id = CMD_TOGGLE
	check(&steps, &fail, si.update(h, bad) == si.Result.Bad_Input, "duplicate id rejected")
	check(&steps, &fail, apply(a) == .Ok, "update after rejection")
	check(&steps, &fail, si.update(si.Handle{}, si.Spec{}) == .Invalid_Handle, "zero handle")
	on_event(si.Event{h, 0, CMD_QUIT}, a)
	check(&steps, &fail, a.quit, "quit command")
	check(&steps, &fail, si.detach(h) == .Ok, "detach")
	check(&steps, &fail, si.detach(h) == .Invalid_Handle, "repeated detach")
	_, r = si.poll(h)
	check(&steps, &fail, r == .Invalid_Handle, "poll after detach")
	media_steps, media_fail := media_smoke()
	steps += media_steps
	fail += media_fail
	fmt.printfln("MEDIA_SMOKE ok=%d steps=%d failures=%d", 1 if media_fail == 0 else 0, media_steps, media_fail)
	fmt.printfln("SMOKE ok=%d steps=%d failures=%d updates=%d", 1 if fail == 0 else 0, steps, fail, a.updates)
	return 0 if fail == 0 else 1
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	code: int
	if len(os.args) > 1 && os.args[1] == "--smoke" {
		code = smoke()
	} else if len(os.args) > 1 {
		fmt.eprintfln("usage: %s [--smoke]", os.args[0])
		code = 2
	} else {
		code = run_loop()
	}

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
