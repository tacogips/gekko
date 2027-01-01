#+test
package state

import "core:testing"

@(test)
look_rules :: proc(t: ^testing.T) {
	cases := [?]struct { row: Flat, look: Look, height: f64 }{
		{{kind = .Separator}, .Separator, 12},
		{{enabled = true, title = "Reset: now"}, .Command, 28},
		{{title = "Reset: 3h"}, .Detail, 18},
		{{title = "Refreshing…"}, .Detail, 18},
		{{title = "AI usage"}, .Header, 21},
		{{title = "Daily"}, .Header, 21},
		{{title = "Daily 42%"}, .Value, 21},
		{{title = "Weekly value"}, .Value, 21},
		{{title = "Usage", images = {one = {width = 3}}}, .Value, 21},
	}
	for c in cases {
		look := look_of(c.row)
		testing.expect_value(t, look, c.look)
		testing.expect_value(t, look_height(look), c.height)
	}
	p: Plan
	testing.expect_value(t, panel_height(&p), 40)
	p.n, p.rows[0] = 1, Flat{enabled = true}
	testing.expect_value(t, panel_height(&p), 48)
}

// lifetime: test caller owns registry and the spec's row data through commit.
publish_popover :: proc(t: ^testing.T, r: ^Registry, spec: Spec) -> Token {
	c: Candidate
	testing.expect_value(t, prepare_attach(r, spec, &c), Result.Ok)
	h, ok := commit(r, &c)
	testing.expect(t, ok)
	return {h.slot, h.lifetime, r.slots[h.slot].revision}
}

@(test)
click_table :: proc(t: ^testing.T) {
	rows := [?]Row{{id = 5, title = "Open", enabled = true}}
	sections := [?]Section{{rows[:]}}
	cases := [?]struct {
		popover, primary, open, secondary, receiver_ok: bool,
		want: Click,
		still_open: bool,
	}{
		{false, false, false, false, true, .Ignored, false},
		{false, true, false, true, true, .Menu, false},
		{false, true, false, false, true, .Primary, false},
		{true, false, false, false, true, .Opened, true},
		{true, false, true, true, true, .Closed, false},
		{true, false, true, true, false, .Ignored, true},
		{true, true, false, true, true, .Opened, true},
		{true, true, true, false, true, .Primary, false},
	}
	for c in cases {
		r: Registry
		tok := publish_popover(t, &r, Spec{sections = sections[:], popover = c.popover, primary_action_id = 5 if c.primary else 0})
		if c.open {
			got, _ := click(&r, tok, true, true)
			testing.expect_value(t, got, Click.Opened)
		}
		got, sent := click(&r, tok, c.receiver_ok, c.secondary)
		testing.expect_value(t, got, c.want)
		testing.expect_value(t, r.slots[tok.slot].open, c.still_open)
		if c.want == .Primary {
			testing.expect_value(t, sent, Send_Outcome.Accepted)
			ev, result := poll(&r, {tok.slot, tok.lifetime})
			testing.expect_value(t, result, Result.Ok)
			testing.expect_value(t, ev.id, 5)
		}
	}
}

@(test)
press_full_queue_closes :: proc(t: ^testing.T) {
	rows := [?]Row{
		{id = 1, title = "Refresh", enabled = true, keep_open = true},
		{id = 2, title = "Quit", enabled = true},
	}
	sections := [?]Section{{rows[:]}}
	r: Registry
	tok := publish_popover(t, &r, Spec{sections = sections[:], popover = true})
	out, closed := press(&r, tok, false, -1)
	testing.expect_value(t, out, Send_Outcome.Stale)
	testing.expect(t, !closed && r.slots[tok.slot].count == 0)
	_, _ = click(&r, tok, true, false)
	for _ in 0 ..< 32 {
		out, closed = press(&r, tok, true, 0)
		testing.expect(t, out == .Accepted && !closed)
	}
	out, closed = press(&r, tok, true, 0)
	testing.expect(t, out == .Full && !closed && r.slots[tok.slot].open)
	out, closed = press(&r, tok, true, 1)
	testing.expect(t, out == .Full && closed && !r.slots[tok.slot].open)
	testing.expect(t, r.slots[tok.slot].count == 32 && r.slots[tok.slot].overflow)
}

@(test)
primary_rules :: proc(t: ^testing.T) {
	rows := [?]Row{{id = 7, title = "Disabled"}}
	sections := [?]Section{{rows[:]}}
	r: Registry
	unknown := publish_popover(t, &r, Spec{popover = true, primary_action_id = 8, sections = sections[:]})
	testing.expect_value(t, r.slots[unknown.slot].primary, 0)
	got, out := click(&r, unknown, true, false)
	testing.expect_value(t, got, Click.Opened)
	disabled := publish_popover(t, &r, Spec{popover = true, primary_action_id = 7, sections = sections[:]})
	_, _ = click(&r, disabled, true, true)
	got, out = click(&r, disabled, true, false)
	testing.expect(t, got == .Primary && out == .Disabled)
	testing.expect(t, !r.slots[disabled.slot].open && r.slots[disabled.slot].count == 0)
	empty := publish_popover(t, &r, Spec{popover = true, primary_action_id = 7})
	got, _ = click(&r, empty, true, true)
	testing.expect_value(t, got, Click.Ignored)
	testing.expect(t, !r.slots[empty.slot].popover && r.slots[empty.slot].primary == 0)
}

@(test)
secondary_click_rules :: proc(t: ^testing.T) {
	testing.expect(t, !secondary_click(2, 0))
	testing.expect(t, secondary_click(3, 0))
	testing.expect(t, secondary_click(4, 0))
	testing.expect(t, secondary_click(2, 1<<18))
	testing.expect(t, !secondary_click(2, 1<<19 | 1<<17))
}

@(test)
place_on_displays :: proc(t: ^testing.T) {
	cases := [?]struct {button, visible: Rect, height, x, y: f64}{
		{{1300, 876, 22, 20}, {0, 70, 1440, 805}, 200, 1150, 672},
		{{-1279, 876, 22, 20}, {-1280, 100, 1280, 775}, 200, -1274, 672},
		{{600, -24, 22, 20}, {0, -1080, 1920, 1055}, 200, 600, -228},
		{{1300, 876, 22, 20}, {0, 70, 1440, 805}, 1200, 1150, 76},
		{{1300, 876, 22, 20}, {}, 200, 1300, 672},
	}
	for c in cases {
		x, y := place(c.button, c.visible, c.height)
		testing.expect_value(t, x, c.x)
		testing.expect_value(t, y, c.y)
	}
}
