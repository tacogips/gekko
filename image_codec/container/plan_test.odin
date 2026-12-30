#+test
package gekko_image_container

// Compares plan.odin with the rows Lean prints from Plan.lean. The keys are
// enumerated here independently of PlanDriver.lean.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
plan_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	path := os.get_env("IMAGE_CODEC_PLAN_ORACLE", context.allocator)
	if !testing.expect(t, path != "", "IMAGE_CODEC_PLAN_ORACLE is not set; run mise run verify:image-codec") {
		return
	}
	text, read_err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_err == nil, "cannot read the Lean rows") {
		return
	}
	rows := make(map[string]string)
	lines := string(text)
	for line in strings.split_lines_iterator(&lines) {
		key, _, value := strings.partition(strings.trim_prefix(line, "ROW "), " | ")
		testing.expectf(t, key not_in rows, "duplicate plan key %q", key)
		rows[key] = value
	}
	total := len(rows)

	check :: proc(t: ^testing.T, rows: ^map[string]string, key, got: string) {
		want, ok := rows[key]
		if !testing.expectf(t, ok, "missing plan key %q", key) {
			return
		}
		testing.expectf(t, got == want, "%s: got %q want %q", key, got, want)
		delete_key(rows, key)
	}

	for len_ in ([?]u64{0, 1, 12, 100}) {
		for at in ([?]u64{0, 1, 11, 12, 100, 101}) {
			for n in ([?]u64{0, 1, 12, 88, 4294967295}) {
				check(t, &rows, fmt.aprintf("range len=%d at=%d n=%d", len_, at, n), fmt.aprintf("ok=%v", range_ok(len_, at, n)))
			}
		}
	}
	axes := [?]u32{0, 1, 2048, 8192, 32768, 32769}
	for w in axes {
		for h in axes {
			check(t, &rows, fmt.aprintf("pixels w=%d h=%d", w, h), fmt.aprintf("ok=%v", pixels_ok(w, h, MAX_AXIS, MAX_PIXELS)))
		}
	}
	sources := [?][2]u32{{1, 1}, {2, 1}, {3, 7}, {4000, 3000}, {32768, 1}, {1, 32768}}
	boxes := [?][2]u32{{1, 1}, {2, 2}, {280, 1024}, {1120, 1120}, {32768, 32768}}
	targets := [?][2]u32{{1, 1}, {2, 2}, {32, 24}, {100, 100}, {160, 120}}
	for s in sources {
		for b in boxes {
			w, h := fit_box(s.x, s.y, b.x, b.y)
			check(t, &rows, fmt.aprintf("fit w=%d h=%d bw=%d bh=%d", s.x, s.y, b.x, b.y), fmt.aprintf("rw=%d rh=%d", w, h))
		}
	}
	for s in sources {
		for g in targets {
			check(t, &rows, fmt.aprintf("edge d=%d e=%d w=%d h=%d", s.x, s.y, g.x, g.y), fmt.aprintf("edge=%d", thumbnail_edge(s.x, s.y, g.x, g.y)))
		}
	}
	for w in ([?]u32{1, 2, 3, 31, 32, 33, 32768}) {
		for bpp in ([?]u32{1, 4, 8, 16, 24, 32}) {
			check(t, &rows, fmt.aprintf("stride w=%d bpp=%d", w, bpp), fmt.aprintf("stride=%d", bmp_stride(w, bpp)))
		}
	}
	testing.expectf(t, len(rows) == 0, "%d extra plan keys of %d", len(rows), total)
}

@(test)
output_sizes :: proc(t: ^testing.T) {
	Case :: struct {
		o:    u8,
		size: Size,
		want: [2]u32,
	}
	for c in ([?]Case {
		{1, nil, {40, 30}},
		{4, nil, {40, 30}},
		{5, nil, {30, 40}},
		{8, nil, {30, 40}},
		{6, Fit{100, 20}, {15, 20}},
		{6, Exact{7, 9}, {7, 9}},
	}) {
		w, h := output_size(40, 30, c.o, c.size)
		testing.expect_value(t, [2]u32{w, h}, c.want)
	}
}
