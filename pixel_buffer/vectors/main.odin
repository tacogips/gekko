package main

// Differential vector runner for the production decisions in pixel_buffer/decisions. It reads
// the same key rows that pixel_buffer/Decisions.lean reads and prints the same ordered rows,
// computed by the very procedures the importer calls. check.py compares the two outputs
// byte for byte and checks the layout rows against an independent Python oracle.
//
//   vectors --keys KEYS      print one row per key to stdout
//
// Key rows are tab separated canonical unsigned decimals (no sign, no leading zeros):
//   L fourcc planar planes w h ext pitch size surface policy
//   T op ident reent owner last cap capArg ready failAt srcNil layStatus layPath afail part
//     dfail cmd tOwner tGen tSlot p0 g0 a0 p1 g1 a1
// Exit codes: 0 success, 3 decode rejection, 1 execution failure, 2 usage.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import dec "../decisions"

L_KEY :: 10
T_KEY :: 25

canonical :: proc(s: string) -> (n: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
	}
	if len(s) > 1 && s[0] == '0' {return 0, false}
	return strconv.parse_u64_of_base(s, 10)
}

reject :: proc(format: string, args: ..any) -> int {
	fmt.eprintfln("ITF decode error: %s", fmt.tprintf(format, ..args))
	return 3
}

join :: proc(b: ^strings.Builder, cells: []u64) {
	for c, i in cells {
		if i > 0 {strings.write_byte(b, '\t')}
		fmt.sbprintf(b, "%d", c)
	}
}

layout_row :: proc(b: ^strings.Builder, k: []u64) {
	plan := dec.plan_layout({
		fourcc      = u32(k[0]),
		planar      = k[1] != 0,
		planes      = k[2],
		width       = k[3],
		height      = k[4],
		extended    = k[5] != 0,
		pitch       = k[6],
		data_size   = k[7],
		has_surface = k[8] != 0,
		policy      = u8(k[9]),
	})
	strings.write_string(b, "L\t")
	join(b, k)
	strings.write_byte(b, '\t')
	join(b, {u64(plan.status), u64(plan.path), plan.row, plan.packed, plan.span})
}

trans_row :: proc(b: ^strings.Builder, k: []u64) -> bool {
	if k[0] > 5 || k[10] > 22 || k[11] > 2 || k[12] > 5 || k[14] > 5 || k[15] > 4 {return false}
	for i in 0 ..< 2 {
		if k[19 + 3 * i] > 3 || k[21 + 3 * i] > 2 {return false}
	}
	s := dec.State {
		last_epoch   = k[4],
		active_owner = k[3],
		capacity     = int(k[5]),
	}
	if k[5] > 2 {return false}
	for i in 0 ..< 2 {
		s.slots[i] = {
			phase = dec.Phase(k[19 + 3 * i]),
			gen   = k[20 + 3 * i],
			path  = dec.Path(k[21 + 3 * i]),
		}
	}
	st := dec.Step {
		op             = dec.Op(k[0]),
		identity_bad   = k[1] != 0,
		reentrant      = k[2] != 0,
		capacity_arg   = k[6],
		renderer_ready = k[7] != 0,
		init_fail_at   = u8(min(k[8], 255)),
		source_nil     = k[9] != 0,
		layout_status  = dec.Status(k[10]),
		layout_path    = dec.Path(k[11]),
		acquire_fail   = dec.Acquire_Fail(k[12]),
		partial_image  = k[13] != 0,
		draw_fail      = dec.Draw_Fail(k[14]),
		cmd            = dec.Cmd_Obs(k[15]),
		ticket         = {owner = k[16], generation = k[17], slot = u32(min(k[18], u64(max(u32))))},
	}
	r := dec.apply(&s, st)
	strings.write_string(b, "T\t")
	join(b, k)
	strings.write_byte(b, '\t')
	f := r.fx
	join(b, {
		u64(r.status), u64(r.index), r.ticket.owner, r.ticket.generation, u64(r.ticket.slot), u64(r.path),
		f.epoch, f.pool_acq, f.pool_rel, f.input_acq, f.input_rel, f.image_acq, f.image_rel,
		f.cmd_acq, f.cmd_rel, f.submit, f.flush,
		s.last_epoch, s.active_owner, u64(s.capacity),
		u64(s.slots[0].phase), s.slots[0].gen, u64(s.slots[0].path),
		u64(s.slots[1].phase), s.slots[1].gen, u64(s.slots[1].path),
	})
	return true
}

run :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 1
	}
	defer delete(data)
	if len(data) == 0 || data[len(data) - 1] != '\n' {return reject("key file is empty or not LF terminated")}
	out: strings.Builder
	strings.builder_init(&out)
	defer strings.builder_destroy(&out)
	text := string(data)
	n := 0
	for line in strings.split_lines_iterator(&text) {
		n += 1
		if len(line) == 0 {return reject("row %d is empty", n)}
		cells, _ := strings.split(line, "\t", context.temp_allocator)
		tag := cells[0]
		want := L_KEY if tag == "L" else T_KEY if tag == "T" else -1
		if want < 0 {return reject("row %d: unknown tag %q", n, tag)}
		if len(cells) != want + 1 {return reject("row %d: %d key cells, want %d", n, len(cells) - 1, want)}
		k := make([]u64, want, context.temp_allocator)
		for i in 0 ..< want {
			v, ok := canonical(cells[i + 1])
			if !ok {return reject("row %d: cell %d %q is not a canonical unsigned decimal", n, i + 1, cells[i + 1])}
			k[i] = v
		}
		if tag == "L" {
			if k[9] > 255 || k[0] > u64(max(u32)) {return reject("row %d: layout key out of range", n)}
			layout_row(&out, k)
		} else if !trans_row(&out, k) {
			return reject("row %d: transition key out of range", n)
		}
		strings.write_byte(&out, '\n')
		free_all(context.temp_allocator)
	}
	fmt.print(strings.to_string(out))
	return 0
}

main :: proc() {
	if len(os.args) == 3 && os.args[1] == "--keys" {
		os.exit(run(os.args[2]))
	}
	fmt.eprintfln("usage: %s --keys KEYS", os.args[0])
	os.exit(2)
}
