#+test
package gekko_popup

// Expectations follow the tables in docs/migration/gekko-popup.md section 5.3.

import "core:math"
import "core:math/rand"
import "core:testing"

@(private = "file")
BOX :: Rect{0, 0, 10, 10}
@(private = "file")
SECOND :: Rect{20, 0, 10, 10}

@(private = "file")
must_open :: proc(t: ^testing.T, o: ^Owner, rect: Rect = BOX, policy: Policy = {}, focus: Focus = 1, loc := #caller_location) -> Token {
	tok, err := open(o, {id = 1, rect = rect, policy = policy, focus = focus, parent = top(o)})
	testing.expectf(t, err == .None, "open failed: %v", err, loc = loc)
	return tok
}

@(private = "file")
down :: proc(o: ^Owner, x, y: f64, part: Part = 0) -> Reply {return pointer(o, {.Down, x, y, part})}
@(private = "file")
drag :: proc(o: ^Owner, x, y: f64, part: Part = 0) -> Reply {return pointer(o, {.Drag, x, y, part})}
@(private = "file")
release :: proc(o: ^Owner, x, y: f64, part: Part = 0) -> Reply {return pointer(o, {.Up, x, y, part})}

@(test)
trigger_release_never_leaks :: proc(t: ^testing.T) {
	o: Owner
	r := down(&o, 50, 50)
	testing.expect(t, !r.consumed)
	before := o
	_, err := open(&o, {id = 1, rect = BOX, focus = 1})
	testing.expect_value(t, err, Open_Error.Press_Held)
	testing.expect(t, o == before)
	_, err = open(&o, {id = 1, rect = BOX, focus = 1, claim_press = true})
	testing.expect_value(t, err, Open_Error.None)
	d := drag(&o, 1, 1)
	testing.expect(t, d.consumed)
	testing.expect(t, release(&o, 50, 50).consumed)
}

@(test)
outside_press_follows_policy :: proc(t: ^testing.T) {
	for policy in ([2]Outside{.Consume, .Pass}) {
		o: Owner
		must_open(t, &o, policy = {outside = policy})
		r := down(&o, 50, 50)
		testing.expect(t, r.closed.count == 1 && r.closed.reason == .Outside && r.closed.restore && o.depth == 0)
		testing.expect_value(t, r.consumed, policy == .Consume)
		testing.expect_value(t, drag(&o, 60, 60).consumed, policy == .Consume)
		testing.expect_value(t, release(&o, 60, 60).consumed, policy == .Consume)
	}
	{
		o: Owner
		p := must_open(t, &o, policy = {outside = .Keep})
		r := down(&o, 50, 50)
		testing.expect(t, r.consumed && r.blocked && r.target == p && o.depth == 1 && r.closed.count == 0)
		testing.expect(t, drag(&o, 60, 60).consumed && release(&o, 60, 60).consumed)
		testing.expect(t, live(&o, p))
	}
	{ // a passing layer above a consuming one: both close, the press is not passed
		o: Owner
		must_open(t, &o, policy = {outside = .Consume})
		must_open(t, &o, SECOND, {outside = .Pass})
		r := down(&o, 50, 50)
		testing.expect(t, r.consumed && r.closed.count == 2 && o.depth == 0)
		testing.expect(t, release(&o, 50, 50).consumed)
	}
	{ // a passing layer above a kept one: the upper one closes, the lower one blocks
		o: Owner
		kept := must_open(t, &o, policy = {outside = .Keep})
		upper := must_open(t, &o, SECOND, {outside = .Pass})
		r := down(&o, 50, 50)
		testing.expect(t, r.consumed && r.blocked && r.target == kept && r.closed.count == 1 && r.closed.tokens[0] == upper)
		testing.expect(t, o.depth == 1 && release(&o, 50, 50).consumed)
	}
	{ // a press in a lower layer closes the layers above it, then belongs to that layer
		o: Owner
		lower := must_open(t, &o)
		upper := must_open(t, &o, SECOND)
		r := down(&o, 1, 1, 3)
		testing.expect(t, r.consumed && r.inside && r.target == lower && r.part == 3)
		testing.expect(t, r.closed.count == 1 && r.closed.tokens[0] == upper)
		up := release(&o, 1, 1, 3)
		testing.expect(t, up.consumed && up.chosen == lower)
	}
	{ // the lower-layer walk also stops at Keep; then no layer receives the press
		o: Owner
		lower := must_open(t, &o)
		upper := must_open(t, &o, SECOND, {outside = .Keep})
		r := down(&o, 1, 1, 3)
		testing.expect(t, r.consumed && r.blocked && !r.inside && r.target == upper && o.depth == 2 && live(&o, lower))
		testing.expect(t, release(&o, 1, 1, 3).chosen == {})
	}
}

@(test)
passive_layer_passes :: proc(t: ^testing.T) {
	passive :: Policy{outside = .Pass_Keep}
	Case :: struct {layers: []Policy, consumed: bool, left: int}
	cases := [?]Case {
		{{passive}, false, 1},
		{{passive, {outside = .Consume}}, true, 1},
		{{passive, {outside = .Pass}}, false, 1},
		{{{outside = .Consume}, passive}, true, 0},
		{{{outside = .Keep}, passive}, true, 2},
	}
	for c, i in cases {
		o: Owner
		first := must_open(t, &o, BOX, c.layers[0])
		if len(c.layers) > 1 {must_open(t, &o, SECOND, c.layers[1])}
		r := down(&o, 50, 50)
		testing.expectf(t, r.consumed == c.consumed && o.depth == c.left, "row %d: consumed=%v depth=%d", i, r.consumed, o.depth)
		testing.expectf(t, drag(&o, 60, 60).consumed == c.consumed, "row %d drag", i)
		testing.expectf(t, release(&o, 60, 60).consumed == c.consumed, "row %d release", i)
		if c.left > 0 {testing.expectf(t, live(&o, first), "row %d closed the bottom layer", i)}
		if i == 4 {testing.expect(t, r.blocked && r.target == first)}
		// A move outside is consumed only when some layer refuses or takes presses.
		testing.expectf(t, pointer(&o, {.Move, 50, 50, 0}).consumed == (i == 4), "row %d move", i)
	}
}

@(test)
passive_child_allows_choice :: proc(t: ^testing.T) {
	for dismiss in ([2]bool{false, true}) {
		o: Owner
		lower := must_open(t, &o, policy = {dismiss = dismiss})
		upper := must_open(t, &o, SECOND, {outside = .Pass_Keep, dismiss = dismiss})
		r := down(&o, 1, 1, 2)
		testing.expect(t, r.consumed && r.target == lower && o.depth == 2)
		r = release(&o, 1, 1, 2)
		testing.expect(t, r.chosen == lower && r.part == 2)
		if dismiss {
			testing.expect(t, r.closed.count == 2 && o.depth == 0)
		} else {
			testing.expect(t, r.closed.count == 0 && o.depth == 2 && live(&o, upper))
		}
	}
	// A child over the parent numbers its rows alike: releasing on the child picks nothing.
	for dismiss in ([2]bool{false, true}) {
		o: Owner
		lower := must_open(t, &o, policy = {dismiss = dismiss})
		upper := must_open(t, &o, Rect{5, 0, 10, 10}, {outside = .Pass_Keep, dismiss = dismiss})
		r := down(&o, 1, 1, 2)
		testing.expect(t, r.target == lower)
		r = release(&o, 7, 1, 2)
		testing.expect(t, r.consumed && r.target == lower)
		testing.expect(t, r.chosen == {} && r.closed.count == 0 && o.depth == 2 && live(&o, upper))
		// Outside the child the parent still wins.
		down(&o, 1, 1, 2)
		testing.expect(t, release(&o, 2, 1, 2).chosen == lower)
	}
}

@(test)
choice_runs_once :: proc(t: ^testing.T) {
	{ // Release activation
		o: Owner
		p := must_open(t, &o, policy = {dismiss = true}, focus = 7)
		r := down(&o, 1, 1, 2)
		testing.expect(t, r.consumed && r.chosen == {} && r.target == p && r.part == 2)
		r = release(&o, 1, 1, 2)
		testing.expect(t, r.chosen == p && r.part == 2 && r.closed.reason == .Chosen && r.closed.focus == 7 && r.closed.restore)
		testing.expect(t, o.depth == 0 && choose(&o, p, 2).chosen == {})
	}
	{ // Press activation: chosen on Down, release still consumed
		o: Owner
		p := must_open(t, &o, policy = {dismiss = true, activate = .Press}, focus = 7)
		r := down(&o, 1, 1, 2)
		testing.expect(t, r.chosen == p && o.depth == 0)
		testing.expect(t, release(&o, 1, 1, 2).consumed)
		o = {}
		p = must_open(t, &o, policy = {activate = .Press})
		testing.expect(t, down(&o, 1, 1, 0).chosen == {} && o.depth == 1)
	}
	{ // release on another part, layer or outside chooses nothing
		o: Owner
		must_open(t, &o)
		upper := must_open(t, &o, SECOND)
		down(&o, 21, 1, 2)
		testing.expect(t, release(&o, 21, 1, 3).chosen == {})
		down(&o, 21, 1, 2)
		testing.expect(t, release(&o, 1, 1, 2).chosen == {})
		down(&o, 21, 1, 2)
		testing.expect(t, release(&o, 50, 50, 2).chosen == {})
		testing.expect(t, live(&o, upper) && o.depth == 2)
	}
	{ // before the first paint, and after set_rect
		o: Owner
		p := must_open(t, &o, policy = {needs_paint = true, dismiss = true})
		r := down(&o, 1, 1, 2)
		testing.expect(t, r.consumed && r.part == 0)
		testing.expect(t, release(&o, 1, 1, 2).chosen == {} && o.depth == 1)
		testing.expect(t, choose(&o, p, 2) == Reply{})
		testing.expect(t, mark_painted(&o, p))
		testing.expect(t, set_rect(&o, p, {0, 0, 11, 10}))
		down(&o, 1, 1, 2)
		testing.expect(t, release(&o, 1, 1, 2).chosen == {})
		mark_painted(&o, p)
		down(&o, 1, 1, 2)
		testing.expect(t, set_rect(&o, p, {0, 0, 12, 10}))
		testing.expect(t, release(&o, 1, 1, 2).chosen == {} && o.depth == 1)
		mark_painted(&o, p)
		testing.expect(t, set_rect(&o, p, {0, 0, 12, 10}))
		testing.expect(t, choose(&o, p, 2).chosen == p, "an unchanged rect keeps the paint")
	}
	{ // a press-activated layer also waits for the paint
		o: Owner
		p := must_open(t, &o, policy = {needs_paint = true, dismiss = true, activate = .Press})
		testing.expect(t, down(&o, 1, 1, 2).chosen == {} && o.depth == 1)
		release(&o, 1, 1, 2)
		mark_painted(&o, p)
		testing.expect(t, down(&o, 1, 1, 2).chosen == p)
	}
	{ // nested dismissing menu closes both layers and returns the first saved focus
		o: Owner
		must_open(t, &o, policy = {dismiss = true}, focus = 7)
		sub := must_open(t, &o, SECOND, {dismiss = true}, focus = 8)
		down(&o, 21, 1, 2)
		r := release(&o, 21, 1, 2)
		testing.expect(t, r.chosen == sub && r.closed.count == 2 && r.closed.tokens[0] == sub && r.closed.focus == 7 && o.depth == 0)
	}
	{ // a dismissing layer above a layer without dismiss closes alone
		o: Owner
		base := must_open(t, &o, focus = 7)
		sub := must_open(t, &o, SECOND, {dismiss = true}, focus = 8)
		r := choose(&o, sub, 1)
		testing.expect(t, r.consumed && r.chosen == sub && r.closed.count == 1 && r.closed.focus == 8 && live(&o, base))
		testing.expect(t, choose(&o, sub, 1) == Reply{})
		testing.expect(t, choose(&o, base, 0) == Reply{})
	}
	{ // a layer closed while it holds the press keeps the release out of the content
		o: Owner
		p := must_open(t, &o)
		down(&o, 1, 1, 2)
		close(&o, p)
		testing.expect(t, drag(&o, 1, 1).consumed && release(&o, 1, 1, 2).consumed)
		testing.expect(t, !down(&o, 1, 1).consumed)
	}
}

@(test)
keys_keep_their_owner :: proc(t: ^testing.T) {
	{ // held Escape after closing
		o: Owner
		must_open(t, &o)
		r := key(&o, {code = 53, key = .Escape})
		testing.expect(t, r.consumed && r.closed.reason == .Escape && o.depth == 0)
		testing.expect(t, key(&o, {code = 53, key = .Escape, repeat = true}).consumed)
		testing.expect(t, key(&o, {code = 53, key = .Escape, up = true}).consumed)
		testing.expect(t, !key(&o, {code = 53, key = .Escape}).consumed)
	}
	{ // D opens a menu: its repeat and release stay out
		o: Owner
		testing.expect(t, !key(&o, {code = 2}).consumed)
		_, err := open(&o, {id = 2, rect = BOX, focus = 1, claim_key = true, key_code = 2})
		testing.expect_value(t, err, Open_Error.None)
		r := key(&o, {code = 2, repeat = true})
		testing.expect(t, r.consumed && r.target == {} && o.depth == 1)
		close(&o, top(&o))
		testing.expect(t, key(&o, {code = 2, repeat = true}).consumed, "still held after closing")
		testing.expect(t, key(&o, {code = 2, up = true}).consumed)
	}
	{ // a content key held while a popup opens keeps its release, not its repeat
		o: Owner
		testing.expect(t, !key(&o, {code = 3}).consumed)
		testing.expect(t, !key(&o, {code = 3, repeat = true}).consumed)
		must_open(t, &o)
		r := key(&o, {code = 3, repeat = true})
		testing.expect(t, r.consumed && r.target == {})
		testing.expect(t, !key(&o, {code = 3, up = true}).consumed)
	}
	{ // an arrow repeat reaches the same popup but not its replacement
		o: Owner
		p := must_open(t, &o)
		r := key(&o, {code = 125, key = .Down})
		testing.expect(t, r.consumed && r.target == p && r.key == .Down && !r.repeat)
		r = key(&o, {code = 125, key = .Down, repeat = true})
		testing.expect(t, r.consumed && r.target == p && r.key == .Down && r.repeat)
		_, _, err := replace(&o, p, {id = 3, rect = BOX})
		testing.expect_value(t, err, Open_Error.None)
		r = key(&o, {code = 125, key = .Down, repeat = true})
		testing.expect(t, r.consumed && r.target == {})
		testing.expect(t, key(&o, {code = 125, key = .Down, up = true}).consumed)
	}
	{ // codes above 255: consumed while open, the release passes afterwards
		o: Owner
		must_open(t, &o)
		testing.expect(t, key(&o, {code = 300}).consumed)
		testing.expect(t, key(&o, {code = 300, repeat = true}).consumed)
		testing.expect(t, !key(&o, {code = 300, up = true}).consumed)
	}
	{ // a fresh press the content took clears a stale held bit (no release under Command)
		o: Owner
		must_open(t, &o)
		key(&o, {code = 5, key = .Down})
		close(&o, top(&o))
		testing.expect(t, !key(&o, {code = 5}).consumed)
		testing.expect(t, !key(&o, {code = 5, up = true}).consumed)
	}
	{ // after the release, a stray repeat does not follow the old press into the content
		o: Owner
		must_open(t, &o, policy = {other = .Pass})
		testing.expect(t, !key(&o, {code = 6}).consumed)
		testing.expect(t, !key(&o, {code = 6, up = true}).consumed)
		testing.expect(t, key(&o, {code = 6, repeat = true}).consumed)
	}
}

@(test)
escape_chord_other_and_text :: proc(t: ^testing.T) {
	{ // Escape policy
		o: Owner
		p := must_open(t, &o, policy = {escape = .Report})
		r := key(&o, {code = 53, key = .Escape})
		testing.expect(t, r.consumed && r.target == p && r.key == .Escape && o.depth == 1)
		testing.expect(t, key(&o, {code = 53, key = .Escape, repeat = true}).target == {})
		o = {}
		must_open(t, &o)
		upper := must_open(t, &o, SECOND)
		r = key(&o, {code = 53, key = .Escape})
		testing.expect(t, r.consumed && r.closed.count == 1 && r.closed.tokens[0] == upper && o.depth == 1)
	}
	{ // every Chord value
		o: Owner
		p := must_open(t, &o, policy = {chord = .Consume})
		r := key(&o, {code = 13, chord = true})
		testing.expect(t, r.consumed && r.blocked && r.target == p && o.depth == 1)
		testing.expect(t, key(&o, {code = 13, chord = true, repeat = true}).target == {})
		o = {}
		must_open(t, &o, policy = {chord = .Close_Pass})
		r = key(&o, {code = 13, chord = true})
		testing.expect(t, !r.consumed && o.depth == 0 && r.closed.reason == .Chord)
		testing.expect(t, !key(&o, {code = 13, up = true}).consumed)
		o = {}
		must_open(t, &o, policy = {chord = .Pass})
		r = key(&o, {code = 13, chord = true})
		testing.expect(t, !r.consumed && o.depth == 1 && r.closed.count == 0)
		o = {}
		base := must_open(t, &o, policy = {chord = .Consume})
		must_open(t, &o, SECOND, {chord = .Close_Pass})
		r = key(&o, {code = 13, chord = true})
		testing.expect(t, r.consumed && r.blocked && r.target == base && r.closed.count == 1)
		o = {}
		p = must_open(t, &o)
		r = key(&o, {code = 9, chord = true, owned = true})
		testing.expect(t, r.consumed && !r.blocked && r.target == p)
	}
	{ // every Other value, and owned keys
		o: Owner
		p := must_open(t, &o, policy = {other = .Consume})
		testing.expect(t, key(&o, {code = 1}).target == p)
		o = {}
		p = must_open(t, &o, policy = {other = .Pass})
		r := key(&o, {code = 1})
		testing.expect(t, !r.consumed && r.target == {})
		r = key(&o, {code = 1, owned = true})
		testing.expect(t, r.consumed && r.target == p)
		r = key(&o, {code = 125, key = .Down})
		testing.expect(t, r.consumed && r.target == p)
	}
	{ // composing: delivered, nothing closes
		o: Owner
		p := must_open(t, &o, policy = {chord = .Close_Pass, needs_paint = true})
		for e in ([3]Key_Event{{code = 53, key = .Escape, composing = true}, {code = 13, chord = true, composing = true},
			{code = 36, key = .Enter, composing = true}}) {
			r := key(&o, e)
			testing.expect(t, r.consumed && r.target == p && o.depth == 1)
		}
	}
	{ // Return before the first paint is swallowed
		o: Owner
		p := must_open(t, &o, policy = {needs_paint = true})
		r := key(&o, {code = 36, key = .Enter})
		testing.expect(t, r.consumed && r.target == {})
		testing.expect(t, key(&o, {code = 125, key = .Down}).target == p)
		mark_painted(&o, p)
		testing.expect(t, key(&o, {code = 36, key = .Enter}).target == p)
	}
	for text in ([2]bool{false, true}) {
		o: Owner
		p := must_open(t, &o, policy = {text = text})
		testing.expect(t, key(&o, {code = 36, key = .Enter}).target == p)
		r := key(&o, {code = 36, key = .Enter, repeat = true})
		testing.expect(t, r.consumed)
		testing.expect_value(t, r.target == p && r.repeat, text)
	}
}

@(test)
wheel_and_hover :: proc(t: ^testing.T) {
	{
		o: Owner
		p := must_open(t, &o, policy = {wheel = .Trap})
		r := wheel(&o, 1, 1)
		testing.expect(t, r.consumed && r.inside && r.target == p && !r.blocked)
		r = wheel(&o, 50, 50)
		testing.expect(t, r.consumed && !r.inside && r.target == p && o.depth == 1)
		o = {}
		must_open(t, &o, policy = {wheel = .Close_Pass})
		r = wheel(&o, 50, 50)
		testing.expect(t, !r.consumed && r.closed.reason == .Wheel && o.depth == 0)
		o = {}
		must_open(t, &o, policy = {wheel = .Pass})
		r = wheel(&o, 50, 50)
		testing.expect(t, !r.consumed && r.closed.count == 0 && o.depth == 1)
		o = {}
		base := must_open(t, &o, policy = {wheel = .Trap})
		must_open(t, &o, SECOND, {wheel = .Close_Pass})
		r = wheel(&o, 50, 50)
		testing.expect(t, r.consumed && r.target == base && r.closed.count == 1)
		o = {}
		testing.expect(t, !wheel(&o, 1, 1).consumed)
	}
	{ // hover
		o: Owner
		p := must_open(t, &o, policy = {outside = .Pass})
		r := pointer(&o, {.Move, 1, 1, 2})
		testing.expect(t, r.consumed && r.target == p && r.part == 2 && r.inside)
		testing.expect(t, !pointer(&o, {.Move, 50, 50, 0}).consumed)
		must_open(t, &o, SECOND, {outside = .Consume})
		testing.expect(t, pointer(&o, {.Move, 50, 50, 0}).consumed)
		for kind in ([2]Pointer_Kind{.Enter, .Leave}) {
			before := o
			r = pointer(&o, {kind, 50, 50, 0})
			testing.expect(t, !r.consumed && o == before)
		}
		testing.expect(t, hit(&o, 1, 1) == p && hit(&o, 50, 50) == {})
		o = {}
		testing.expect(t, !pointer(&o, {.Move, 1, 1, 0}).consumed)
		testing.expect(t, !release(&o, 1, 1).consumed, "nothing open, no press")
		must_open(t, &o)
		testing.expect(t, release(&o, 1, 1).consumed, "no press while something is open")
		down(&o, 1, 1)
		pointer(&o, {.Move, 1, 1, 0})
		testing.expect(t, release(&o, 1, 1).chosen == {}, "Move means the button is up")
	}
}

@(test)
interrupts_replace_and_end :: proc(t: ^testing.T) {
	reasons := [Interrupt]Reason{.Blur = .Blur, .Hide = .Hide, .Resize = .Resize}
	for why in Interrupt {
		o: Owner
		must_open(t, &o, focus = 7)
		must_open(t, &o, SECOND, focus = 8)
		c := interrupt(&o, why)
		testing.expect(t, c.count == 2 && c.reason == reasons[why] && c.focus == 7 && c.restore && o.depth == 0)
		o = {}
		base := must_open(t, &o)
		must_open(t, &o, SECOND, {stay = {why}})
		c = interrupt(&o, why)
		testing.expect(t, c.count == 0 && o.depth == 2 && live(&o, base), "a staying layer keeps those below it")
		o = {}
		must_open(t, &o, policy = {stay = {why}})
		upper := must_open(t, &o, SECOND, focus = 8)
		c = interrupt(&o, why)
		testing.expect(t, c.count == 1 && c.tokens[0] == upper && o.depth == 1)
		// Blur and Hide drop a press held by the content; Resize does not.
		o = {}
		down(&o, 1, 1)
		interrupt(&o, why)
		testing.expect_value(t, o.press == .Content, why == .Resize)
		// A swallowed release survives an interrupt.
		o = {}
		must_open(t, &o)
		down(&o, 50, 50)
		interrupt(&o, why)
		testing.expect(t, release(&o, 50, 50).consumed)
	}
	{
		o: Owner
		first := must_open(t, &o, focus = 7)
		upper := must_open(t, &o, SECOND, focus = 8)
		n, c, err := replace(&o, first, {id = 9, rect = BOX, focus = 99, parent = upper})
		testing.expect(t, err == .None && c.count == 2 && c.reason == .Replaced && !c.restore && o.depth == 1)
		testing.expect(t, live(&o, n) && !live(&o, first) && !live(&o, upper))
		closed := close(&o, n)
		testing.expect(t, closed.focus == 7 && closed.restore && closed.reason == .Requested)
	}
	{
		o: Owner
		must_open(t, &o, focus = 7)
		must_open(t, &o, SECOND)
		c := end(&o)
		testing.expect(t, c.count == 2 && c.reason == .Ended && !c.restore && o.depth == 0 && o.ended)
		_, err := open(&o, {id = 1, rect = BOX})
		testing.expect_value(t, err, Open_Error.Ended)
		o = {}
		must_open(t, &o)
	}
}

@(test)
refusals_change_nothing :: proc(t: ^testing.T) {
	refuse :: proc(t: ^testing.T, o: ^Owner, p: Opening, want: Open_Error, loc := #caller_location) {
		before := o^
		tok, err := open(o, p)
		testing.expectf(t, err == want && tok == {} && o^ == before, "open: %v, want %v", err, want, loc = loc)
	}
	refuse_replace :: proc(t: ^testing.T, o: ^Owner, at: Token, p: Opening, want: Open_Error, loc := #caller_location) {
		before := o^
		tok, c, err := replace(o, at, p)
		testing.expectf(t, err == want && tok == {} && c == {} && o^ == before, "replace: %v, want %v", err, want, loc = loc)
	}
	o: Owner
	good := Opening{id = 1, rect = BOX}
	bad := good
	bad.id = 0
	refuse(t, &o, bad, .Invalid_Argument)
	for r in ([4]Rect{{math.nan_f64(), 0, 1, 1}, {0, 0, 0, 1}, {0, 0, 1, -1}, {2 * f64(1 << 30), 0, 1, 1}}) {
		bad = good
		bad.rect = r
		refuse(t, &o, bad, .Invalid_Argument)
	}
	unknown := good
	unknown.parent = {1, 5}
	refuse(t, &o, unknown, .Stale)
	down(&o, 1, 1)
	refuse(t, &o, good, .Press_Held)
	release(&o, 1, 1)

	first := must_open(t, &o)
	refuse(t, &o, good, .Occupied)
	unknown.parent = {1, 99}
	refuse(t, &o, unknown, .Stale)
	must_open(t, &o)
	lower := good
	lower.parent = first
	refuse(t, &o, lower, .Occupied)
	refuse_replace(t, &o, {1, 99}, good, .Stale)
	bad = good
	bad.id = 0
	refuse_replace(t, &o, first, bad, .Invalid_Argument)
	must_open(t, &o)
	must_open(t, &o)
	full := good
	full.parent = top(&o)
	refuse(t, &o, full, .Depth)

	o = {}
	o.serial = max(u64)
	refuse(t, &o, good, .Exhausted)
	refuse_replace(t, &o, {1, 1}, good, .Exhausted)

	// Stale tokens change nothing in every procedure that takes one.
	o = {}
	stale := must_open(t, &o)
	close(&o, stale)
	current := must_open(t, &o)
	before := o
	testing.expect(t, close(&o, stale) == Closed{})
	testing.expect(t, !live(&o, stale) && !live(&o, {}))
	testing.expect(t, !set_policy(&o, stale, {outside = .Pass}))
	testing.expect(t, !set_rect(&o, stale, SECOND))
	testing.expect(t, !set_rect(&o, current, {0, 0, 0, 0}))
	testing.expect(t, !mark_painted(&o, stale))
	testing.expect(t, choose(&o, stale, 1) == Reply{})
	refuse_replace(t, &o, stale, good, .Stale)
	stale_parent := good
	stale_parent.parent = stale
	refuse(t, &o, stale_parent, .Stale)
	testing.expect(t, o == before)
	testing.expect(t, set_policy(&o, current, {outside = .Pass}))

	end(&o)
	refuse(t, &o, good, .Ended)
	refuse_replace(t, &o, current, good, .Ended)
}

// What the content believes, kept independently of the owner.
@(private = "file")
Content :: struct {press: bool, keys: [6]bool, popup_press: bool, popup_keys: [6]bool, focus: Focus}

@(test)
random_sessions_keep_every_owner :: proc(t: ^testing.T) {
	rand.reset(777)
	SESSIONS :: 12000
	opened, chose_pointer, chose_key, passed_releases, escapes: int
	for _ in 0 ..< SESSIONS {
		o: Owner
		c := Content{focus = 1}
		apply_closed :: proc(t: ^testing.T, o: ^Owner, c: ^Content, closed: Closed) {
			if closed.count > 0 && closed.restore {c.focus = closed.focus}
			// I6: with everything closed the original focus is back.
			if closed.count > 0 && o.depth == 0 && !o.ended {testing.expect_value(t, c.focus, Focus(1))}
		}
		for _ in 0 ..< 60 {
			x, y := f64(rand.int_max(60)), f64(5)
			switch rand.int_max(12) {
			case 0, 1:
				p := Opening {
					id = ID(1 + rand.int_max(3)),
					rect = {f64(rand.int_max(30)), 0, f64(5 + rand.int_max(20)), 10},
					focus = c.focus,
					parent = top(&o),
					claim_press = c.press && rand.int_max(3) == 0,
				}
				p.policy = {
					outside = rand.choice_enum(Outside), escape = rand.choice_enum(Escape), chord = rand.choice_enum(Chord),
					other = rand.choice_enum(Other), wheel = rand.choice_enum(Wheel), activate = rand.choice_enum(Activate),
					needs_paint = rand.int_max(2) == 0, dismiss = rand.int_max(2) == 0, text = rand.int_max(2) == 0,
				}
				if rand.int_max(2) == 0 {p.policy.stay = {.Blur}}
				before := o
				token: Token
				err: Open_Error
				closed: Closed
				if o.depth > 0 && rand.int_max(4) == 0 {
					token, closed, err = replace(&o, o.layers[rand.int_max(o.depth)].token, p)
					testing.expect(t, !closed.restore)
				} else {
					token, err = open(&o, p)
				}
				if err != .None {
					testing.expect(t, o == before)
					continue
				}
				opened += 1
				c.focus = Focus(100 + token.serial)
				if p.claim_press && c.press {c.press, c.popup_press = false, true}
			case 2, 3:
				was_open := o.depth > 0
				r := pointer(&o, {.Down, x, y, Part(rand.int_max(3))})
				apply_closed(t, &o, &c, r.closed)
				c.press, c.popup_press = !r.consumed, r.consumed
				if r.chosen != {} {chose_pointer += 1}
				// A press reaches the content past an open layer only when every remaining one is passive.
				if was_open && !r.consumed {
					for i in 0 ..< o.depth {testing.expect_value(t, o.layers[i].policy.outside, Outside.Pass_Keep)}
				}
			case 4, 5:
				r := pointer(&o, {.Up, x, y, Part(rand.int_max(3))})
				apply_closed(t, &o, &c, r.closed)
				// I3
				if c.press {
					testing.expect(t, !r.consumed, "content lost its release")
					passed_releases += 1
				}
				if c.popup_press {testing.expect(t, r.consumed, "content received a popup release")}
				c.press, c.popup_press = false, false
				if r.chosen != {} {chose_pointer += 1}
			case 6, 7, 8:
				code := rand.int_max(6)
				e := Key_Event {
					code = u16(code), key = Key(code % 3), up = rand.int_max(3) == 0, repeat = rand.int_max(3) == 0,
					chord = code >= 3, composing = rand.int_max(12) == 0, owned = rand.int_max(8) == 0,
				}
				if e.up {e.repeat = false}
				before := o
				claim := claims_key(&o, e)
				testing.expect(t, o == before, "claims_key changed the owner")
				had := o.depth
				r := key(&o, e)
				testing.expect_value(t, r.consumed, claim)
				apply_closed(t, &o, &c, r.closed)
				// I4
				if e.up {
					if c.keys[code] {testing.expect(t, !r.consumed, "content lost a key release")}
					if c.popup_keys[code] {testing.expect(t, r.consumed, "content received a popup key release")}
					c.keys[code], c.popup_keys[code] = false, false
				} else if e.repeat {
					if !r.consumed {testing.expect(t, c.keys[code] || !c.popup_keys[code] && had == 0, "a repeat reached content without its press")}
				} else {
					c.keys[code], c.popup_keys[code] = !r.consumed, r.consumed
					if e.key == .Escape && !e.chord && had > 0 && !e.composing {
						testing.expect(t, r.consumed && had - o.depth <= 1)
						if had - o.depth == 1 {escapes += 1}
					}
				}
			case 9:
				why := rand.choice_enum(Interrupt)
				closed := interrupt(&o, why)
				apply_closed(t, &o, &c, closed)
				if why != .Resize {c.press = false}
			case 10:
				if o.depth > 0 {mark_painted(&o, top(&o))}
				r := wheel(&o, x, y)
				apply_closed(t, &o, &c, r.closed)
			case 11:
				if o.depth > 0 {
					t_top := top(&o)
					r := choose(&o, t_top, Part(rand.int_max(3)))
					apply_closed(t, &o, &c, r.closed)
					if r.chosen != {} {chose_key += 1}
				}
			}
			testing.expect_value(t, o.press == .Content, c.press)
			testing.expect(t, o.depth >= 0 && o.depth <= MAX_DEPTH)
		}
	}
	testing.expectf(t, opened > 10000 && chose_pointer > 500 && chose_key > 500 && passed_releases > 500 && escapes > 500,
		"opened %d pointer %d key %d passed %d escapes %d", opened, chose_pointer, chose_key, passed_releases, escapes)
}
