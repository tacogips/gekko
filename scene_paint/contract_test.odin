#+build darwin
#+test
package gekko_scene_paint

// Compares the production pure decisions with the rows Lean evaluates from the audited
// scene_paint/Contract.lean (check.py passes the file path in SCENE_PAINT_ORACLE). The key sets
// are enumerated here independently of the Lean driver. An unset, unreadable, empty or
// malformed oracle fails, as do missing, duplicate or extra rows. Nothing here touches Metal
// (text.plan_draw only reads a fake, never dereferenced, texture pointer), so each oracle test
// runs in isolation. The boundary tests at the end do not read the oracle.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import metal "../metal"
import txt "../text"
import ui "../ui"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

CT_LAYOUT :: 17 * 17
CT_CAPACITY :: 5 * 4 * 5 * 4
CT_GENERATION :: 5 * 5
CT_CLIP :: 4 * 153
CT_ADMISSION :: 1 + 17 + 9 + 9 + 170 + 81 + 17 + 1
CT_TOTAL :: CT_LAYOUT + CT_CAPACITY + CT_GENERATION + CT_CLIP + CT_ADMISSION

CT_LAYOUT_VALS :: [17]int{
	min(int), -1, 0, 1, 63, 64, 65, 4096, 4097, 8191, 8192, 8193, 16380, 16383, 16384, 16385, max(int),
}
CT_COUNT_VALS :: [5]int{-1, 0, 1, 2, 3}
CT_CAP_VALS :: [4]int{-1, 0, 1, 2}
CT_GEN_VALS :: [5]u64{0, 1, 2, max(u64) - 1, max(u64)}
CT_GUARD_BITS :: 17

Ct_Row :: struct {
	val:  string,
	used: bool,
}

Ct_Oracle :: struct {
	t:        ^testing.T,
	data:     []byte,
	rows:     map[string]Ct_Row,
	checked:  int,
	bad:      int,
	reported: int,
}

ct_note :: proc(o: ^Ct_Oracle, what, key, want, got: string) {
	o.bad += 1
	if o.reported < 6 {
		o.reported += 1
		testing.expectf(o.t, false, "oracle mismatch: %s key=%q lean=%q odin=%q", what, key, want, got)
	}
}

// Fails the test on any unset, unreadable, empty or malformed oracle.
ct_load :: proc(t: ^testing.T, o: ^Ct_Oracle) -> bool {
	o.t = t
	path := os.get_env_alloc("SCENE_PAINT_ORACLE", context.allocator)
	defer delete(path)
	if !testing.expect(t, len(path) > 0, "SCENE_PAINT_ORACLE is not set") {
		return false
	}
	data, err := os.read_entire_file(path, context.allocator)
	if !testing.expectf(t, err == nil, "oracle %s is unreadable: %v", path, err) {
		return false
	}
	o.data = data
	if !testing.expect(t, len(data) > 0, "oracle is empty") {
		return false
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {
			continue
		}
		sep := strings.index(line, " | ")
		if !strings.has_prefix(line, "ROW ") || sep < 4 || sep + 3 >= len(line) {
			testing.expectf(t, false, "malformed oracle row %q", line)
			return false
		}
		key := line[4:sep]
		if key in o.rows {
			testing.expectf(t, false, "duplicate oracle key %q", key)
			return false
		}
		o.rows[key] = Ct_Row{val = line[sep + 3:]}
	}
	return testing.expect(t, len(o.rows) > 0, "oracle has no rows")
}

ct_destroy :: proc(o: ^Ct_Oracle) {
	delete(o.rows)
	delete(o.data)
	o^ = {}
}

// Compares one production result with the Lean row of the same key.
ct_expect :: proc(o: ^Ct_Oracle, key, got: string) {
	o.checked += 1
	row, found := &o.rows[key]
	if !found {
		ct_note(o, "missing oracle key", key, "", got)
		return
	}
	if row.used {
		ct_note(o, "key enumerated twice", key, row.val, got)
		return
	}
	row.used = true
	if row.val != got {
		ct_note(o, "decision differs", key, row.val, got)
	}
}

// Requires exactly `expected` Lean rows of `kind`, all consumed, no extras.
ct_finish :: proc(o: ^Ct_Oracle, kind: string, expected: int) {
	testing.expect_value(o.t, o.checked, expected)
	in_file := 0
	for key, row in o.rows {
		if len(key) > len(kind) && key[:len(kind)] == kind && key[len(kind)] == ' ' {
			in_file += 1
			if !row.used {
				testing.expectf(o.t, false, "oracle row never exercised: %q", key)
				o.bad += 1
				break
			}
		}
	}
	testing.expect_value(o.t, in_file, expected)
	testing.expectf(o.t, o.bad == 0, "%d %s decisions differ from the Lean oracle", o.bad, kind)
}

@(test)
oracle_layout :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	vals := CT_LAYOUT_VALS
	kb, vb: [256]u8
	for w in vals {
		for h in vals {
			key := fmt.bprintf(kb[:], "layout w=%d h=%d", w, h)
			l, st := layout_for(w, h)
			got := fmt.bprintf(
				vb[:],
				"st=%d stride=%d pitch=%d tight=%d staging=%d",
				int(st),
				l.stride,
				l.pitch,
				l.tight_total,
				l.staging,
			)
			ct_expect(&o, key, got)
		}
	}
	ct_finish(&o, "layout", CT_LAYOUT)
}

@(test)
oracle_capacity :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	counts := CT_COUNT_VALS
	caps := CT_CAP_VALS
	kb, vb: [256]u8
	for nf in counts {
		for cf in caps {
			for nl in counts {
				for cl in caps {
					key := fmt.bprintf(kb[:], "capacity fills=%d quads=%d labels=%d maxl=%d", nf, cf, nl, cl)
					a := list_fits(nf, cf)
					b := list_fits(nl, cl)
					got := fmt.bprintf(vb[:], "quads_ok=%d labels_ok=%d both=%d", int(a), int(b), int(a && b))
					ct_expect(&o, key, got)
				}
			}
		}
	}
	ct_finish(&o, "capacity", CT_CAPACITY)
}

@(test)
oracle_generation :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	vals := CT_GEN_VALS
	kb, vb: [256]u8
	for pub in vals {
		for req in vals {
			key := fmt.bprintf(kb[:], "generation pub=%d req=%d", pub, req)
			gd := generation_decide(pub, req)
			next := req if gd == .Accept else pub
			got := fmt.bprintf(vb[:], "code=%d next=%d", int(gd), next)
			ct_expect(&o, key, got)
		}
	}
	ct_finish(&o, "generation", CT_GENERATION)
}

// Quarter-point edges of one axis of logical length l (independent of the Lean driver).
ct_edges :: proc(l: int) -> [17]int {
	q := 4 * l
	return [17]int{-8, -2, 0, 1, 2, 3, 5, 6, 7, 10, q - 3, q - 2, q - 1, q, q + 1, q + 2, q + 8}
}

// What production does with one dyadic clip on a fully covering sprite: the visible pixel
// interval [lo, hi) of the axis, via the real clip conversion and text placement.
ct_clip_visible :: proc(l, s, a0, a1: int) -> (n, lo, hi: int) {
	px := l * s
	rect := ui.Rect{f32(a0) / 4, 0, f32(a1 - a0) / 4, f32(l)}
	cr, res := clip_rect(rect)
	if res != .Ok {
		return 0, 0, 0
	}
	sp := txt.Sprite {
		texture = (^MTL.Texture)(uintptr(0x10)), // identity only: plan_draw never dereferences it
		width   = px,
		height  = px,
		scale   = {f64(s), f64(s)},
		ready   = true,
	}
	d := txt.Draw {
		sprite   = &sp,
		baseline = {0, 0},
		clip     = cr,
	}
	pl, visible, perr := txt.plan_draw(d, f64(l), f64(l), px, px, {f64(s), f64(s)})
	if perr != .None || !visible {
		return 0, 0, 0
	}
	return pl.scissor.right - pl.scissor.left, pl.scissor.left, pl.scissor.right
}

@(test)
oracle_clip :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	kb, vb: [256]u8
	for l in ([2]int{8, 16}) {
		edges := ct_edges(l)
		for s in ([2]int{1, 2}) {
			for a0 in edges {
				for a1 in edges {
					if a0 > a1 {
						continue
					}
					key := fmt.bprintf(kb[:], "clip L=%d s=%d a0=%d a1=%d", l, s, a0, a1)
					n, lo, hi := ct_clip_visible(l, s, a0, a1)
					got := fmt.bprintf(vb[:], "n=%d lo=%d hi=%d", n, lo, hi)
					ct_expect(&o, key, got)
				}
			}
		}
	}
	ct_finish(&o, "clip", CT_CLIP)
}

// The boolean guards, in decide.odin's order, by bit index.
ct_facts :: proc(mask: int, native, labels: Error) -> Facts {
	f: Facts
	f.painter_nil = mask & (1 << 0) != 0
	f.painter_zero = mask & (1 << 1) != 0
	f.mode_conflict = mask & (1 << 2) != 0
	f.scene_nil = mask & (1 << 3) != 0
	f.scene_not_ready = mask & (1 << 4) != 0
	f.gen_zero = mask & (1 << 5) != 0
	f.gen_stale = mask & (1 << 6) != 0
	f.geometry_bad = mask & (1 << 7) != 0
	f.clear_bad = mask & (1 << 8) != 0
	f.capture_dim_bad = mask & (1 << 9) != 0
	f.capture_layout_over = mask & (1 << 10) != 0
	f.metrics_bad = mask & (1 << 11) != 0
	f.scale_bad = mask & (1 << 12) != 0
	f.labels_over = mask & (1 << 13) != 0
	f.project_closed = mask & (1 << 14) != 0
	f.project_short = mask & (1 << 15) != 0
	f.label_scale = mask & (1 << 16) != 0
	f.native = native
	f.labels = labels
	return f
}

ct_admission_row :: proc(o: ^Ct_Oracle, mask, native, labels: int) {
	kb, vb: [128]u8
	key := fmt.bprintf(kb[:], "admission mask=%d native=%d labels=%d", mask, native, labels)
	e := first_failure(ct_facts(mask, Error(native), Error(labels)))
	got := fmt.bprintf(vb[:], "err=%d", int(e))
	ct_expect(o, key, got)
}

@(test)
oracle_admission :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	ct_admission_row(&o, 0, 0, 0)
	for i in 0 ..< CT_GUARD_BITS {
		ct_admission_row(&o, 1 << uint(i), 0, 0)
	}
	for c in 1 ..= 9 {
		ct_admission_row(&o, 0, c, 0)
	}
	for c in 1 ..= 9 {
		ct_admission_row(&o, 0, 0, c)
	}
	// Slots 0..16 are the boolean guards, 17 carries native = Metal, 18 labels = Text.
	for i in 0 ..< 19 {
		for j in i + 1 ..< 19 {
			if i == 17 && j == 18 {
				continue
			}
			mask, native, labels := 0, 0, 0
			for k in ([2]int{i, j}) {
				switch {
				case k < CT_GUARD_BITS:
					mask |= 1 << uint(k)
				case k == 17:
					native = int(Error.Metal)
				case:
					labels = int(Error.Text)
				}
			}
			ct_admission_row(&o, mask, native, labels)
		}
	}
	for a in 1 ..= 9 {
		for b in 1 ..= 9 {
			ct_admission_row(&o, 0, a, b)
		}
	}
	for i in 0 ..< CT_GUARD_BITS {
		ct_admission_row(&o, 1 << uint(i), int(Error.Metal), int(Error.Text))
	}
	ct_admission_row(&o, (1 << CT_GUARD_BITS) - 1, int(Error.Metal), int(Error.Text))
	ct_finish(&o, "admission", CT_ADMISSION)
}

// Every row of the oracle belongs to a known kind and the total is exact.
@(test)
oracle_complete :: proc(t: ^testing.T) {
	o: Ct_Oracle
	defer ct_destroy(&o)
	if !ct_load(t, &o) {
		return
	}
	testing.expect_value(t, len(o.rows), CT_TOTAL)
	counts: [5]int
	kinds := [5]string{"layout", "capacity", "generation", "clip", "admission"}
	for key in o.rows {
		known := false
		for kind, i in kinds {
			if strings.has_prefix(key, kind) && len(key) > len(kind) && key[len(kind)] == ' ' {
				counts[i] += 1
				known = true
			}
		}
		if !known {
			testing.expectf(t, false, "unknown oracle kind in %q", key)
			return
		}
	}
	testing.expect_value(t, counts, [5]int{CT_LAYOUT, CT_CAPACITY, CT_GENERATION, CT_CLIP, CT_ADMISSION})
}

// ---- boundary tests that do not read the oracle --------------------------------------------

@(test)
boundary_layout :: proc(t: ^testing.T) {
	l, st := layout_for(1, 1)
	testing.expect_value(t, st, Layout_Status.Ok)
	testing.expect_value(t, l, Layout{stride = 4, tight_total = 4, pitch = 256, staging = 256})
	_, st = layout_for(0, 1)
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	_, st = layout_for(1, MAX_AXIS + 1)
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	_, st = layout_for(min(int), max(int))
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	// 4097 x 16380 keeps its tight bytes inside 2^28 but its padded staging does not.
	l, st = layout_for(4097, 16380)
	testing.expect_value(t, st, Layout_Status.Over)
	testing.expect_value(t, l, Layout{})
	testing.expect(t, 4 * 4097 * 16380 <= STAGING_LIMIT)
	// 4096 x 16384 is exactly the limit.
	l, st = layout_for(4096, 16384)
	testing.expect_value(t, st, Layout_Status.Ok)
	testing.expect_value(t, l.staging, STAGING_LIMIT)
	_, st = layout_for(8192, 8192)
	testing.expect_value(t, st, Layout_Status.Ok)
	_, st = layout_for(8192, 8193)
	testing.expect_value(t, st, Layout_Status.Over)
	_, st = layout_for(MAX_AXIS, MAX_AXIS)
	testing.expect_value(t, st, Layout_Status.Over)
}

@(test)
boundary_capture_axis :: proc(t: ^testing.T) {
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	_, ok := capture_axis(nan, 1)
	testing.expect(t, !ok)
	_, ok = capture_axis(1, nan)
	testing.expect(t, !ok)
	_, ok = capture_axis(inf, 1)
	testing.expect(t, !ok)
	_, ok = capture_axis(1, inf)
	testing.expect(t, !ok)
	_, ok = capture_axis(1e300, 1e300) // product overflows to +Inf
	testing.expect(t, !ok)
	_, ok = capture_axis(1, 1e-300) // tiny scale
	testing.expect(t, !ok)
	_, ok = capture_axis(1e-300, 1e-300)
	testing.expect(t, !ok)
	// Lower threshold 0.5 (inclusive) and rounding ties up.
	px, ok2 := capture_axis(0.5, 1)
	testing.expect(t, ok2 && px == 1)
	_, ok = capture_axis(0.49999999999999994, 1)
	testing.expect(t, !ok)
	px, ok2 = capture_axis(1.5, 1)
	testing.expect(t, ok2 && px == 2)
	px, ok2 = capture_axis(2.5, 1)
	testing.expect(t, ok2 && px == 3)
	px, ok2 = capture_axis(3, 0.25)
	testing.expect(t, ok2 && px == 1)
	// Upper threshold 16384.5 (exclusive).
	px, ok2 = capture_axis(16384.25, 1)
	testing.expect(t, ok2 && px == 16384)
	px, ok2 = capture_axis(16384.499999999996, 1)
	testing.expect(t, ok2 && px == 16384)
	_, ok = capture_axis(16384.5, 1)
	testing.expect(t, !ok)
	_, ok = capture_axis(1e10, 1)
	testing.expect(t, !ok)
	px, ok2 = capture_axis(8192, 2)
	testing.expect(t, ok2 && px == 16384)
}

@(test)
boundary_generation_and_capacity :: proc(t: ^testing.T) {
	testing.expect_value(t, generation_decide(0, 0), Gen_Decision.Zero)
	testing.expect_value(t, generation_decide(5, 0), Gen_Decision.Zero)
	testing.expect_value(t, generation_decide(5, 4), Gen_Decision.Stale)
	testing.expect_value(t, generation_decide(5, 5), Gen_Decision.Accept)
	testing.expect_value(t, generation_decide(5, 6), Gen_Decision.Accept)
	testing.expect_value(t, generation_decide(max(u64), max(u64)), Gen_Decision.Accept)
	testing.expect_value(t, generation_decide(max(u64), max(u64) - 1), Gen_Decision.Stale)
	testing.expect(t, list_fits(0, 0) && list_fits(3, 3) && !list_fits(4, 3) && !list_fits(1, 0))
	testing.expect(t, !list_fits(-1, 3) && !list_fits(0, -1) && !list_fits(min(int), max(int)))
}

@(test)
boundary_first_failure :: proc(t: ^testing.T) {
	testing.expect_value(t, first_failure({}), Error.None)
	// Zero generation beats stale; mode beats scene; malformed frame beats excess labels.
	testing.expect_value(t, first_failure({gen_zero = true, gen_stale = true}), Error.Bad_Input)
	testing.expect_value(t, first_failure({gen_stale = true}), Error.Stale)
	testing.expect_value(t, first_failure({mode_conflict = true, scene_nil = true}), Error.Not_Ready)
	testing.expect_value(t, first_failure({scene_nil = true, scene_not_ready = true}), Error.Bad_Input)
	testing.expect_value(t, first_failure({metrics_bad = true, labels_over = true}), Error.Bad_Input)
	testing.expect_value(t, first_failure({native = .Metal, labels_over = true}), Error.Metal)
	testing.expect_value(t, first_failure({labels_over = true, labels = .Text}), Error.Capacity)
	testing.expect_value(t, first_failure({project_short = true, labels = .Text}), Error.Capacity)
	testing.expect_value(t, first_failure({label_scale = true, labels = .Text}), Error.Bad_Input)
	testing.expect_value(t, first_failure({labels = .Text}), Error.Text)
}

@(test)
boundary_clip_rect :: proc(t: ^testing.T) {
	nan := f32(math.nan_f64())
	inf := f32(math.inf_f64(1))
	r, res := clip_rect({10.25, 4, 120, 32})
	testing.expect_value(t, res, Clip_Result.Ok)
	testing.expect_value(t, r, metal.Rect{10.25, 4, 120, 32})
	_, res = clip_rect({0, 0, -1, 1})
	testing.expect_value(t, res, Clip_Result.Bad)
	_, res = clip_rect({0, 0, 1, -1})
	testing.expect_value(t, res, Clip_Result.Bad)
	_, res = clip_rect({nan, 0, 1, 1})
	testing.expect_value(t, res, Clip_Result.Bad)
	_, res = clip_rect({0, 0, inf, 1})
	testing.expect_value(t, res, Clip_Result.Bad)
	// Finite components whose f32 endpoint sum overflows.
	_, res = clip_rect({ui.F32_MAX, 0, ui.F32_MAX, 1})
	testing.expect_value(t, res, Clip_Result.Bad)
	_, res = clip_rect({0, ui.F32_MAX, 1, ui.F32_MAX})
	testing.expect_value(t, res, Clip_Result.Bad)
	// Zero area is valid but draws nothing.
	_, res = clip_rect({1, 1, 0, 5})
	testing.expect_value(t, res, Clip_Result.Skip)
	_, res = clip_rect({1, 1, 5, 0})
	testing.expect_value(t, res, Clip_Result.Skip)
	// A width below the f32 resolution of a large origin collapses to zero extent.
	_, res = clip_rect({1e10, 0, 1, 1})
	testing.expect_value(t, res, Clip_Result.Skip)
}

@(test)
boundary_pen_and_scale :: proc(t: ^testing.T) {
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	testing.expect(t, pen_ok({0, 0}, {1, 1}))
	testing.expect(t, pen_ok({999999999, -999999999}, {1, 1}))
	testing.expect(t, !pen_ok({1e9, 0}, {1, 1}))
	testing.expect(t, !pen_ok({0, -1e9}, {1, 1}))
	testing.expect(t, !pen_ok({5e8, 0}, {2, 1})) // the scaled product reaches 1e9
	testing.expect(t, pen_ok({4.9e8, 0}, {2, 1}))
	testing.expect(t, !pen_ok({nan, 0}, {1, 1}))
	testing.expect(t, !pen_ok({0, inf}, {1, 1}))
	testing.expect(t, !pen_ok({1, 1}, {inf, 1}))
	testing.expect(t, scale_limit_ok({1, 1}))
	testing.expect(t, scale_limit_ok({64, 64}))
	testing.expect(t, !scale_limit_ok({64.00000000000001, 1}))
	testing.expect(t, !scale_limit_ok({1, 64.00000000000001}))
	testing.expect(t, !positive_finite(0) && !positive_finite(-1) && !positive_finite(nan) && !positive_finite(inf))
	testing.expect(t, positive_finite(1e-300))
}

@(test)
boundary_storage_plan :: proc(t: ^testing.T) {
	hdr, qs, ds, ss := size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot)
	p, ok := plan_storage(hdr, qs, ds, ss, 0, 0)
	testing.expect(t, ok && p.total >= hdr && p.total % 16 == 0)
	p, ok = plan_storage(hdr, qs, ds, ss, 3, 2)
	testing.expect(t, ok)
	offs := [7]int{p.quads, p.draws, p.slots, p.active, p.next, p.label_slot, p.staged}
	ends := [7]int{p.quads + 3 * qs, p.draws + 2 * ds, p.slots + 4 * ss, p.active + 16, p.next + 16, p.label_slot + 16, p.staged + 16}
	testing.expect(t, offs[0] >= hdr)
	for i in 0 ..< 7 {
		testing.expectf(t, offs[i] % 16 == 0, "region %d is not 16-aligned", i)
		limit := p.total
		if i < 6 {
			limit = offs[i + 1]
		}
		testing.expectf(t, ends[i] <= limit, "region %d overlaps the next", i)
	}
	testing.expect(t, p.total % 16 == 0)
	// The index holds four entries per label, after the staged list.
	entries, iok := index_capacity(2)
	testing.expect(t, iok && entries == 8)
	testing.expect(t, p.index % 16 == 0 && p.index >= ends[6] && p.index + entries * size_of(int) <= p.triangles)
	entries, iok = index_capacity(3)
	testing.expect(t, iok && entries == 16)
	entries, iok = index_capacity(0)
	testing.expect(t, iok && entries == 0)
	_, iok = index_capacity(max(int) / 4 + 1)
	testing.expect(t, !iok)
	_, iok = index_capacity(max(int) / 4) // the next power of two does not fit
	testing.expect(t, !iok)
	// Checked arithmetic: each overflow reports failure instead of a wrapped size.
	_, ok = plan_storage(hdr, qs, ds, ss, max(int), 0)
	testing.expect(t, !ok)
	_, ok = plan_storage(hdr, qs, ds, ss, 0, max(int)) // 2 * max_labels
	testing.expect(t, !ok)
	_, ok = plan_storage(hdr, qs, ds, ss, 0, max(int) / 2) // slot byte product
	testing.expect(t, !ok)
	_, ok = plan_storage(max(int), qs, ds, ss, 1, 1) // alignment addition
	testing.expect(t, !ok)
}

@(test)
boundary_extent_check :: proc(t: ^testing.T) {
	testing.expect_value(t, extent_check(0, 1, 1, 1), Error.Bad_Input)
	testing.expect_value(t, extent_check(1, 0, 1, 1), Error.Bad_Input)
	testing.expect_value(t, extent_check(1, 1, 1, 1), Error.None)
	testing.expect_value(t, extent_check(16384, 16384, 16384, 16384), Error.None)
	testing.expect_value(t, extent_check(16385, 1, 16385, 1), Error.Bad_Input)
	testing.expect_value(t, extent_check(1, 16385, 1, 16385), Error.Bad_Input)
	testing.expect_value(t, extent_check(max(NS.UInteger), 1, 1, 1), Error.Bad_Input)
	testing.expect_value(t, extent_check(1, max(NS.UInteger), 1, 1), Error.Bad_Input)
	testing.expect_value(t, extent_check(2, 1, 1, 1), Error.Metal)
	testing.expect_value(t, extent_check(1, 2, 1, 1), Error.Metal)
	testing.expect_value(t, extent_check(640, 480, 640, 481), Error.Metal)
}

@(test)
boundary_key_canonical :: proc(t: ^testing.T) {
	zero := f32(0)
	nz := -zero
	dz := f64(0)
	ndz := -dz
	testing.expect_value(t, transmute(u32)canon_f32(nz), u32(0))
	testing.expect_value(t, transmute(u64)canon_f64(ndz), u64(0))
	testing.expect_value(t, canon_f64(1.5), 1.5)
	a := Label{text = "a", family = "f", size_pt = 12, tint = {0, 0, 0, 1}, baseline = {1, 2}}
	b := Label{text = "a", family = "f", size_pt = 12, tint = {nz, nz, nz, 1}, baseline = {1, 2}}
	ka := key_of(a, {1, 1})
	kb := key_of(b, {ndz, 1}) // a different scale component spelled -0.0 is canonical too
	kc := key_of(b, {1, 1})
	testing.expect_value(t, ka.hash, kc.hash)
	testing.expect(t, key_equal(ka, kc))
	testing.expect(t, !key_equal(ka, kb)) // scale.x 0 differs from 1
	b.text = "b"
	testing.expect(t, !key_equal(ka, key_of(b, {1, 1})))
	b = a
	b.family = "g"
	testing.expect(t, !key_equal(ka, key_of(b, {1, 1})))
	b = a
	b.size_pt = 13
	testing.expect(t, !key_equal(ka, key_of(b, {1, 1})))
	b = a
	b.tint = {0, 0, 0, 0.5}
	testing.expect(t, !key_equal(ka, key_of(b, {1, 1})))
	testing.expect(t, !key_equal(ka, key_of(a, {2, 1})))
}
