#+feature dynamic-literals
#+test
package main

// Every allocation behind an event or an observation is refused in turn: nothing is stranded,
// the row fails, and a release lost on purpose is reported.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import q "../../vendor/raven/quint-odin"
import ime ".."

// Refuses the nth allocation or growth, counting from one.
Refusing :: struct {
	inner:      mem.Allocator,
	nth, calls: int,
}

refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.nth {
			return nil, .Out_Of_Memory
		}
	}
	return r.inner.procedure(r.inner.data, mode, size, alignment, old, old_size, loc)
}

// The event slot, the old and the proposed text, the live and the saved text.
RECORD_ALLOCATIONS :: 5

// A session with a composition open, so that an observation holds a saved state too.
composing :: proc(t: ^testing.T, s: ^Sut) -> bool {
	options := ime.Options{multiline = true}
	if ime.session_init_with_options(&s.session, "a😀b", 1, 5, {}, nil, options) != .None {
		return testing.expect(t, false, "session init")
	}
	s.ready = true
	return testing.expect_value(t, ime.mark_text(&s.session, "に\n本", ime.Range{3, 0}, ime.MISSING), ime.Error.None)
}

@(test)
record_refusals_strand_nothing :: proc(t: ^testing.T) {
	for nth in 0 ..= RECORD_ALLOCATIONS {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		r := Refusing{inner = mem.tracking_allocator(&track), nth = nth}
		s: Sut
		sut_open(&s, {refusing_proc, &r}) // lifetime: r and track outlive s, closed below
		if !composing(t, &s) {
			sut_close(&s)
			return
		}
		view := ime.session_read(&s.session)
		record(&s, "changed", .Mark, view, view)
		testing.expectf(t, s.failed == (nth != 0), "allocation %d refused: failed %v", nth, s.failed)
		testing.expectf(t, len(s.events) == (0 if nth != 0 else 1), "allocation %d refused: %d events", nth, len(s.events))
		if nth == 0 {
			testing.expect_value(t, r.calls, RECORD_ALLOCATIONS)
		}
		sut_close(&s)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "allocation %d refused: %d leaked, %d bad frees", nth, len(track.allocation_map), len(track.bad_free_array))
	}
}

// The state `composing` leaves behind, written by hand: "a😀b" with the emoji selected, marked
// text "に\n本" over it, and the state saved when the composition began. Positions are UTF-16 units.
COMPOSING_LIVE :: `{"text":"aに\n本b","start":4,"end":4,"markStart":1,"markEnd":4}`
COMPOSING_SAVED :: `{"text":"a😀b","start":1,"end":3,"markStart":-1,"markEnd":-1}`
COMPOSING_STATE :: `{"live":` + COMPOSING_LIVE + `,"saved":` + COMPOSING_SAVED + `,"hasSaved":true}`
// A row that matches that state before any operation ran: no result and no callback.
COMPOSING_ROW :: `{"op":"cancel","payload":0,"veto":false,"live":` + COMPOSING_LIVE + `,"saved":` + COMPOSING_SAVED +
	`,"hasSaved":true,"before":` + COMPOSING_STATE + `,"result":"","events":[]}`

@(test)
observation_refusals_fail_the_row :: proc(t: ^testing.T) {
	value, perr := json.parse_string(COMPOSING_ROW, .JSON, true)
	defer json.destroy_value(value)
	row, is_row := value.(q.Row)
	if !testing.expect(t, perr == nil && is_row, "the row parses") {
		return
	}
	// The two clones of the state before the row, and the two of the current state. Zero refuses
	// nothing and must succeed, or a refused observation proves nothing.
	for nth in 0 ..= 2 {
		for current in ([2]bool{false, true}) {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			r := Refusing{inner = mem.tracking_allocator(&track)}
			s: Sut
			sut_open(&s, {refusing_proc, &r}) // lifetime: r and track outlive s, closed below
			if !composing(t, &s) || (current && !testing.expect(t, observe_before(&s), "the pre-state")) {
				sut_close(&s)
				return
			}
			if nth != 0 {
				r.nth = r.calls + nth
			}
			passed := matches(&s, row) if current else apply(&s, row)
			testing.expectf(t, passed == (nth == 0), "current=%v allocation %d refused: passed %v", current, nth, passed)
			testing.expectf(t, nth == 0 || r.calls >= r.nth, "current=%v allocation %d was never requested", current, nth)
			if !current && nth != 0 {
				testing.expect(t, s.failed && ime.has_marked_text(&s.session), "the row ran without its pre-state")
			}
			sut_close(&s)
			testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "current=%v allocation %d refused: %d leaked, %d bad frees", current, nth, len(track.allocation_map), len(track.bad_free_array))
		}
	}
}

@(test)
a_malformed_row_does_not_match :: proc(t: ^testing.T) {
	bad, _ := strings.replace(COMPOSING_ROW, `"start":4`, `"start":5`, 1)
	defer delete(bad)
	value, perr := json.parse_string(bad, .JSON, true)
	defer json.destroy_value(value)
	row, is_row := value.(q.Row)
	s: Sut
	sut_open(&s, context.allocator)
	defer sut_close(&s)
	if !testing.expect(t, perr == nil && is_row, "the row parses") || !composing(t, &s) || !observe_before(&s) {
		return
	}
	testing.expect(t, !matches(&s, row), "a row with a wrong position matched")
}

Loss :: enum {
	Setup_Failed, // the record was refused: nothing to lose, nothing indexed
	Detected,
	Accepted,
}

// Records one callback, drops one of its releases on purpose and closes the Sut. A nonzero nth
// refuses that allocation of the record. `clean` is the balance once the dropped text is released.
lose_a_release :: proc(t: ^testing.T, nth: int) -> (loss: Loss, clean: bool) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	r := Refusing{inner = mem.tracking_allocator(&track)}
	lost: string
	recorded := false
	{
		s: Sut
		sut_open(&s, {refusing_proc, &r}) // lifetime: r and track outlive s
		defer sut_close(&s)
		if composing(t, &s) {
			if nth != 0 {
				r.nth = r.calls + nth
			}
			view := ime.session_read(&s.session)
			record(&s, "changed", .Mark, view, view)
			recorded = !s.failed && len(s.events) == 1
			if recorded {
				lost = s.events[0].old.text
				s.events[0].old.text = ""
			}
		}
	}
	if !recorded {
		return .Setup_Failed, balanced(&track, "refused record")
	}
	loss = .Accepted if balanced(&track, "lost release") else .Detected
	delete(lost, mem.tracking_allocator(&track))
	return loss, balanced(&track, "released")
}

@(test)
a_lost_release_fails_the_balance :: proc(t: ^testing.T) {
	loss, clean := lose_a_release(t, 0)
	testing.expect_value(t, loss, Loss.Detected)
	testing.expect(t, clean)
	// The event slot and each of the four clones refused.
	for nth in 1 ..= RECORD_ALLOCATIONS {
		refused, balanced_after := lose_a_release(t, nth)
		testing.expectf(t, refused == .Setup_Failed && balanced_after, "allocation %d refused: %v, balanced %v", nth, refused, balanced_after)
	}
}
