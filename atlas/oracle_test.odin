#+build darwin
#+test
#+vet !unused-imports
package gekko_atlas

// Compares the production decisions with the rows Lean evaluates from the audited
// atlas/Atlas.lean. check.py writes the input manifest (ATLAS_CASES: `id kind ints...`, one case
// per line, ids contiguous from zero), runs the Lean driver on it, validates its strict JSON
// Lines and publishes the file as ATLAS_ORACLE. This file runs the production procedures on the
// SAME manifest inputs independently, compares each canonical result line with the oracle line
// of the same id byte for byte, and writes its actual lines to ATLAS_ACTUALS/<test>.jsonl for
// check.py's own strict comparison. An unset variable, unreadable file, bad count, missing,
// unexpected or divergent row fails. Addresses in upload rows are numeric inputs of the pure
// checked helper only and are never dereferenced. Batch rows drive the real public operations on
// real Metal with the capture hooks, and the events are mapped to the same event tuples.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	Cases :: struct {
		lines:  []string, // one manifest line per id
		oracle: []string, // one oracle line per id, then the terminal row
		data:   [2][]byte,
	}

	env_path :: proc(t: ^testing.T, name: string) -> (string, bool) {
		path := os.get_env_alloc(name, context.allocator)
		if !testing.expectf(t, len(path) > 0 && strings.has_prefix(path, "/"), "%s is not set to an absolute path", name) {
			delete(path)
			return "", false
		}
		return path, true
	}

	cases_load :: proc(t: ^testing.T, c: ^Cases) -> bool {
		cpath := env_path(t, "ATLAS_CASES") or_return
		defer delete(cpath)
		opath := env_path(t, "ATLAS_ORACLE") or_return
		defer delete(opath)
		cdata, cerr := os.read_entire_file(cpath, context.allocator)
		if !testing.expectf(t, cerr == nil && len(cdata) > 0, "cases unreadable or empty: %v", cerr) {
			return false
		}
		odata, oerr := os.read_entire_file(opath, context.allocator)
		if !testing.expectf(t, oerr == nil && len(odata) > 0, "oracle unreadable or empty: %v", oerr) {
			delete(cdata)
			return false
		}
		c.data = {cdata, odata}
		c.lines = split_nonempty(string(cdata))
		c.oracle = split_nonempty(string(odata))
		n := len(c.lines)
		if !testing.expectf(t, n > 0 && len(c.oracle) == n + 1, "oracle has %d lines for %d cases", len(c.oracle), n) {
			return false
		}
		terminal := fmt.aprintf("{{\"v\":1,\"end\":true,\"count\":%d}}", n)
		defer delete(terminal)
		return testing.expectf(t, c.oracle[n] == terminal, "terminal row %q, want %q", c.oracle[n], terminal)
	}

	cases_free :: proc(c: ^Cases) {
		delete(c.lines)
		delete(c.oracle)
		delete(c.data[0])
		delete(c.data[1])
		c^ = {}
	}

	split_nonempty :: proc(text: string) -> []string {
		out: [dynamic]string
		rest := text
		for line in strings.split_lines_iterator(&rest) {
			if len(strings.trim_space(line)) > 0 {
				append(&out, line)
			}
		}
		return out[:]
	}

	// Case is one parsed manifest line.
	Case :: struct {
		id:     int,
		kind:   string,
		fields: [dynamic]i64,
		big:    u64, // the last field read as unsigned (the address of an upload row)
	}

	case_parse :: proc(t: ^testing.T, line: string, index: int, cs: ^Case) -> bool {
		parts := strings.fields(line)
		defer delete(parts)
		if !testing.expectf(t, len(parts) >= 2, "malformed manifest row %q", line) {
			return false
		}
		id, ok := strconv.parse_int(parts[0], 10)
		if !testing.expectf(t, ok && id == index, "manifest id %q at index %d", parts[0], index) {
			return false
		}
		cs.id, cs.kind = id, parts[1]
		for p in parts[2:] {
			if len(p) > 0 && p[0] != '-' {
				if u, uok := strconv.parse_u64(p, 10); uok {
					cs.big = u
				}
			}
			v, vok := strconv.parse_i64(p, 10)
			if !vok {
				v = max(i64) // an unsigned value above i64: only the address field may carry it
			}
			append(&cs.fields, v)
		}
		return true
	}

	row_prefix :: proc(id: int, kind, body: string) -> string {
		return fmt.aprintf("{{\"v\":1,\"id\":%d,\"kind\":\"%s\",%s}}", id, kind, body)
	}

	// write_actuals publishes the actual rows of one test for check.py's strict comparison.
	write_actuals :: proc(t: ^testing.T, name: string, rows: []string) {
		dir, ok := env_path(t, "ATLAS_ACTUALS")
		if !ok {
			return
		}
		defer delete(dir)
		b: strings.Builder
		defer strings.builder_destroy(&b)
		for r in rows {
			strings.write_string(&b, r)
			strings.write_byte(&b, '\n')
		}
		path := fmt.aprintf("%s/%s.jsonl", dir, name)
		defer delete(path)
		err := os.write_entire_file(path, transmute([]byte)strings.to_string(b))
		testing.expectf(t, err == nil, "cannot write actuals %s: %v", path, err)
	}

	free_rows :: proc(rows: ^[dynamic]string) {
		for r in rows {
			delete(r)
		}
		delete(rows^)
	}

	Handler :: proc(t: ^testing.T, cs: ^Case, ctx: rawptr) -> (body: string, ok: bool)

	// run_kinds runs every manifest case of the given kinds through `handle`, compares with the
	// oracle line of the same id and publishes the actuals. At least one case must exist.
	run_kinds :: proc(t: ^testing.T, name: string, kinds: []string, handle: Handler, ctx: rawptr) {
		c: Cases
		if !cases_load(t, &c) {
			cases_free(&c)
			return
		}
		defer cases_free(&c)
		rows: [dynamic]string
		defer free_rows(&rows)
		for line, i in c.lines {
			cs: Case
			defer delete(cs.fields)
			if !case_parse(t, line, i, &cs) {
				return
			}
			wanted := false
			for k in kinds {
				wanted ||= k == cs.kind
			}
			if !wanted {
				continue
			}
			body, ok := handle(t, &cs, ctx)
			if !ok {
				return
			}
			row := row_prefix(cs.id, cs.kind, body)
			delete(body)
			append(&rows, row)
			testing.expectf(t, row == c.oracle[i], "oracle mismatch id=%d lean=%q odin=%q", cs.id, c.oracle[i], row)
		}
		testing.expectf(t, len(rows) > 0, "%s: the manifest has no %v cases", name, kinds)
		write_actuals(t, name, rows[:])
	}

	// ---- handlers --------------------------------------------------------------------------------------

	want_fields :: proc(t: ^testing.T, cs: ^Case, n: int) -> bool {
		return testing.expectf(t, len(cs.fields) == n, "id %d kind %s: %d fields, want %d", cs.id, cs.kind, len(cs.fields), n)
	}

	handle_upload :: proc(t: ^testing.T, cs: ^Case, _: rawptr) -> (string, bool) {
		if !want_fields(t, cs, 11) {
			return "", false
		}
		f := cs.fields
		// The base address is the last field; it is read as unsigned from the manifest text.
		span, err := upload_check(int(f[0]), int(f[1]), int(f[2]), int(f[3]), int(f[4]), int(f[5]), int(f[6]), int(f[7]), int(f[8]), f[9] == 1, uintptr(cs.big))
		return fmt.aprintf("\"err\":%d,\"span\":%d", int(err), span), true
	}

	handle_draw :: proc(t: ^testing.T, cs: ^Case, _: rawptr) -> (string, bool) {
		if !want_fields(t, cs, 14) {
			return "", false
		}
		f := cs.fields
		d := Draw {
			page    = 0,
			atlas   = {i32(f[2]), i32(f[3])},
			size    = {i32(f[4]), i32(f[5])},
			origin  = {i32(f[6]), i32(f[7])},
			scissor = {u32(f[8]), u32(f[9]), u32(f[10]), u32(f[11])},
		}
		err := draw_geometry(int(f[0]), int(f[1]), d, int(f[12]), int(f[13]))
		return fmt.aprintf("\"err\":%d", int(err)), true
	}

	handle_verify :: proc(t: ^testing.T, cs: ^Case, _: rawptr) -> (string, bool) {
		if !want_fields(t, cs, 15) {
			return "", false
		}
		f := cs.fields
		facts := Facts {
			device_same  = f[0] == 1,
			type_2d      = f[1] == 1,
			format_ok    = f[2] == 1,
			w            = uint(f[3]),
			h            = uint(f[4]),
			depth        = uint(f[7]),
			levels       = uint(f[8]),
			samples      = uint(f[9]),
			array_length = uint(f[10]),
			shader_read  = f[11] == 1,
			unified      = f[12] == 1,
			storage      = int(f[13]),
			fb_only      = f[14] == 1,
		}
		ok := facts_ok(facts, int(f[5]), int(f[6]))
		return fmt.aprintf("\"ok\":%d", 1 if ok else 0), true
	}

	handle_target :: proc(t: ^testing.T, cs: ^Case, _: rawptr) -> (string, bool) {
		if !want_fields(t, cs, 3) {
			return "", false
		}
		f := cs.fields
		ok := target_native_ok(uint(f[0]), uint(f[1]), f[2] == 1)
		return fmt.aprintf("\"ok\":%d", 1 if ok else 0), true
	}

	handle_flush :: proc(t: ^testing.T, cs: ^Case, _: rawptr) -> (string, bool) {
		if !want_fields(t, cs, 3) {
			return "", false
		}
		f := cs.fields
		return fmt.aprintf("\"flush\":%d", 1 if batch_flush(int(f[0]), u32(f[1]), u32(f[2])) else 0), true
	}

	// ---- batch rows on real Metal -----------------------------------------------------------------------

	scissor_id :: proc(l, t, w, h: int) -> int {
		scissors := SCISSORS
		for s, i in scissors {
			if int(s[0]) == l && int(s[1]) == t && int(s[2] - s[0]) == w && int(s[3] - s[1]) == h {
				return i
			}
		}
		return -1
	}

	// events_to_tuples maps the captured encoder calls to the Lean event tuples (kind, a, b, c).
	//
	// It also verifies what the tuples cannot show: every uploaded constants block is followed by
	// exactly its records, whose live origin, size, atlas and scissor fields equal the input draws
	// in order, and every texture bind carries the real native page pointer that matches both the
	// page index and the page of the draws it serves.
	events_to_tuples :: proc(t: ^testing.T, g: ^Rig, draws: []Draw, out: ^strings.Builder) -> bool {
		first := true
		rec_idx, pending, batch_start := 0, 0, 0
		for i in 0 ..< g.h.n {
			e := g.events[i]
			k, a, b, c: i64
			switch Ev(e.kind) {
			case .Replace:
				continue
			case .Record:
				if !testing.expectf(t, pending > 0 && rec_idx < len(draws), "record event outside a constants upload (pending %d, index %d)", pending, rec_idx) {
					return false
				}
				d := draws[rec_idx]
				same :=
					e.v[0] == i64(d.origin.x) && e.v[1] == i64(d.origin.y) && e.v[2] == i64(d.size.x) && e.v[3] == i64(d.size.y) &&
					e.v[4] == i64(d.atlas.x) && e.v[5] == i64(d.atlas.y) && e.v[6] == i64(d.scissor[0]) &&
					e.v[7] == i64(d.scissor[1]) && e.v[8] == i64(d.scissor[2]) && e.v[9] == i64(d.scissor[3])
				if !testing.expectf(t, same, "captured record %d is %v, input draw is %v", rec_idx, e.v[:10], d) {
					return false
				}
				rec_idx += 1
				pending -= 1
				continue
			case .Pipeline:
				k = 1
			case .Constants:
				if !testing.expectf(t, pending == 0, "constants upload before the previous records were captured") {
					return false
				}
				k, a, b = 2, e.v[0], e.v[1]
				batch_start = rec_idx
				pending = int(e.v[0])
			case .Texture:
				k, a = 3, e.v[0]
				found := -1
				for p in 0 ..< len(g.pages) {
					if e.ptr != nil && e.ptr == rawptr(g.pages[p].tex) {
						found = p
					}
				}
				if !testing.expectf(t, found == int(e.v[0]) && batch_start < len(draws) && int(draws[batch_start].page) == found, "texture bind pointer maps to page %d, event says %d, batch starts at record %d of %d", found, e.v[0], batch_start, len(draws)) {
					return false
				}
			case .Scissor:
				id := scissor_id(int(e.v[0]), int(e.v[1]), int(e.v[2]), int(e.v[3]))
				if !testing.expectf(t, id >= 0, "unknown scissor in capture: %v", e.v[:4]) {
					return false
				}
				k, a = 4, i64(id)
			case .Draw:
				switch e.v[4] {
				case 1:
					k, b = 5, e.v[2]
					if !testing.expect(t, e.v[0] == 0 && e.v[1] == 4 && e.v[3] == 0, "uniform draw arguments") {
						return false
					}
				case 0:
					k, a, b = 6, e.v[0], 1
					if !testing.expect(t, e.v[1] == 4 && e.v[2] == 1 && e.v[3] == 0, "single strip arguments") {
						return false
					}
				case 2:
					k, b, c = 7, e.v[2], e.v[3]
					if !testing.expect(t, e.v[0] == 0 && e.v[1] == 4, "base-instance strip arguments") {
						return false
					}
				case:
					testing.expectf(t, false, "unknown draw overload %d", e.v[4])
					return false
				}
			case .Restore:
				k = 8
			}
			if !first {
				strings.write_string(out, ",")
			}
			first = false
			fmt.sbprintf(out, "[%d,%d,%d,%d]", k, a, b, c)
		}
		return testing.expectf(t, pending == 0 && rec_idx == len(draws), "captured %d records with %d pending, input has %d", rec_idx, pending, len(draws))
	}

	Batch_Ctx :: struct {
		g: ^Rig,
	}

	handle_batch :: proc(t: ^testing.T, cs: ^Case, ctx: rawptr) -> (string, bool) {
		g := (^Batch_Ctx)(ctx).g
		n := int(cs.fields[0])
		if !testing.expectf(t, len(cs.fields) == 1 + 2 * n, "id %d: batch field count", cs.id) {
			return "", false
		}
		draws: [dynamic]Draw
		defer delete(draws)
		scissors := SCISSORS
		for i in 0 ..< n {
			page, sc := int(cs.fields[1 + 2 * i]), int(cs.fields[2 + 2 * i])
			if !testing.expectf(t, page >= 0 && page < 3 && sc >= 0 && sc < len(scissors), "id %d: page %d scissor %d", cs.id, page, sc) {
				return "", false
			}
			append(&draws, Draw{page = u32(page), atlas = {0, 0}, size = {4, 4}, origin = {i32(i % 8), i32((i / 8) % 8)}, scissor = scissors[sc]})
		}
		capture_reset(g)
		spans := [1][2]int{{0, n}}
		stats, ok := run_span(t, g, draws[:], spans[:])
		if !ok {
			return "", false
		}
		b: strings.Builder
		defer strings.builder_destroy(&b)
		if !events_to_tuples(t, g, draws[:], &b) {
			return "", false
		}
		body := fmt.aprintf(
			"\"events\":[%s],\"stats\":[%d,%d,%d,%d,%d,%d,%d,%d,%d,%d]",
			strings.to_string(b),
			stats.draws, stats.flushes, stats.page_switches, stats.scissor_sets, stats.pipeline_binds,
			stats.texture_binds, stats.constant_bytes, stats.draw_calls, stats.instances, stats.restores,
		)
		return body, true
	}

	// ---- tests -----------------------------------------------------------------------------------------

	@(test)
	oracle_upload_tail :: proc(t: ^testing.T) {
		run_kinds(t, "upload", {"upload"}, handle_upload, nil)
	}

	@(test)
	oracle_draw :: proc(t: ^testing.T) {
		run_kinds(t, "draw", {"draw"}, handle_draw, nil)
	}

	@(test)
	oracle_native_facts :: proc(t: ^testing.T) {
		run_kinds(t, "verify", {"verify"}, handle_verify, nil)
		run_kinds(t, "target", {"target"}, handle_target, nil)
	}

	@(test)
	oracle_flush :: proc(t: ^testing.T) {
		run_kinds(t, "flush", {"flush"}, handle_flush, nil)
	}

	@(test)
	oracle_batch :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		ctx := Batch_Ctx{&g}
		run_kinds(t, "batch", {"batch"}, handle_batch, &ctx)
	}
}
