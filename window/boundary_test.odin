#+test
package window

// Boundary and differential tests for the pure procedures. Each differential test
// compares the production procedure with an independent reference written here from
// the specification (integer arithmetic, explicit tables or a counting model), never
// by calling the production code twice. Windowless: no AppKit, no GPU.

import "core:math"
import "core:sync"
import "core:testing"

// ---- coordinates: boundaries ---------------------------------------------------

@(test)
boundary_coordinates_extreme_operands :: proc(t: ^testing.T) {
	// Largest finite extents are valid when the result stays finite.
	x, y, ok := to_top_left(0, 0, 0, 0, max(f64), 1)
	testing.expect(t, ok)
	testing.expect_value(t, x, 0.0)
	testing.expect_value(t, y, 1.0)
	// A tiny positive extent is valid, zero and negative are not.
	_, _, ok = to_top_left(0, 0, 0, 0, math.F64_EPSILON, math.F64_EPSILON)
	testing.expect(t, ok)
	_, _, ok = to_top_left(0, 0, 0, 0, 0, 1)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, 0, 1, -math.F64_EPSILON)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, 0, math.nan_f64(), 1)
	testing.expect(t, !ok)
	// Each operand overflowing the result is rejected, not wrapped to infinity.
	_, _, ok = to_top_left(0, -max(f64), 0, 0, 1, max(f64)) // y = H + max
	testing.expect(t, !ok)
	_, _, ok = to_top_left(max(f64), 0, -max(f64), 0, 1, 1) // x = max + max
	testing.expect(t, !ok)
	_, _, ok = from_top_left(max(f64), 0, max(f64), 0, 1, 1) // u = max + max
	testing.expect(t, !ok)
	_, _, ok = from_top_left(0, -max(f64), 0, max(f64), 1, 1) // v = b + (H + max)
	testing.expect(t, !ok)
	// Infinite operands in every position of both procedures.
	inf := math.inf_f64(1)
	ninf := math.inf_f64(-1)
	_, _, ok = to_top_left(ninf, 0, 0, 0, 1, 1)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, inf, 1, 1)
	testing.expect(t, !ok)
	_, _, ok = from_top_left(0, inf, 0, 0, 1, 1)
	testing.expect(t, !ok)
	_, _, ok = from_top_left(0, 0, ninf, 0, 1, 1)
	testing.expect(t, !ok)
	_, _, ok = from_top_left(0, 0, 0, 0, 1, inf)
	testing.expect(t, !ok)
	// A rejected call yields zeros, never a partial result.
	rx, ry, rok := to_top_left(math.nan_f64(), 5, 0, 0, 10, 10)
	testing.expect(t, !rok && rx == 0 && ry == 0)
}

@(test)
boundary_containment_is_half_open_at_every_edge :: proc(t: ^testing.T) {
	W: f64 = 400
	H: f64 = 300
	eps := 1.0 / 1024.0
	// Left and top edges belong to the view; right and bottom do not.
	testing.expect(t, contains(0, 0, W, H))
	testing.expect(t, !contains(-eps, 0, W, H))
	testing.expect(t, !contains(0, -eps, W, H))
	testing.expect(t, contains(W - eps, H - eps, W, H))
	testing.expect(t, !contains(W, 0, W, H))
	testing.expect(t, !contains(0, H, W, H))
	testing.expect(t, !contains(W, H, W, H))
	// Not-a-number and infinities are never inside.
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	testing.expect(t, !contains(nan, 0, W, H))
	testing.expect(t, !contains(0, nan, W, H))
	testing.expect(t, !contains(inf, 0, W, H))
	testing.expect(t, !contains(0, math.inf_f64(-1), W, H))
	// An empty or negative extent contains nothing, even the origin.
	testing.expect(t, !contains(0, 0, 0, H))
	testing.expect(t, !contains(0, 0, W, -1))
}

@(test)
boundary_pixel_extent_limits :: proc(t: ^testing.T) {
	_, _, ok := pixel_extent(0.999, 10)
	testing.expect(t, !ok)
	_, _, ok = pixel_extent(10, 0.999)
	testing.expect(t, !ok)
	pw, ph, ok2 := pixel_extent(1, 1)
	testing.expect(t, ok2 && pw == 1 && ph == 1)
	// Truncation toward zero, never rounding up.
	pw, ph, ok2 = pixel_extent(1.9999, 2.5)
	testing.expect(t, ok2 && pw == 1 && ph == 2)
	// Upper limit is inclusive at 1e9, exclusive beyond it.
	pw, _, ok2 = pixel_extent(1.0e9, 1)
	testing.expect(t, ok2 && pw == 1_000_000_000)
	_, _, ok = pixel_extent(1.0e9 + 1, 1)
	testing.expect(t, !ok)
	_, _, ok = pixel_extent(1, 1.0e9 + 1)
	testing.expect(t, !ok)
	_, _, ok = pixel_extent(math.inf_f64(1), 1)
	testing.expect(t, !ok)
	_, _, ok = pixel_extent(1, math.nan_f64())
	testing.expect(t, !ok)
	_, _, ok = pixel_extent(-5, 10)
	testing.expect(t, !ok)
}

@(test)
boundary_narrow_limits :: proc(t: ^testing.T) {
	n, ok := narrow(f64(max(f32)))
	testing.expect(t, ok && n == max(f32))
	n, ok = narrow(f64(min(f32)))
	testing.expect(t, ok && n == min(f32))
	_, ok = narrow(f64(max(f32)) * 2)
	testing.expect(t, !ok)
	_, ok = narrow(f64(min(f32)) * 2)
	testing.expect(t, !ok)
	_, ok = narrow(math.inf_f64(-1))
	testing.expect(t, !ok)
	_, ok = narrow(math.nan_f64())
	testing.expect(t, !ok)
	n, ok = narrow(0)
	testing.expect(t, ok && n == 0)
}

@(test)
boundary_metrics_each_field_matters :: proc(t: ^testing.T) {
	base := Metrics{width = 100, height = 50, scale = 2, pixel_w = 200, pixel_h = 100}
	testing.expect(t, metrics_valid(base))
	testing.expect(t, metrics_same(base, base))
	// Negative values are invalid, a tiny positive scale is valid.
	m := base
	m.scale = -1
	testing.expect(t, !metrics_valid(m))
	m = base
	m.scale = 0
	testing.expect(t, !metrics_valid(m))
	m = base
	m.scale = math.F64_EPSILON
	testing.expect(t, metrics_valid(m))
	m = base
	m.pixel_w = -1
	testing.expect(t, !metrics_valid(m))
	m = base
	m.width = -100
	testing.expect(t, !metrics_valid(m))
	m = base
	m.width = math.inf_f64(1)
	testing.expect(t, !metrics_valid(m))
	// Equality is sensitive to every one of the five fields.
	d := base
	d.width = 101
	testing.expect(t, !metrics_same(base, d))
	d = base
	d.height = 51
	testing.expect(t, !metrics_same(base, d))
	d = base
	d.scale = 1
	testing.expect(t, !metrics_same(base, d))
	d = base
	d.pixel_w = 201
	testing.expect(t, !metrics_same(base, d))
	d = base
	d.pixel_h = 101
	testing.expect(t, !metrics_same(base, d))
	// Scale-only change (screen move) with equal logical size is a different tuple.
	d = base
	d.scale = 1
	d.pixel_w = 100
	d.pixel_h = 50
	testing.expect(t, !metrics_same(base, d))
	// A not-a-number field never equals itself, so it can never be treated as unchanged.
	d = base
	d.width = math.nan_f64()
	testing.expect(t, !metrics_same(d, d))
}

// ---- coordinates: differential vs an exact integer reference -----------------------

// Quarter-point units: every operand below is k/4, so f64 arithmetic is exact and the
// i64 reference must agree bit for bit.
@(test)
differential_coordinates_match_integer_reference :: proc(t: ^testing.T) {
	origins := [?]i64{-14, 0, 41, 1_000_000}
	extents := [?]i64{4, 10, 1600, 4_000_001}
	checked := 0
	for aq in origins {
		for bq in origins {
			for Wq in extents {
				for Hq in extents {
					for uk := i64(-9); uk <= 9; uk += 3 {
						for vk := i64(-9); vk <= 9; vk += 3 {
							// Probe points straddle both edges of the unflipped rect.
							uq := aq + uk * (Wq / 9 + 1)
							vq := bq + vk * (Hq / 9 + 1)
							a, b := f64(aq) / 4, f64(bq) / 4
							W, H := f64(Wq) / 4, f64(Hq) / 4
							u, v := f64(uq) / 4, f64(vq) / 4

							// Reference in integer quarter units.
							xq := uq - aq
							yq := Hq - (vq - bq)
							x, y, ok := to_top_left(u, v, a, b, W, H)
							testing.expect(t, ok)
							testing.expectf(t, x == f64(xq) / 4 && y == f64(yq) / 4, "map a=%v b=%v W=%v H=%v u=%v v=%v -> %v,%v want %v,%v", a, b, W, H, u, v, x, y, f64(xq) / 4, f64(yq) / 4)

							// Inverse restores the input exactly.
							ru, rv, rok := from_top_left(x, y, a, b, W, H)
							testing.expect(t, rok && ru == u && rv == v)

							// Inverse of the reference point agrees with the production inverse.
							iu, iv, iok := from_top_left(f64(xq) / 4, f64(yq) / 4, a, b, W, H)
							testing.expect(t, iok && iu == u && iv == v)

							// Half-open equivalence between the two coordinate systems.
							in_top_left := contains(x, y, W, H)
							in_unflipped := uq >= aq && uq < aq + Wq && vq > bq && vq <= bq + Hq
							testing.expectf(t, in_top_left == in_unflipped, "containment mismatch at u=%v v=%v", u, v)
							checked += 1
						}
					}
				}
			}
		}
	}
	testing.expect(t, checked == len(origins) * len(origins) * len(extents) * len(extents) * 7 * 7)
}

@(test)
differential_coordinates_translation_and_displacement :: proc(t: ^testing.T) {
	// Moving the point and the origin together changes nothing; moving only the point
	// shifts x equally and y oppositely.
	shifts := [?]f64{-1024.5, -3, 0, 0.25, 77.75, 5000}
	for dx in shifts {
		for dy in shifts {
			x0, y0, ok0 := to_top_left(12.5, 40.25, 2, 3, 640, 480)
			x1, y1, ok1 := to_top_left(12.5 + dx, 40.25 + dy, 2 + dx, 3 + dy, 640, 480)
			testing.expect(t, ok0 && ok1)
			testing.expect_value(t, x1, x0)
			testing.expect_value(t, y1, y0)
			x2, y2, ok2 := to_top_left(12.5 + dx, 40.25 + dy, 2, 3, 640, 480)
			testing.expect(t, ok2)
			testing.expect_value(t, x2 - x0, dx)
			testing.expect_value(t, y2 - y0, -dy)
		}
	}
}

@(test)
differential_coordinates_ignore_scale_by_construction :: proc(t: ^testing.T) {
	// Logical mapping of a pointer is identical under every plausible backing scale
	// because the procedure takes logical extents only. Scaling all local coordinates
	// and bounds by an integer k scales the output by k (Coordinates.lean: F_scale).
	ks := [?]f64{1, 2, 3, 4}
	for k in ks {
		x1, y1, ok1 := to_top_left(30.5, 40.25, 1, 2, 200, 100)
		xk, yk, okk := to_top_left(30.5 * k, 40.25 * k, 1 * k, 2 * k, 200 * k, 100 * k)
		testing.expect(t, ok1 && okk)
		testing.expect_value(t, xk, x1 * k)
		testing.expect_value(t, yk, y1 * k)
	}
}

// ---- modifiers: differential vs an explicit bit table -------------------------------

@(test)
differential_modifiers_match_bit_table :: proc(t: ^testing.T) {
	// NSEventModifierFlags documented bit numbers.
	table := [8]struct {
		bit: u64,
		mod: Modifier,
	}{{16, .Caps_Lock}, {17, .Shift}, {18, .Control}, {19, .Option}, {20, .Command}, {21, .Numeric_Pad}, {22, .Help}, {23, .Function}}

	// Every combination of the eight documented bits.
	for combo in 0 ..< 256 {
		flags: u64
		want: Modifiers
		for entry, i in table {
			if combo & (1 << uint(i)) != 0 {
				flags |= 1 << entry.bit
				want += {entry.mod}
			}
		}
		testing.expectf(t, modifiers_from_flags(flags) == want, "combo %v", combo)
		// Noise in the low 16 bits and above bit 23 never changes the result.
		testing.expect(t, modifiers_from_flags(flags | 0xffff) == want)
		testing.expect(t, modifiers_from_flags(flags | 0xffff_ffff_ff00_0000) == want)
	}
	testing.expect(t, modifiers_from_flags(max(u64)) == {.Caps_Lock, .Shift, .Control, .Option, .Command, .Numeric_Pad, .Help, .Function})
	// Each single bit maps to exactly one modifier.
	for entry in table {
		testing.expect(t, modifiers_from_flags(1 << entry.bit) == {entry.mod})
	}
}

// ---- focus: differential vs a counting model ----------------------------------------

@(test)
differential_focus_matches_transition_model :: proc(t: ^testing.T) {
	// Every sequence of six (key, responder) observations. The reference reports a change
	// exactly when key && responder differs from the previous effective value, so the
	// number of changes is the number of edges of that signal.
	STEPS :: 6
	for seq in 0 ..< (1 << (2 * STEPS)) {
		f: Focus_State
		prev := false
		edges := 0
		reported := 0
		for step in 0 ..< STEPS {
			bits := (seq >> uint(2 * step)) & 3
			key := bits & 1 != 0
			responder := bits & 2 != 0
			changed, active := focus_update(&f, key, responder)
			effective := key && responder
			testing.expect(t, active == effective)
			testing.expect(t, changed == (effective != prev))
			testing.expect(t, f.key == key && f.responder == responder && f.effective == effective)
			if effective != prev {
				edges += 1
			}
			if changed {
				reported += 1
			}
			prev = effective
		}
		testing.expect(t, reported == edges)
	}
}

// ---- frame decisions: exhaustive differential ----------------------------------------

@(test)
differential_frame_decision_matches_priority_table :: proc(t: ^testing.T) {
	// Eleven independent conditions (nine flags and two positive extents) = 2048 probes.
	// Reference: any missing native object, mismatch, empty or stale texture is a
	// transient Skip, which outranks a contract violation (device, format, samples);
	// only a fully valid probe draws.
	for combo in 0 ..< (1 << 11) {
		bit :: proc(c: int, n: uint) -> bool {
			return c & (1 << n) != 0
		}
		p := Frame_Probe {
			has_pass       = bit(combo, 0),
			has_drawable   = bit(combo, 1),
			has_texture    = bit(combo, 2),
			attach_matches = bit(combo, 3),
			device_ok      = bit(combo, 4),
			format_ok      = bit(combo, 5),
			samples_ok     = bit(combo, 6),
			logical_ok     = bit(combo, 7),
			stale          = bit(combo, 8),
			tex_w          = bit(combo, 9) ? 64 : 0,
			tex_h          = bit(combo, 10) ? 64 : 0,
		}
		transient := !bit(combo, 0) || !bit(combo, 1) || !bit(combo, 2) || !bit(combo, 3) || !bit(combo, 9) || !bit(combo, 10) || !bit(combo, 7) || bit(combo, 8)
		violation := !bit(combo, 4) || !bit(combo, 5) || !bit(combo, 6)
		want := Frame_Decision.Draw
		if transient {
			want = .Skip
		} else if violation {
			want = .Fail
		}
		testing.expectf(t, frame_decide(p) == want, "combo %v", combo)
	}
	// Negative extents are empty as well.
	neg := Frame_Probe {
		has_pass       = true,
		has_drawable   = true,
		has_texture    = true,
		attach_matches = true,
		tex_w          = -1,
		tex_h          = 10,
		device_ok      = true,
		format_ok      = true,
		samples_ok     = true,
		logical_ok     = true,
	}
	testing.expect_value(t, frame_decide(neg), Frame_Decision.Skip)
}

// ---- GPU accounting: differential vs a sequential model -------------------------------

Gpu_Model :: struct {
	submitted, finished, completed, failed: u32,
	first:                                  string,
	have_first:                             bool,
}

@(test)
differential_gpu_accounting_matches_sequential_model :: proc(t: ^testing.T) {
	texts := [?]string{"alpha", "b", "", "device lost"}
	// Deterministic generator; independent streams per trace.
	for trace in 0 ..< 300 {
		state := u64(trace) * 2862933555777941757 + 3037000493
		next :: proc(s: ^u64) -> int {
			s^ = s^ * 6364136223846793005 + 1442695040888963407
			return int((s^ >> 33) & 0x7fff_ffff)
		}
		s: Gpu_Stats
		m: Gpu_Model
		for _ in 0 ..< 40 {
			switch next(&state) % 3 {
			case 0:
				if counter_inc(&s.submitted) {
					m.submitted += 1
				}
			case 1:
				if m.finished < m.submitted {
					gpu_record(&s, true, "")
					m.finished += 1
					m.completed += 1
				}
			case:
				if m.finished < m.submitted {
					text := texts[next(&state) % len(texts)]
					gpu_record(&s, false, text)
					m.finished += 1
					m.failed += 1
					if !m.have_first {
						m.have_first = true
						m.first = text
					}
				}
			}
			snap := gpu_stats_snapshot(&s)
			testing.expect(t, snap.submitted == m.submitted && snap.finished == m.finished && snap.completed == m.completed && snap.failed == m.failed)
			want_settled := m.finished == m.submitted && m.completed == m.submitted && m.failed == 0
			testing.expect(t, snap.settled == want_settled)
			testing.expect(t, gpu_outstanding(&s) == (m.finished < m.submitted))
			buf: [DIAG_CAPACITY]u8
			n := gpu_error_text(&s, buf[:])
			testing.expect(t, string(buf[:n]) == (m.have_first ? m.first : ""))
		}
	}
}

@(test)
boundary_gpu_diagnostic_capacity_and_destination :: proc(t: ^testing.T) {
	long: [DIAG_CAPACITY + 40]u8
	for i in 0 ..< len(long) {
		long[i] = u8('a' + i % 26)
	}

	// Exactly capacity: kept whole. One past capacity: truncated to capacity.
	exact: Gpu_Stats
	gpu_record(&exact, false, string(long[:DIAG_CAPACITY]))
	buf: [DIAG_CAPACITY]u8
	n := gpu_error_text(&exact, buf[:])
	testing.expect_value(t, n, DIAG_CAPACITY)
	testing.expect(t, string(buf[:n]) == string(long[:DIAG_CAPACITY]))

	over: Gpu_Stats
	gpu_record(&over, false, string(long[:DIAG_CAPACITY + 1]))
	n = gpu_error_text(&over, buf[:])
	testing.expect_value(t, n, DIAG_CAPACITY)
	testing.expect(t, string(buf[:n]) == string(long[:DIAG_CAPACITY]))

	// A smaller destination receives a prefix; an empty one receives nothing and is safe.
	small: [5]u8
	n = gpu_error_text(&over, small[:])
	testing.expect_value(t, n, 5)
	testing.expect(t, string(small[:n]) == string(long[:5]))
	n = gpu_error_text(&over, nil)
	testing.expect_value(t, n, 0)

	// An empty first diagnostic is still the first: a later one never replaces it.
	empty_first: Gpu_Stats
	gpu_record(&empty_first, false, "")
	gpu_record(&empty_first, false, "later")
	n = gpu_error_text(&empty_first, buf[:])
	testing.expect_value(t, n, 0)
	testing.expect_value(t, sync.atomic_load(&empty_first.failed), 2)

	// Success alone never publishes a diagnostic.
	clean: Gpu_Stats
	gpu_record(&clean, true, "ignored")
	testing.expect_value(t, gpu_error_text(&clean, buf[:]), 0)
	testing.expect_value(t, sync.atomic_load(&clean.completed), 1)
}

@(test)
boundary_gpu_snapshot_edge_states :: proc(t: ^testing.T) {
	// Nothing submitted is trivially settled and has nothing outstanding.
	s: Gpu_Stats
	snap := gpu_stats_snapshot(&s)
	testing.expect(t, snap.settled && snap.submitted == 0 && snap.finished == 0)
	testing.expect(t, !gpu_outstanding(&s))
	// A saturated submission counter refuses to wrap and leaves the value intact.
	sync.atomic_store(&s.submitted, max(u32))
	testing.expect(t, !counter_inc(&s.submitted))
	testing.expect_value(t, sync.atomic_load(&s.submitted), max(u32))
	// A failure on the very last completion keeps the sample unsettled.
	t2: Gpu_Stats
	counter_inc(&t2.submitted)
	counter_inc(&t2.submitted)
	gpu_record(&t2, true, "")
	testing.expect(t, !gpu_stats_snapshot(&t2).settled)
	testing.expect(t, gpu_outstanding(&t2))
	gpu_record(&t2, false, "last")
	snap = gpu_stats_snapshot(&t2)
	testing.expect(t, !snap.settled && snap.finished == 2 && snap.failed == 1)
	testing.expect(t, !gpu_outstanding(&t2))
}
