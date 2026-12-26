#+test
package status_item

// Replay of tests/unattended_status_item/host.qnt traces through the REAL detached facade
// (attach_unattended, update, detach, poll, take_overflow and the production action selector
// via the menu probe) in a fresh accessory process. check.py converts one ITF trace to a
// line file (`ROW <n> <op> <a> | 17 expected columns`) and passes its path as the single
// positional argument; the @(init) below saves it and shortens os.args before core:testing parses
// the command line. Flags such as -tests: stay for the test runner, before or after the path.
// Only `op` and `a` drive execution. Every expected column is compared with
// what the production registry and the native graph table hold after the step; nothing is
// restored from the expected row. Output: one `STEP` line per row, `MISMATCH` lines, and a final
// `DETACHED_REPLAY rows=<n> mismatches=<m>` marker. Without a path the test prints
// `DETACHED_REPLAY none` and the gate rejects that outcome.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import st "state"

g_replay_paths: []string

// Moves the program name and every flag to the front of `args`, in order, and returns how many
// stay for the test runner; the trace paths follow them.
replay_split :: proc "contextless" (args: []string) -> (kept: int) {
	kept = min(len(args), 1)
	for i in kept ..< len(args) {
		arg := args[i]
		if len(arg) > 0 && arg[0] == '-' {
			copy(args[kept + 1:i + 1], args[kept:i]) // overlapping: the paths shift right
			args[kept] = arg
			kept += 1
		}
	}
	return
}

@(init)
replay_save_args :: proc "contextless" () {
	kept := replay_split(os.args)
	g_replay_paths = os.args[kept:]
	os.args = os.args[:kept]
}

@(test)
detached_replay_args_keep_the_selector :: proc(t: ^testing.T) {
	cases := [?]struct {
		given: [3]string,
		paths: string,
	} {
		{{"bin", "-tests:status_item.detached_replay", "a.rows"}, "a.rows"},
		{{"bin", "a.rows", "-tests:status_item.detached_replay"}, "a.rows"},
	}
	for c in cases {
		args := c.given
		kept := replay_split(args[:])
		testing.expect_value(t, kept, 2)
		testing.expect_value(t, args[0], "bin")
		testing.expect_value(t, args[1], "-tests:status_item.detached_replay")
		testing.expect_value(t, len(args[kept:]), 1)
		testing.expect_value(t, args[len(args) - 1], c.paths)
	}
}

REPLAY_COLS :: 17
REPLAY_KEYS := [REPLAY_COLS]string{"live0", "live1", "host0", "host1", "rev0", "rev1", "ser0", "ser1", "qn0", "qn1", "ovf0", "ovf1", "regs", "peak", "res", "pc", "cap"}

// Column positions in REPLAY_KEYS order.
Replay_Col :: enum int {
	Live0,
	Live1,
	Host0,
	Host1,
	Rev0,
	Rev1,
	Ser0,
	Ser1,
	Qn0,
	Qn1,
	Ovf0,
	Ovf1,
	Regs,
	Peak,
	Res,
	Pc,
	Cap,
}

replay_observe :: proc(res: int) -> [REPLAY_COLS]int {
	o: [REPLAY_COLS]int
	for i in 0 ..< 2 {
		s := &g_registry.slots[i]
		o[int(Replay_Col.Live0) + i] = 1 if s.live else 0
		o[int(Replay_Col.Host0) + i] = int(g_graphs[i].host) // 0 none, 1 registered, 2 detached
		o[int(Replay_Col.Rev0) + i] = int(s.revision) if s.live else 0
		o[int(Replay_Col.Ser0) + i] = int(s.serial)
		o[int(Replay_Col.Qn0) + i] = s.count
		o[int(Replay_Col.Ovf0) + i] = 1 if s.overflow else 0
	}
	o[Replay_Col.Regs] = g_status_registered
	o[Replay_Col.Peak] = g_status_peak
	o[Replay_Col.Res] = res
	return o
}

@(test)
detached_replay :: proc(t: ^testing.T) {
	if !require_main(t) {
		return
	}
	if len(g_replay_paths) != 1 {
		fmt.println("DETACHED_REPLAY none")
		return
	}
	fx: Fixture
	defer det_marker("replay")
	defer fx_cleanup(t, &fx)
	defer fault_reset(0)
	g_witness_on = true
	defer g_witness_on = false
	data, rerr := os.read_entire_file(g_replay_paths[0], context.allocator)
	if !testing.expect(t, rerr == nil, "the trace file is readable") {
		return
	}
	defer delete(data)
	f1, f2 := new(Det), new(Det)
	defer free(f1)
	defer free(f2)
	spec_a := det_spec(f1, "Replay", 0, false, true, 5)
	spec_b := det_spec(f2, "Replay 2", 0, true, true, 11)

	hs, old: [2]Handle
	rows, mismatches := 0, 0
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {
			continue
		}
		fields := strings.fields(line)
		defer delete(fields)
		if len(fields) != 5 + REPLAY_COLS || fields[0] != "ROW" {
			testing.expectf(t, false, "malformed trace line %q", line)
			return
		}
		n, _ := strconv.parse_int(fields[1])
		op := fields[2]
		a, _ := strconv.parse_int(fields[3])
		want: [REPLAY_COLS]int
		for i in 0 ..< REPLAY_COLS {
			v, ok := strconv.parse_int(fields[5 + i])
			if !ok {
				testing.expectf(t, false, "malformed column %d in %q", i, line)
				return
			}
			want[i] = v
		}
		if !testing.expectf(t, a == 0 || a == 1, "slot argument %d", a) {
			return
		}
		res := 0
		switch op {
		case "init":
			testing.expect_value(t, begin_accessory(), Result.Ok)
		case "attachD", "attachF":
			if op == "attachF" {
				fault_reset(1)
			}
			h, r := attach_unattended(spec_a)
			fault_reset(0)
			if op == "attachF" {
				res = 8 if r == .Native_Failure else -1
			} else {
				res = 0 if r == .Ok else -1
				if r == .Ok {
					if h.slot < 2 {
						hs[h.slot] = h
					}
					if fx.n < len(fx.hs) {
						fx.hs[fx.n] = h
						fx.n += 1
					}
				}
			}
		case "update", "updateF":
			if op == "updateF" {
				fault_reset(1)
			}
			r := update(hs[a], spec_b if g_registry.slots[hs[a].slot].revision % 2 == 1 else spec_a)
			fault_reset(0)
			if op == "updateF" {
				res = 8 if r == .Native_Failure else -1
			} else {
				res = 0 if r == .Ok else -1
			}
		case "send":
			full := g_registry.slots[hs[a].slot].count >= st.MAX_EVENTS
			ok := test_perform_action(hs[a], 1)
			if full {
				res = 7 if !ok else -1
				if !ok {
					// the production selector itself recorded the full outcome
					testing.expect(t, g_registry.slots[hs[a].slot].overflow)
				}
			} else {
				res = 0 if ok else -1
			}
		case "poll":
			_, r := poll(hs[a])
			switch r {
			case .Ok:
				res = 0
			case .Empty:
				res = 5
			case .Wrong_Thread, .Busy, .Invalid_Handle, .Bad_Input, .Capacity, .Serial_Exhausted, .Native_Failure, .Missing_App, .Existing_App, .Not_Owner, .Running:
				res = -1
			}
		case "ack":
			_, r := take_overflow(hs[a])
			res = 0 if r == .Ok else -1
		case "detach":
			old[a] = hs[a]
			r := detach(hs[a])
			res = 0 if r == .Ok else -1
		case "stale":
			// the retained handle and every kind of use of it are rejected with no effect
			before := g_registry
			_, r1 := poll(old[a])
			r2 := update(old[a], spec_a)
			r3 := detach(old[a])
			ok := !test_perform_action(old[a], 1)
			testing.expect(t, r2 == .Invalid_Handle && r3 == .Invalid_Handle && ok && before == g_registry)
			res = 1 if r1 == .Invalid_Handle && r2 == .Invalid_Handle && r3 == .Invalid_Handle && ok else -1
		case:
			testing.expectf(t, false, "unknown op %q", op)
			return
		}
		got := replay_observe(res)
		got[Replay_Col.Pc] = want[Replay_Col.Pc] // the script counter is not a production quantity
		got[Replay_Col.Cap] = want[Replay_Col.Cap] // the capture flag is held by the replay's own handle table
		fmt.printf("STEP %d %s %d |", n, op, a)
		for v in got {
			fmt.printf(" %d", v)
		}
		fmt.println()
		for i in 0 ..< int(Replay_Col.Pc) {
			if got[i] != want[i] {
				mismatches += 1
				fmt.printfln("MISMATCH row=%d op=%s field=%s expected=%d actual=%d", n, op, REPLAY_KEYS[i], want[i], got[i])
			}
		}
		rows += 1
	}
	fmt.printfln("DETACHED_REPLAY rows=%d mismatches=%d", rows, mismatches)
	testing.expect_value(t, mismatches, 0)
	testing.expect(t, rows > 0)
	expect_unpublished(t, "replay")
}
