#+build darwin
#+test
package surface_region_tests

// Production placement against the rows Lean prints from Placement.lean (SURFACE_REGION_ROWS).
// The keys are enumerated here, not read from the file.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import gpu "../../gpu"
import "../../surface/placement"

PLACEMENT_ROWS :: 4 * 161 + 12 * 12 + 6 * 6 * 4 * 4

@(test)
placement_rows :: proc(t: ^testing.T) {
	path := os.get_env_alloc("SURFACE_REGION_ROWS", context.allocator)
	if !testing.expect(t, path != "", "SURFACE_REGION_ROWS is required") {return}
	defer delete(path)
	data, err := os.read_entire_file(path, context.allocator)
	defer delete(data)
	if !testing.expectf(t, err == nil && len(data) > 0, "no Lean rows at %q: %v", path, err) {return}
	rows: map[string]string
	defer delete(rows)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		sep := strings.index(line, " | ")
		if !testing.expectf(t, strings.has_prefix(line, "ROW ") && sep > 4, "malformed row %q", line) {return}
		key := line[4:sep]
		_, duplicate := rows[key]
		if !testing.expectf(t, !duplicate, "duplicate row %q", key) {return}
		rows[key] = line[sep + 3:]
		if _, stored := rows[key]; !testing.expect(t, stored, "could not store Lean row") {return}
	}
	testing.expect_value(t, len(rows), PLACEMENT_ROWS)

	compare :: proc(t: ^testing.T, rows: map[string]string, key, got: string) {
		want, found := rows[key]
		testing.expectf(t, found && want == got, "placement row %q: Lean %q, Odin %q", key, want, got)
	}
	kb, vb: [96]u8
	for b in ([?]int{1, 2, 4, 8}) {
		for a in -80 ..= 80 {
			// 64 points on 64 pixels: a / b is exact in f64.
			px, ok := placement.snap(f64(a) / f64(b), 64, 64)
			testing.expect(t, ok)
			compare(t, rows, fmt.bprintf(kb[:], "snap a=%d b=%d", a, b), fmt.bprintf(vb[:], "px=%d", px))
			testing.expect_value(t, clamp(px, 0, 64), gpu.edge_to_pixel(f64(a) / f64(b), 64, 64))
		}
	}
	for d in 0 ..< 12 {
		for s in 0 ..< 12 {
			compare(t, rows, fmt.bprintf(kb[:], "exact d=%d s=%d", d, s), fmt.bprintf(vb[:], "ok=%d", int(placement.exact(d, s))))
		}
	}
	for l in ([?]int{-3, 0, 1, 2, 5, 8}) {
		for r in ([?]int{-3, 0, 1, 2, 5, 8}) {
			for cl in ([?]int{0, 1, 4, 8}) {
				for cr in ([?]int{0, 1, 4, 8}) {
					c := placement.cover({l, r}, {cl, cr})
					compare(t, rows, fmt.bprintf(kb[:], "cover l=%d r=%d cl=%d cr=%d", l, r, cl, cr), fmt.bprintf(vb[:], "lo=%d hi=%d", c.lo, c.hi))
				}
			}
		}
	}
	for v in ([?]f64{transmute(f64)u64(0x7ff8000000000000), transmute(f64)u64(0x7ff0000000000000), 1e300, -1e300, placement.EDGE_LIMIT + 0.25, -placement.EDGE_LIMIT - 0.25}) {
		_, ok := placement.snap(v, 64, 64)
		testing.expectf(t, !ok, "snap accepted %v", v)
	}
	for v in ([?]f64{placement.EDGE_LIMIT, -placement.EDGE_LIMIT}) {
		px, ok := placement.snap(v, 64, 64)
		testing.expect(t, ok && px == int(v))
	}
}
