#+build darwin
package main

// The frames scenario's judgement of its intentional stall. It reads ticks only, so a test
// drives it headlessly with injected times.

import "../../../window"

// The first capped gap after the arm is the stall; a later tick is the recovery. Further
// gaps are the scheduler's and are not judged, except that no step may pass the cap.
Stall :: struct {
	armed:     bool,
	gap_seen:  bool,
	recovered: bool,
	over_cap:  bool,
	missed:    int, // of the gap
	delta:     i64, // of the gap
}

stall_arm :: proc(s: ^Stall) {
	s^ = {armed = true}
}

stall_observe :: proc(s: ^Stall, t: window.Frame_Tick) {
	if !s.armed {return}
	if t.delta_us > window.MAX_STEP_US {s.over_cap = true}
	if s.gap_seen {
		s.recovered = true
	} else if t.delta_us == window.MAX_STEP_US && t.missed > 0 {
		s.gap_seen, s.missed, s.delta = true, t.missed, t.delta_us
	}
}

stall_ok :: proc(s: ^Stall) -> bool {
	return s.gap_seen && s.recovered && !s.over_cap
}

stall_missed :: proc(s: ^Stall) -> int {return s.missed}
stall_delta :: proc(s: ^Stall) -> i64 {return s.delta}
