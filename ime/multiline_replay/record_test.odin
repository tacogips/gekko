#+feature dynamic-literals
#+test
package main

// Every allocation behind an event or an observation is refused in turn: nothing is stranded,
// the row fails, and a release lost on purpose is reported.

import "core:encoding/json"
import "core:mem"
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

@(test)
observation_refusals_fail_the_row :: proc(t: ^testing.T) {
	cancel_row := q.Row{"op" = json.String("cancel"), "payload" = json.Integer(0), "veto" = json.Boolean(false)}
	defer delete(cancel_row)
	// The two clones of the state before the row, and the two of the current state.
	for nth in 1 ..= 2 {
		for current in ([2]bool{false, true}) {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			r := Refusing{inner = mem.tracking_allocator(&track)}
			s: Sut
			sut_open(&s, {refusing_proc, &r}) // lifetime: r and track outlive s, closed below
			if !composing(t, &s) {
				sut_close(&s)
				return
			}
			r.nth = r.calls + nth
			passed := matches(&s, cancel_row) if current else apply(&s, cancel_row)
			testing.expectf(t, !passed, "current=%v allocation %d refused: the row passed", current, nth)
			if !current {
				testing.expect(t, s.failed && ime.has_marked_text(&s.session), "the row ran without its pre-state")
			}
			sut_close(&s)
			testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "current=%v allocation %d refused: %d leaked, %d bad frees", current, nth, len(track.allocation_map), len(track.bad_free_array))
		}
	}
}

@(test)
a_lost_release_fails_the_balance :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	s: Sut
	sut_open(&s, mem.tracking_allocator(&track))
	if !composing(t, &s) {
		sut_close(&s)
		return
	}
	view := ime.session_read(&s.session)
	record(&s, "changed", .Mark, view, view)
	testing.expect_value(t, len(s.events), 1)
	lost := s.events[0].old.text
	s.events[0].old.text = ""
	sut_close(&s)
	testing.expect(t, !balanced(&track, "lost release"), "the lost release was accepted")
	delete(lost, mem.tracking_allocator(&track))
	testing.expect(t, balanced(&track, "released"))
}
