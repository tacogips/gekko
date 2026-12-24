package main

// A headless nested menu through the public API: press to open, a key to open
// the submenu, a click to choose. The content must see neither release.

import "core:fmt"
import "core:os"
import popup ".."

CONTENT_FOCUS :: popup.Focus(7)
MENU :: popup.ID(1)
SUBMENU :: popup.ID(2)
SPEC :: popup.List_Spec{row_height = 28, pad = 6, wrap = true}
KEY_RIGHT :: u16(124)
POLICY :: popup.Policy{dismiss = true, needs_paint = true}

Host :: struct {
	popups:         popup.Owner,
	focus:          popup.Focus,
	list:           popup.List,
	content_downs:  int,
	content_ups:    int,
}

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("CONSUMER failed:", what)
		os.exit(1)
	}
}

pointer :: proc(h: ^Host, kind: popup.Pointer_Kind, x, y: f64, part: popup.Part = 0) -> popup.Reply {
	r := popup.pointer(&h.popups, {kind = kind, x = x, y = y, part = part})
	if r.closed.restore {h.focus = r.closed.focus}
	if !r.consumed {
		if kind == .Down {h.content_downs += 1}
		if kind == .Up {h.content_ups += 1}
	}
	return r
}

open_menu :: proc(h: ^Host, id: popup.ID, anchor: popup.Rect, side: popup.Side, parent: popup.Token,
                  press, key: bool) -> (popup.Token, popup.Rect) {
	want := [2]f64{200, popup.list_height(SPEC, 3)}
	placed, ok := popup.place(anchor, want, {0, 0, 800, 600}, {side = side, gap = 4, inset = 8, scale = 2})
	check(ok, "place")
	token, err := popup.open(&h.popups, {
		id = id, rect = placed.rect, policy = POLICY, focus = h.focus, parent = parent,
		claim_press = press, claim_key = key, key_code = KEY_RIGHT,
	})
	check(err == .None, "open")
	h.focus = popup.Focus(100 + token.serial)
	check(popup.mark_painted(&h.popups, token), "paint")
	return token, placed.rect
}

main :: proc() {
	h := Host{focus = CONTENT_FOCUS}
	trigger := popup.Rect{40, 40, 80, 24}

	// The press on the trigger reaches the content, which opens the menu.
	pointer(&h, .Down, 50, 50)
	menu, box := open_menu(&h, MENU, trigger, .Below, {}, true, false)
	check(pointer(&h, .Up, 50, 50).consumed, "trigger release leaked")

	// The submenu opens from the keyboard.
	popup.list_reset(&h.list, 3)
	r := popup.key(&h.popups, {code = KEY_RIGHT, key = .Right})
	check(r.consumed && r.target == menu && r.key == .Right, "right key")
	row, _, row_ok := popup.list_row(h.list, SPEC, box, h.list.cursor)
	check(row_ok, "row")
	sub, sub_box := open_menu(&h, SUBMENU, row, .Right, menu, false, true)
	check(popup.key(&h.popups, {code = KEY_RIGHT, key = .Right, repeat = true}).consumed, "held key repeat leaked")
	check(popup.key(&h.popups, {code = KEY_RIGHT, up = true}).consumed, "held key release leaked")

	// A click on the second row of the submenu chooses it and closes both.
	popup.list_reset(&h.list, 3)
	x, y := sub_box.x + 10, sub_box.y + SPEC.pad + SPEC.row_height + 2
	check(popup.hit(&h.popups, x, y) == sub, "hit")
	part := popup.list_part(h.list, SPEC, sub_box, nil, x, y)
	check(part == 2, "part")
	check(pointer(&h, .Down, x, y, part).consumed, "row press leaked")
	r = popup.pointer(&h.popups, {kind = .Up, x = x, y = y, part = part})
	check(r.consumed && r.chosen == sub && r.part == 2 && r.closed.count == 2, "choice")
	if r.closed.restore {h.focus = r.closed.focus}

	depth := 0
	for t in ([2]popup.Token{menu, sub}) {
		if popup.live(&h.popups, t) {depth += 1}
	}
	check(h.content_downs == 1 && h.content_ups == 0, "content saw input")
	check(depth == 0 && popup.top(&h.popups) == {} && h.focus == CONTENT_FOCUS, "final state")
	fmt.printfln("CONSUMER ok=1 depth=%d focus=%d", depth, u64(h.focus))
}
