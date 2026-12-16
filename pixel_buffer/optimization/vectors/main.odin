package main

// Headless differential vector runner for the staging decisions in pixel_buffer/decisions/staging.odin.
// Reads the exact same TSV key file as pixel_buffer/optimization/Staging.lean (`lean --run`) and emits
// the identical ordered TSV rows from the production Odin procedures.
//
//   vectors --keys KEYS      print one TSV row per key to stdout
//
// Key rows are tab-separated canonical unsigned decimals (no sign, no leading zeros):
//   P w h src_pitch unified linear_align max_buffer_len force_tiled
//   S op cap_arg plan(7) prep_in(3) slot gen alloc_fresh inv_reused entry_idx state(8) e0(9) e1(9) e2(9)
// Exit codes: 0 success, 3 decode rejection, 1 execution failure, 2 usage.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import dec "../../decisions"

P_KEY :: 7
S_KEY :: 52

canonical :: proc(s: string) -> (n: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
	}
	if len(s) > 1 && s[0] == '0' {return 0, false}
	return strconv.parse_u64_of_base(s, 10)
}

reject :: proc(format: string, args: ..any) -> int {
	fmt.eprintfln("vector decode error: %s", fmt.tprintf(format, ..args))
	return 3
}

join :: proc(b: ^strings.Builder, cells: []u64) {
	for c, i in cells {
		if i > 0 {strings.write_byte(b, '\t')}
		fmt.sbprintf(b, "%d", c)
	}
}

add_staging_fx :: proc(a, b: dec.Staging_Effects) -> dec.Staging_Effects {
	return {
		allocated       = a.allocated + b.allocated,
		released        = a.released + b.released,
		reused          = a.reused + b.reused,
		evicted         = a.evicted + b.evicted,
		parked          = a.parked + b.parked,
		allocated_bytes = a.allocated_bytes + b.allocated_bytes,
		released_bytes  = a.released_bytes + b.released_bytes,
		release_mask    = a.release_mask | b.release_mask,
	}
}

plan_row :: proc(b: ^strings.Builder, k: []u64) -> bool {
	if k[3] > 1 || k[6] > 1 {return false}
	p := dec.plan_copy_staging(k[0], k[1], k[2], k[3] != 0, k[4], k[5], k[6] != 0)
	strings.write_string(b, "P\t")
	join(b, k)
	strings.write_byte(b, '\t')
	join(b, {
		u64(p.kind), p.width, p.height, p.row_bytes, p.dst_pitch, p.backing_bytes,
		1 if p.contiguous else 0,
	})
	return true
}

decode_entry :: proc(k: []u64) -> (e: dec.Staging_Entry, ok: bool) {
	if k[0] > 2 || k[1] > 2 || k[6] > u64(max(u32)) {return {}, false}
	return {
		phase         = dec.Staging_Phase(k[0]),
		kind          = dec.Staging_Kind(k[1]),
		width         = k[2],
		height        = k[3],
		dst_pitch     = k[4],
		backing_bytes = k[5],
		owner_slot    = u32(k[6]),
		owner_gen     = k[7],
		last_used_seq = k[8],
	}, true
}

write_entry :: proc(b: ^strings.Builder, e: dec.Staging_Entry) {
	strings.write_byte(b, '\t')
	join(b, {
		u64(e.phase), u64(e.kind), e.width, e.height, e.dst_pitch,
		e.backing_bytes, u64(e.owner_slot), e.owner_gen, e.last_used_seq,
	})
}

staging_row :: proc(b: ^strings.Builder, k: []u64) -> bool {
	op := k[0]
	if op > 8 {return false}
	if k[1] > u64(max(int)) || k[2] > 2 || k[8] > 1 || k[9] > 3 {return false}
	if k[10] > u64(max(u32)) || k[12] > u64(max(u32)) || k[14] > 1 || k[15] > 1 || k[16] > u64(max(u32)) {return false}
	if k[17] > u64(max(int)) {return false}
	// Capacities 4..=16 would reference entries[3..15] which are not encoded in the 3-entry key schema.
	if k[17] > 3 && k[17] <= dec.MAX_SLOTS {return false}

	plan := dec.Staging_Plan {
		kind          = dec.Staging_Kind(k[2]),
		width         = k[3],
		height        = k[4],
		row_bytes     = k[5],
		dst_pitch     = k[6],
		backing_bytes = k[7],
		contiguous    = k[8] != 0,
	}
	prep_in := dec.Staging_Prep {
		mode        = dec.Staging_Prep_Mode(k[9]),
		index       = u32(k[10]),
		evict_bytes = k[11],
	}
	slot := u32(k[12])
	gen := k[13]
	alloc_fresh := k[14] != 0
	inv_reused := k[15] != 0
	entry_idx := u32(k[16])

	st := dec.Staging_State {
		capacity           = int(k[17]),
		next_seq           = k[18],
		in_use_count       = k[19],
		idle_count         = k[20],
		idle_bytes         = k[21],
		live_bytes         = k[22],
		high_water_entries = k[23],
		high_water_bytes   = k[24],
	}
	for i in 0 ..< 3 {
		e, ok := decode_entry(k[25 + 9 * i:][:9])
		if !ok {return false}
		st.entries[i] = e
	}

	prep_out: dec.Staging_Prep
	fx_out: dec.Staging_Effects
	switch op {
	case 0:
		dec.staging_open(&st, int(k[1]))
	case 1:
		prep_out = dec.staging_prepare(&st, plan)
	case 2:
		fx_out = dec.staging_evict_for_miss(&st, prep_in)
	case 3:
		fx_out = dec.staging_commit(&st, prep_in, plan, slot, gen)
	case 4:
		fx_out = dec.staging_abort(&st, prep_in, alloc_fresh, inv_reused, plan)
	case 5:
		fx_out = dec.staging_retire(&st, entry_idx, slot, gen)
	case 6:
		fx_out = dec.staging_close(&st)
	case 7:
		prep_out = dec.staging_prepare(&st, plan)
		ev_fx: dec.Staging_Effects
		if prep_out.mode == .Alloc_Evict {
			ev_fx = dec.staging_evict_for_miss(&st, prep_out)
		}
		cm_fx := dec.staging_commit(&st, prep_out, plan, slot, gen)
		fx_out = add_staging_fx(ev_fx, cm_fx)
	case 8:
		prep_out = dec.staging_prepare(&st, plan)
		ev_fx: dec.Staging_Effects
		if prep_out.mode == .Alloc_Evict {
			ev_fx = dec.staging_evict_for_miss(&st, prep_out)
		}
		ab_fx := dec.staging_abort(&st, prep_out, true, false, plan)
		fx_out = add_staging_fx(ev_fx, ab_fx)
	}

	strings.write_string(b, "S\t")
	join(b, k)
	strings.write_byte(b, '\t')
	join(b, {
		u64(prep_out.mode), u64(prep_out.index), prep_out.evict_bytes,
		fx_out.allocated, fx_out.released, fx_out.reused, fx_out.evicted, fx_out.parked,
		fx_out.allocated_bytes, fx_out.released_bytes, u64(fx_out.release_mask),
		u64(st.capacity), st.next_seq, u64(st.in_use_count), u64(st.idle_count),
		st.idle_bytes, st.live_bytes, u64(st.high_water_entries), st.high_water_bytes,
	})
	for i in 0 ..< 3 {
		write_entry(b, st.entries[i])
	}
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
		want := P_KEY if tag == "P" else S_KEY if tag == "S" else -1
		if want < 0 {return reject("row %d: unknown tag %q", n, tag)}
		if len(cells) != want + 1 {return reject("row %d: %d key cells, want %d", n, len(cells) - 1, want)}
		k := make([]u64, want, context.temp_allocator)
		for i in 0 ..< want {
			v, ok := canonical(cells[i + 1])
			if !ok {return reject("row %d: cell %d %q is not a canonical unsigned decimal", n, i + 1, cells[i + 1])}
			k[i] = v
		}
		if tag == "P" {
			if !plan_row(&out, k) {return reject("row %d: plan key out of range", n)}
		} else if !staging_row(&out, k) {
			return reject("row %d: staging key out of range", n)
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
