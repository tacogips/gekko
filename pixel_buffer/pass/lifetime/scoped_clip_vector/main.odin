package main

// Differential vectors for decisions.prepare_scoped_region. The case order
// and fields mirror OracleScopedClip.lean exactly; verify_scoped_clip.py
// compares every emitted field in debug and speed builds.

import "core:fmt"
import dec "../../../decisions"

Case :: struct {
	gate, preflight, tw, th: i64,
	dest, clip: dec.Pixel_Rect,
	orient: i64,
	parent: dec.Pixel_Box,
	cap: i64,
	slot: i64,
}

idx: int

emit :: proc(c: Case) {
	s: dec.State
	ticket := dec.Ticket{owner = 1, generation = 1, slot = 0}
	switch c.gate {
	case 1: // closed: active_owner stays 0
	case 2:
		s.active_owner = 1
		s.capacity = 16
		s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
		ticket.owner = 2
	case 3:
		s.active_owner = 1
		s.capacity = 16
		s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
		ticket.generation = 99
	case 4:
		s.active_owner = 1
		s.capacity = 16
		s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
		s.slots[1] = {phase = .Vacant, gen = 1, path = .None}
		ticket.slot = 1
	case 5:
		s.active_owner = 1
		s.capacity = 16
		s.slots[0] = {phase = .Bound, gen = 1, path = .Direct}
	case 6:
		// Slot-limit family: capacity and ticket slot under test, slots 0
		// and 1 Ready. ticket_gate short-circuits slot >= capacity before
		// any slot read, so out-of-range u32 slots are safe here.
		s.active_owner = 1
		s.capacity = int(c.cap)
		s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
		s.slots[1] = {phase = .Ready, gen = 1, path = .Direct}
		ticket.slot = u32(c.slot)
	case:
		s.active_owner = 1
		s.capacity = 16
		s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
		s.slots[1] = {phase = .Vacant, gen = 1, path = .None}
	}
	req := dec.prepare_scoped_region(&s, ticket, dec.Draw_Fail(u8(c.preflight)), u64(c.tw), u64(c.th),
		c.dest, c.clip, u8(c.orient), c.parent)
	p := req.plan
	x, y, w, h: u32
	if p.visible {x, y, w, h = p.x, p.y, p.width, p.height}
	fmt.printf("case %d %d %d %d %d %d %d %d %d %d %d %d %d\n", idx, u8(p.status), int(p.visible), x, y, w, h,
		p.u.axis, p.u.start, p.u.denominator, p.v.axis, p.v.start, p.v.denominator)
	idx += 1
}

lcg_next :: proc(s: ^u32) -> u32 {
	s^ = s^*1664525 + 1013904223
	return s^
}

pick :: proc(s: ^u32, n: u32) -> u32 {return lcg_next(s) % n}

base_dest := dec.Pixel_Rect{1, 1, 4, 3}
base_clip := dec.Pixel_Rect{0, 0, 8, 6}
full_parent := dec.Pixel_Box{0, 0, 8, 6}

main :: proc() {
	// Family A: gate x preflight x orientation, valid visible geometry.
	for gate in 0 ..= 5 {
		for preflight in 0 ..= 5 {
			for orient in ([3]i64{0, 7, 8}) {
				emit({gate = i64(gate), preflight = i64(preflight), tw = 8, th = 6,
					dest = base_dest, clip = base_clip, orient = orient, parent = full_parent})
			}
		}
	}
	// Family B: target extents x parent boxes.
	parents_b := [8]dec.Pixel_Box{
		{0, 0, 8, 6}, {-1, 0, 8, 6}, {0, -1, 8, 6}, {2, 0, 1, 6},
		{0, 2, 8, 1}, {0, 0, 9, 6}, {0, 0, 8, 7}, {8, 6, 8, 6},
	}
	for tw in ([5]i64{0, 1, 8, 16384, 16385}) {
		for th in ([3]i64{1, 6, 16385}) {
			for pb in parents_b {
				emit({tw = tw, th = th, dest = base_dest, clip = base_clip, parent = pb})
			}
		}
	}
	// Family C: orientations x dimension/overflow destinations.
	dests_c := [9]dec.Pixel_Rect{
		{1, 1, 4, 3}, {1, 1, 0, 3}, {1, 1, 4, 0}, {1, 1, -1, 3}, {1, 1, 4, -1},
		{max(i64), 1, 1, 3}, {1, max(i64), 4, 1}, {1, 1, 4, 3}, {1, 1, 4, 3},
	}
	clips_c := [9]dec.Pixel_Rect{
		{0, 0, 8, 6}, {0, 0, 8, 6}, {0, 0, 8, 6}, {0, 0, 8, 6}, {0, 0, 8, 6},
		{0, 0, 8, 6}, {0, 0, 8, 6}, {max(i64), 0, 1, 6}, {0, max(i64), 8, 1},
	}
	for orient in ([10]i64{0, 1, 2, 3, 4, 5, 6, 7, 8, 255}) {
		for i in 0 ..< 9 {
			emit({tw = 8, th = 6, dest = dests_c[i], clip = clips_c[i], orient = orient, parent = full_parent})
		}
	}
	// Family D: destination/clip pairs x parents x orientations.
	pairs_d := [10][2]dec.Pixel_Rect{
		{{1, 1, 4, 3}, {0, 0, 8, 6}},
		{{-2, 0, 6, 6}, {0, 0, 8, 6}},
		{{6, 4, 6, 6}, {0, 0, 8, 6}},
		{{2, 1, 3, 3}, {5, 0, 1, 6}},
		{{2, 1, 3, 3}, {5, 1, 0, 3}},
		{{0, 0, 8, 6}, {3, 2, 2, 2}},
		{{4, 0, 4, 6}, {0, 0, 4, 6}},
		{{0, 5, 8, 1}, {0, 0, 8, 5}},
		{{1, 1, 4, 3}, {1, 1, 4, 3}},
		{{-4, -3, 6, 5}, {0, 0, 8, 6}},
	}
	parents_d := [6]dec.Pixel_Box{
		{0, 0, 8, 6}, {2, 1, 6, 5}, {6, 0, 8, 6}, {0, 5, 8, 6}, {4, 2, 4, 6}, {8, 6, 8, 6},
	}
	for pair in pairs_d {
		for pb in parents_d {
			for orient in ([2]i64{0, 3}) {
				emit({tw = 8, th = 6, dest = pair[0], clip = pair[1], orient = orient, parent = pb})
			}
		}
	}
	// Family E: seeded LCG supplement (u32 wrapping, mirrored in Lean).
	state: u32 = 41
	dims := [7]i64{0, 1, 2, 8, 16, 16384, 16385}
	orients := [10]i64{0, 1, 2, 3, 4, 5, 6, 7, 8, 255}
	for _ in 0 ..< 200 {
		gate := i64(pick(&state, 6))
		preflight := i64(pick(&state, 6))
		tw := dims[pick(&state, 7)]
		th := dims[pick(&state, 7)]
		orient := orients[pick(&state, 10)]
		dest := dec.Pixel_Rect{i64(pick(&state, 20)) - 5, i64(pick(&state, 16)) - 4,
			i64(pick(&state, 10)) - 2, i64(pick(&state, 9)) - 2}
		clip := dec.Pixel_Rect{i64(pick(&state, 20)) - 5, i64(pick(&state, 16)) - 4,
			i64(pick(&state, 12)) - 2, i64(pick(&state, 11)) - 2}
		parent := dec.Pixel_Box{i64(pick(&state, 12)) - 2, i64(pick(&state, 10)) - 2,
			i64(pick(&state, 14)) - 2, i64(pick(&state, 12)) - 2}
		emit({gate = gate, preflight = preflight, tw = tw, th = th,
			dest = dest, clip = clip, orient = orient, parent = parent})
	}
	// Family F: slot limits, capacities 0/1/16/17 x ticket slots
	// 0/1/16/17/max(u32). The (17, 16) pair is omitted: production capacity
	// is capped at MAX_SLOTS=16 by init, and slot 16 with capacity 17 would
	// index beyond the fixed [16] slot storage instead of short-circuiting.
	for cap in ([4]i64{0, 1, 16, 17}) {
		for slot in ([5]i64{0, 1, 16, 17, 4294967295}) {
			if cap == 17 && slot == 16 {continue}
			emit({gate = 6, tw = 8, th = 6, dest = base_dest, clip = base_clip,
				parent = full_parent, cap = cap, slot = slot})
		}
	}
}
