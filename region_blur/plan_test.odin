#+build darwin
#+test
#+vet !unused-imports
package gekko_region_blur

// Compares the production plan procedures with the rows Lean evaluates from the
// audited Plan.lean (REGION_BLUR_PLAN_ORACLE) and checks the weights. Keys are
// enumerated here independently of the Lean driver: a missing, duplicated or
// extra row fails and names the key.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

EXTENTS :: [7]int{1, 2, 3, 31, 64, 257, 16384}
FACTORS :: [6]int{1, 2, 4, 8, 16, 32}
HALVES :: [3]int{1, 13, 24}
CURRENTS :: [4]int{0, 64, 128, 16384}
NEEDS :: [7]int{1, 63, 64, 65, 16320, 16321, 16384}

@(private = "file")
unique_filter :: proc(values: []int, lo, hi: int, out: ^[8]int) -> int {
	// Keeps values with lo <= v <= hi, first occurrence only.
	n := 0
	for v in values {
		if v < lo || v > hi {
			continue
		}
		seen := false
		for o in out[:n] {
			if o == v {seen = true}
		}
		if !seen {
			out[n] = v
			n += 1
		}
	}
	return n
}

@(test)
plan_rows :: proc(t: ^testing.T) {
	path := os.get_env_alloc("REGION_BLUR_PLAN_ORACLE", context.temp_allocator)
	if !testing.expect(t, len(path) > 0, "REGION_BLUR_PLAN_ORACLE is not set") {return}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expectf(t, err == nil, "plan oracle %s is unreadable: %v", path, err) {return}
	rows := make(map[string]string, context.temp_allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" {continue}
		sep := strings.index(line, " | ")
		if !testing.expectf(t, strings.has_prefix(line, "ROW ") && sep > 4, "malformed row %q", line) {return}
		key := line[4:sep]
		if !testing.expectf(t, key not_in rows, "duplicate plan key %q", key) {return}
		rows[key] = line[sep + 3:]
	}
	checked, bad := 0, 0
	compare :: proc(t: ^testing.T, rows: ^map[string]string, key, got: string, checked, bad: ^int) {
		want, ok := rows[key]
		if !ok {
			bad^ += 1
			if bad^ <= 5 {testing.expectf(t, false, "missing plan key %q", key)}
			return
		}
		checked^ += 1
		if want != got {
			bad^ += 1
			if bad^ <= 5 {testing.expectf(t, false, "plan mismatch key=%q lean=%q odin=%q", key, want, got)}
		}
	}
	for e in EXTENTS {
		for f in FACTORS {
			for h in HALVES {
				starts, ends: [8]int
				candidates := [7]int{0, 1, f - 1, f, e / 2, e - 2, e - 1}
				n := unique_filter(candidates[:], 0, e - 1, &starts)
				for x0 in starts[:n] {
					tails := [5]int{x0 + 1, x0 + 2, x0 + f, e - 1, e}
					m := unique_filter(tails[:], x0 + 1, e, &ends)
					for x1 in ends[:m] {
						a := axis_plan(x0, x1, e, f, h)
						key := fmt.tprintf("axis e=%d f=%d h=%d x0=%d x1=%d", e, f, h, x0, x1)
						got := fmt.tprintf(
							"nlo=%d nhi=%d rlo=%d rhi=%d",
							a.need_lo,
							a.need_lo + a.need_n,
							a.run_lo,
							a.run_lo + a.run_n,
						)
						compare(t, &rows, key, got, &checked, &bad)
					}
				}
			}
		}
	}
	for cur in CURRENTS {
		for need in NEEDS {
			got := capacity_for({cur, cur}, {need, need})
			testing.expect_value(t, got.x, got.y)
			compare(
				t,
				&rows,
				fmt.tprintf("capacity cur=%d need=%d", cur, need),
				fmt.tprintf("cap=%d", got.x),
				&checked,
				&bad,
			)
		}
	}
	testing.expectf(t, bad == 0, "%d plan rows wrong or missing", bad)
	testing.expectf(t, len(rows) == checked, "plan oracle has %d rows, %d were expected", len(rows), checked)
	testing.expect(t, checked > 0)
}

@(test)
floor_and_factor_selection :: proc(t: ^testing.T) {
	testing.expect_value(t, floor_div(-1, 4), -1)
	testing.expect_value(t, floor_div(-4, 4), -1)
	testing.expect_value(t, floor_div(-5, 4), -2)
	testing.expect_value(t, floor_div(7, 4), 1)
	cases := [?]struct {r: f64, f: int} {
		{0.5, 1},
		{8, 1},
		{8.01, 2},
		{16, 2},
		{16.1, 4},
		{32.1, 8},
		{64.1, 16},
		{128.1, 32},
		{256, 32},
	}
	for c in cases {
		testing.expect_value(t, factor_for(c.r), c.f)
		h := half_taps(c.r, factor_for(c.r))
		testing.expect(t, h >= 1 && h <= MAX_HALF)
	}
	testing.expect_value(t, half_taps(8, 1), 24)
	testing.expect_value(t, half_taps(1e-9, 1), 1)
}

@(test)
weights_are_normalized :: proc(t: ^testing.T) {
	for radius in ([?]f64{1e-9, 1e-300, 0.25, 0.5, 3, 8, 8.01, 12, 40, 81, 256}) {
		f := factor_for(radius)
		h := half_taps(radius, f)
		w := weights(radius, f, h)
		sum := f64(0)
		for k in -h ..= h {
			a := abs(k)
			v := f64(w[a / 4][a % 4])
			testing.expect(t, !math.is_nan(v) && v >= 0)
			sum += v
		}
		testing.expectf(t, math.abs(sum - 1) < 1e-6, "radius %v sums to %v", radius, sum)
	}
	w := weights(1e-9, 1, 1)
	testing.expect_value(t, w[0][0], f32(1))
	testing.expect_value(t, w[0][1], f32(0))
}
