#+build darwin
#+test
package gekko_surface

// Compares the production geometry helpers with the rows Lean evaluates from the audited
// surface/Geometry.lean (check.py passes the file path in SURFACE_GEOMETRY_ORACLE). The key
// sets are enumerated here independently of the Lean driver. An unset, unreadable, empty or
// malformed oracle fails, as do missing, duplicate or extra rows. Nothing here touches Metal,
// so each oracle test can run in isolation with no native read.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

EXPECT_EXTENT :: 12 * 12
EXPECT_RESIZE :: 2 * 8 * 8 * 8 * 8
EXPECT_COMPOSE :: 6 * 6 * 6 * 6 * 6 * 6
EXPECT_PROBE :: 33 * 33 + 5 * 5 * 8 * 8
EXPECT_RAW :: 7 * 7
EXPECT_TOTAL :: EXPECT_EXTENT + EXPECT_RESIZE + EXPECT_COMPOSE + EXPECT_PROBE + EXPECT_RAW

EXTENT_VALS :: [12]int{min(int), -1, 0, 1, 2, 3, 5, 257, 16383, 16384, 16385, max(int)}
SIZE_VALS :: [8]int{min(int), -1, 0, 1, 3, 16384, 16385, max(int)}
COMPOSE_VALS :: [6]int{-1, 0, 1, 3, 16384, 16385}
PROBE_BIG_DIMS :: [5]int{min(int), -1, 16384, 16385, max(int)}
PROBE_BIG_COORDS :: [8]int{min(int), -1, 0, 1, 16383, 16384, 16385, max(int)}
RAW_VALS :: [7]u64{0, 1, 16383, 16384, 16385, 9223372036854775808, 18446744073709551615}

Oracle_Row :: struct {
	val:  string,
	used: bool,
}

Oracle :: struct {
	t:        ^testing.T,
	data:     []byte,
	rows:     map[string]Oracle_Row,
	checked:  int,
	bad:      int,
	reported: int,
}

oracle_note :: proc(o: ^Oracle, what, key, want, got: string) {
	o.bad += 1
	if o.reported < 6 {
		o.reported += 1
		testing.expectf(o.t, false, "oracle mismatch: %s key=%q lean=%q odin=%q", what, key, want, got)
	}
}

// oracle_load fails the test on any unset, unreadable, empty or malformed oracle.
oracle_load :: proc(t: ^testing.T, o: ^Oracle) -> bool {
	o.t = t
	path := os.get_env_alloc("SURFACE_GEOMETRY_ORACLE", context.allocator)
	defer delete(path)
	if !testing.expect(t, len(path) > 0, "SURFACE_GEOMETRY_ORACLE is not set") {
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
		o.rows[key] = Oracle_Row{val = line[sep + 3:]}
	}
	return testing.expect(t, len(o.rows) > 0, "oracle has no rows")
}

oracle_destroy :: proc(o: ^Oracle) {
	delete(o.rows)
	delete(o.data)
	o^ = {}
}

// oracle_expect compares one production result with the Lean row of the same key.
oracle_expect :: proc(o: ^Oracle, key, got: string) {
	o.checked += 1
	row, found := &o.rows[key]
	if !found {
		oracle_note(o, "missing oracle key", key, "", got)
		return
	}
	if row.used {
		oracle_note(o, "key enumerated twice", key, row.val, got)
		return
	}
	row.used = true
	if row.val != got {
		oracle_note(o, "decision differs", key, row.val, got)
	}
}

// oracle_finish requires exactly `expected` Lean rows of `kind`, all consumed, no extras.
oracle_finish :: proc(o: ^Oracle, kind: string, expected: int) {
	testing.expect_value(o.t, o.checked, expected)
	prefix_len := len(kind) + 1
	in_file := 0
	for key, row in o.rows {
		if len(key) > prefix_len && key[:len(kind)] == kind && key[len(kind)] == ' ' {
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
oracle_extent :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	vals := EXTENT_VALS
	kb, vb: [128]u8
	for w in vals {
		for h in vals {
			key := fmt.bprintf(kb[:], "extent w=%d h=%d", w, h)
			got := fmt.bprintf(vb[:], "ok=%d", int(extent_valid(w, h)))
			oracle_expect(&o, key, got)
		}
	}
	oracle_finish(&o, "extent", EXPECT_EXTENT)
}

@(test)
oracle_resize :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	vals := SIZE_VALS
	kb, vb: [192]u8
	for live_n in 0 ..< 2 {
		live := live_n == 1
		for cw in vals {
			for ch in vals {
				for rw in vals {
					for rh in vals {
						key := fmt.bprintf(kb[:], "resize live=%d cw=%d ch=%d rw=%d rh=%d", live_n, cw, ch, rw, rh)
						got := fmt.bprintf(vb[:], "act=%d", int(resize_decision(live, {cw, ch}, {rw, rh})))
						oracle_expect(&o, key, got)
					}
				}
			}
		}
	}
	oracle_finish(&o, "resize", EXPECT_RESIZE)
}

@(test)
oracle_compose :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	vals := COMPOSE_VALS
	kb, vb: [192]u8
	for sw in vals {
		for sh in vals {
			for ww in vals {
				for wh in vals {
					for aw in vals {
						for ah in vals {
							key := fmt.bprintf(kb[:], "compose sw=%d sh=%d ww=%d wh=%d aw=%d ah=%d", sw, sh, ww, wh, aw, ah)
							got := fmt.bprintf(vb[:], "ok=%d", int(composition_valid({sw, sh}, {ww, wh}, {aw, ah})))
							oracle_expect(&o, key, got)
						}
					}
				}
			}
		}
	}
	oracle_finish(&o, "compose", EXPECT_COMPOSE)
}

// Pure helper only: x == w is exercised here with no native read.
@(test)
oracle_probe :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	kb, vb: [192]u8
	for w in 0 ..= 5 {
		for h in 0 ..= 5 {
			for x in -1 ..= w + 1 {
				for y in -1 ..= h + 1 {
					key := fmt.bprintf(kb[:], "probe w=%d h=%d x=%d y=%d", w, h, x, y)
					got := fmt.bprintf(vb[:], "ok=%d", int(probe_valid(w, h, x, y)))
					oracle_expect(&o, key, got)
				}
			}
		}
	}
	dims := PROBE_BIG_DIMS
	coords := PROBE_BIG_COORDS
	for w in dims {
		for h in dims {
			for x in coords {
				for y in coords {
					key := fmt.bprintf(kb[:], "probe w=%d h=%d x=%d y=%d", w, h, x, y)
					got := fmt.bprintf(vb[:], "ok=%d", int(probe_valid(w, h, x, y)))
					oracle_expect(&o, key, got)
				}
			}
		}
	}
	oracle_finish(&o, "probe", EXPECT_PROBE)
}

@(test)
oracle_raw :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	vals := RAW_VALS
	kb, vb: [128]u8
	for w in vals {
		for h in vals {
			key := fmt.bprintf(kb[:], "raw w=%d h=%d", w, h)
			got := fmt.bprintf(vb[:], "ok=%d", int(raw_extent_ok(NS.UInteger(w), NS.UInteger(h))))
			oracle_expect(&o, key, got)
		}
	}
	oracle_finish(&o, "raw", EXPECT_RAW)
}

// Every row of the oracle belongs to a known kind and the total is exact.
@(test)
oracle_complete :: proc(t: ^testing.T) {
	o: Oracle
	defer oracle_destroy(&o)
	if !oracle_load(t, &o) {
		return
	}
	testing.expect_value(t, len(o.rows), EXPECT_TOTAL)
	counts: [5]int
	kinds := [5]string{"extent", "resize", "compose", "probe", "raw"}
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
	testing.expect_value(t, counts, [5]int{EXPECT_EXTENT, EXPECT_RESIZE, EXPECT_COMPOSE, EXPECT_PROBE, EXPECT_RAW})
}

// Independent spot checks that do not read the oracle.
@(test)
geometry_spot :: proc(t: ^testing.T) {
	testing.expect(t, extent_valid(1, 1) && extent_valid(MAX_DIM, MAX_DIM) && extent_valid(257, 129))
	testing.expect(t, !extent_valid(0, 1) && !extent_valid(1, 0) && !extent_valid(MAX_DIM + 1, 1))
	testing.expect(t, !extent_valid(1, MAX_DIM + 1) && !extent_valid(-1, -1))
	testing.expect_value(t, resize_decision(false, {}, {3, 5}), Resize.Allocate)
	testing.expect_value(t, resize_decision(true, {3, 5}, {3, 5}), Resize.Reuse)
	testing.expect_value(t, resize_decision(true, {3, 5}, {5, 3}), Resize.Allocate)
	testing.expect_value(t, resize_decision(true, {3, 5}, {3, 6}), Resize.Allocate)
	testing.expect_value(t, resize_decision(true, {0, 0}, {0, 0}), Resize.Reject)
	testing.expect(t, composition_valid({3, 5}, {3, 5}, {3, 5}))
	testing.expect(t, !composition_valid({3, 5}, {3, 4}, {3, 5}))
	testing.expect(t, !composition_valid({3, 5}, {3, 5}, {3, 4}))
	testing.expect(t, !composition_valid({3, 5}, {4, 5}, {3, 5}))
	testing.expect(t, probe_valid(3, 5, 2, 4) && !probe_valid(3, 5, 3, 4) && !probe_valid(3, 5, 2, 5))
	testing.expect(t, !probe_valid(3, 5, -1, 0) && !probe_valid(3, 5, 0, -1) && !probe_valid(0, 0, 0, 0))
	testing.expect(t, raw_extent_ok(16384, 16384) && !raw_extent_ok(16385, 1) && !raw_extent_ok(1, max(NS.UInteger)))
}
