package main

// Executable oracle: runs the PRODUCTION state decisions (status_item/state) on a
// deterministic corpus and prints one keyed line per case. status_item/Eval.lean prints
// the same lines from the independent Lean definitions; check.py compares them exactly.
//
// Corpus line: `<id> <kind> <integers...>`. See Contract.lean for the models.
//   sel   l0 s0 .. l15 s15                       slot choice
//   att   l0 s0 .. l15 s15 spec_ok               attach preparation
//   upd   valid lifetime serial spec_ok          update preparation and commit
//   send  mask live lt_eq rev_eq recv kind id enabled found count head ovf
//   take  mask valid count ovf                   take_overflow behind the Observe guard
//   fifo  head op...                           op 0 pops, k>0 sends route k
//   norm  nsec (n (kind id flags)...)...         flags: 1 enabled, 2 checked, 4 title
//   icon  w h len
//   guard mask entry
//   reuse serial
//   media grp text text icon icon icon nsec (n (kind id flags text icon icon)...)...
//         text: len sel; icon: w h scale_bits template ptr neg len (see do_media)
// Usage: oracle CORPUS. Exit 0 ok, 2 usage or malformed corpus, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import st "../state"

code_of :: proc(r: st.Result) -> int {
	#partial switch r {
	case .Ok:
		return 0
	case .Invalid_Handle:
		return 1
	case .Bad_Input:
		return 2
	case .Capacity:
		return 3
	case .Serial_Exhausted:
		return 4
	case .Empty:
		return 5
	case .Busy:
		return 6
	}
	return 99
}

good_rows := [1]st.Row{{kind = .Action, id = 1, title = "a", enabled = true}}
bad_rows := [1]st.Row{{kind = .Action, id = 0, title = "a", enabled = true}}

spec_for :: proc(ok: bool, secs: ^[1]st.Section) -> st.Spec {
	if ok {
		secs[0] = st.Section{good_rows[:]}
	} else {
		secs[0] = st.Section{bad_rows[:]}
	}
	return st.Spec{sections = secs[:]}
}

seed_slots :: proc(r: ^st.Registry, v: []u64) {
	for i in 0 ..< st.MAX_SLOTS {
		s := &r.slots[i]
		s.live = v[2 * i] != 0
		s.serial = v[2 * i + 1]
		s.lifetime = 1 if s.live else 0
	}
}

queue_list :: proc(sb: ^strings.Builder, s: ^st.Slot) {
	for i in 0 ..< s.count {
		if i > 0 {
			strings.write_byte(sb, ',')
		}
		fmt.sbprintf(sb, "%d", s.fifo[(s.head + i) % st.MAX_EVENTS])
	}
}

tail_of :: proc(s: ^st.Slot) -> u64 {
	if s.count == 0 {
		return 0
	}
	return s.fifo[(s.head + s.count - 1) % st.MAX_EVENTS]
}

do_sel :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 32 {return false}
	r := new(st.Registry)
	defer free(r)
	seed_slots(r, v)
	i, res := st.choose_slot(r)
	slot := -1
	if res == .Ok {
		slot = i
	}
	fmt.sbprintf(sb, "%d sel res=%d slot=%d", id, code_of(res), slot)
	return true
}

do_att :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 33 {return false}
	r := new(st.Registry)
	defer free(r)
	seed_slots(r, v)
	secs: [1]st.Section
	c := new(st.Candidate)
	defer free(c)
	res := st.prepare_attach(r, spec_for(v[32] != 0, &secs), c)
	slot, life := -1, u64(0)
	if res == .Ok {
		slot, life = int(c.slot), c.lifetime
	}
	fmt.sbprintf(sb, "%d att res=%d slot=%d life=%d", id, code_of(res), slot, life)
	return true
}

do_upd :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 4 {return false}
	r := new(st.Registry)
	defer free(r)
	s := &r.slots[0]
	s.live, s.lifetime, s.serial, s.revision = true, v[1], v[2], v[2]
	for k in 1 ..= 3 {
		_ = st.push(s, u64(k))
	}
	s.overflow = true
	life := v[1]
	if v[0] == 0 {
		life += 1 // wraps to 0 at the maximum: still an invalid handle
	}
	secs: [1]st.Section
	c := new(st.Candidate)
	defer free(c)
	res := st.prepare_update(r, st.Handle{0, life}, spec_for(v[3] != 0, &secs), c)
	if res == .Ok {
		_, _ = st.commit(r, c)
	}
	fmt.sbprintf(sb, "%d upd res=%d serial=%d rev=%d life=%d count=%d ovf=%d", id, code_of(res), s.serial, s.revision, s.lifetime, s.count, int(s.overflow))
	return true
}

do_send :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 12 || v[9] > st.MAX_EVENTS || v[10] >= st.MAX_EVENTS {return false}
	r := new(st.Registry)
	defer free(r)
	r.mutation, r.dispatch, r.pump, r.action = v[0] & 1 != 0, v[0] & 2 != 0, v[0] & 4 != 0, v[0] & 8 != 0
	s := &r.slots[0]
	s.live = v[1] != 0
	s.lifetime, s.serial, s.revision = 5, 7, 7
	s.nroutes = 1
	kind := st.Row_Kind.Action
	if v[5] != 0 {
		kind = .Separator
	}
	s.routes[0] = st.Route{kind, v[6], v[7] != 0, false}
	s.head = int(v[10])
	for k in 0 ..< int(v[9]) {
		_ = st.push(s, u64(1000 + k))
	}
	s.overflow = v[11] != 0
	tok := st.Token{0, 5, 7}
	if v[2] == 0 {
		tok.lifetime = 6
	}
	if v[3] == 0 {
		tok.revision = 8
	}
	row := -1
	if v[8] != 0 {
		row = 0
	}
	out := st.send(r, tok, v[4] != 0, row)
	fmt.sbprintf(sb, "%d send out=%d count=%d ovf=%d tail=%d", id, int(out), s.count, int(s.overflow), tail_of(s))
	return true
}

// take_overflow behind the Observe guard, exactly as the facade does: `enter` then the state
// decision. The count is read back to prove the FIFO is untouched.
do_take :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 4 || v[0] > 15 || v[2] > st.MAX_EVENTS {return false}
	r := new(st.Registry)
	defer free(r)
	r.mutation, r.dispatch, r.pump, r.action = v[0] & 1 != 0, v[0] & 2 != 0, v[0] & 4 != 0, v[0] & 8 != 0
	s := &r.slots[0]
	s.live = true
	s.lifetime, s.serial, s.revision = 5, 7, 7
	for k in 0 ..< int(v[2]) {
		_ = st.push(s, u64(1000 + k))
	}
	s.overflow = v[3] != 0
	h := st.Handle{0, 5}
	if v[1] == 0 {
		h.lifetime = 6
	}
	ret := false
	res := st.enter(r, .Observe)
	if res == .Ok {
		ret, res = st.take_overflow(r, h)
	}
	fmt.sbprintf(sb, "%d take res=%d ret=%d ovf=%d count=%d", id, code_of(res), int(ret), int(s.overflow), s.count)
	return true
}

do_fifo :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) < 1 || v[0] >= st.MAX_EVENTS {return false}
	r := new(st.Registry)
	defer free(r)
	s := &r.slots[0]
	s.live, s.lifetime, s.serial, s.revision = true, 1, 1, 1
	s.nroutes = st.MAX_ROWS
	for i in 0 ..< st.MAX_ROWS {
		s.routes[i] = st.Route{.Action, u64(i + 1), true, false}
	}
	s.head = int(v[0])
	h := st.Handle{0, 1}
	out: strings.Builder
	strings.builder_init(&out)
	defer strings.builder_destroy(&out)
	for op, n in v[1:] {
		if n > 0 {
			strings.write_byte(&out, ',')
		}
		if op == 0 {
			ev, res := st.poll(r, h)
			if res == .Ok {
				fmt.sbprintf(&out, "%d", ev.id)
			} else {
				strings.write_string(&out, "-1")
			}
		} else {
			if op > st.MAX_ROWS {return false}
			o := st.send(r, st.Token{0, 1, 1}, true, int(op) - 1)
			strings.write_string(&out, "1" if o == .Accepted else "0")
		}
	}
	fmt.sbprintf(sb, "%d fifo out=%s final=", id, strings.to_string(out))
	queue_list(sb, s)
	fmt.sbprintf(sb, " ovf=%d", int(s.overflow))
	return true
}

do_norm :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) < 1 || v[0] > 64 {return false}
	nsec := int(v[0])
	pos := 1
	rows := make([dynamic]st.Row)
	defer delete(rows)
	counts := make([dynamic]int)
	defer delete(counts)
	for _ in 0 ..< nsec {
		if pos >= len(v) {return false}
		n := int(v[pos])
		pos += 1
		if n > 200 || pos + 3 * n > len(v) {return false}
		for _ in 0 ..< n {
			flags := v[pos + 2]
			row := st.Row {
				kind    = st.Row_Kind(v[pos]),
				id      = v[pos + 1],
				enabled = flags & 1 != 0,
				checked = flags & 2 != 0,
				title   = "x" if flags & 4 != 0 else "",
			}
			append(&rows, row)
			pos += 3
		}
		append(&counts, n)
	}
	if pos != len(v) {return false}
	secs := make([dynamic]st.Section)
	defer delete(secs)
	at := 0
	for n in counts {
		append(&secs, st.Section{rows[at:at + n]})
		at += n
	}
	p := new(st.Plan)
	defer free(p)
	ok := st.normalize(secs[:], p)
	fmt.sbprintf(sb, "%d norm ok=%d flat=", id, int(ok))
	if ok {
		for i in 0 ..< p.n {
			if i > 0 {
				strings.write_byte(sb, ';')
			}
			f := p.rows[i]
			fmt.sbprintf(sb, "%d:%d:%d:%d", int(f.kind), f.id, int(f.enabled), int(f.checked))
		}
	}
	return true
}

big_pixels: []u8

do_icon :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 3 || v[0] > 0xFFFF_FFFF || v[1] > 0xFFFF_FFFF || v[2] > u64(len(big_pixels)) {return false}
	ic := st.Icon {
		width  = u32(v[0]),
		height = u32(v[1]),
	}
	if v[2] > 0 || v[0] != 0 || v[1] != 0 {
		ic.scale = 1
		ic.pixels = big_pixels[:v[2]]
		if v[2] == 0 {
			ic.pixels = big_pixels[:0] // non-nil empty storage
		}
	}
	if v[0] == 0 && v[1] == 0 && v[2] == 0 {
		ic = st.Icon{}
	}
	fmt.sbprintf(sb, "%d icon ok=%d", id, int(st.valid_icon(ic)))
	return true
}

// ---- media ------------------------------------------------------------------------------
//
// Corpus record (see Eval.lean): grp, title text, tooltip text, legacy icon, strip one,
// strip two, nsec, then per section nrows and per row kind id flags title one two.
// A text is `len sel`: sel 0 ASCII fill, 1 valid two-byte scalar suffix, 2 embedded zero
// byte, 3 incomplete terminal sequence, 4 all two-byte scalars. An icon is
// `w h scale_bits template ptr neg len`; the pixels are an independent slice of one shared,
// zero-filled backing store of the stated length. Forged metadata (signed length, nil data
// with a positive length) cannot be built from a real slice here and is rejected as an
// unsupported corpus line; the portable guarded tests cover it.

MEDIA_BACKING :: 9 * 1024 * 1024
MEDIA_TEXT_MAX :: 40000

media_backing: []u8

Media_Ctx :: struct {
	cur:   []u64,
	pos:   int,
	texts: [dynamic][]u8,
	rows:  [dynamic]st.Row,
}

media_free :: proc(m: ^Media_Ctx) {
	for b in m.texts {
		delete(b)
	}
	delete(m.texts)
	delete(m.rows)
}

take :: proc(m: ^Media_Ctx) -> (u64, bool) {
	if m.pos >= len(m.cur) {
		return 0, false
	}
	v := m.cur[m.pos]
	m.pos += 1
	return v, true
}

take_text :: proc(m: ^Media_Ctx) -> (text: string, ok: bool) {
	n := take(m) or_return
	sel := take(m) or_return
	if n > MEDIA_TEXT_MAX || sel > 4 {
		return "", false
	}
	// Degenerate pairs cannot be built from the fixture; Eval.lean rejects the same set.
	if (sel == 1 && n < 2) || ((sel == 2 || sel == 3) && n < 1) || (sel == 4 && n < 2) {
		return "", false
	}
	b := make([]u8, int(n))
	for i in 0 ..< len(b) {
		b[i] = 'a'
	}
	switch sel {
	case 1:
		if len(b) >= 2 {
			b[len(b) - 2], b[len(b) - 1] = 0xC3, 0xA9
		}
	case 2:
		if len(b) >= 1 {
			b[len(b) / 2] = 0
		}
	case 3:
		if len(b) >= 1 {
			b[len(b) - 1] = 0xC3
		}
	case 4:
		for i := 0; i + 1 < len(b); i += 2 {
			b[i], b[i + 1] = 0xC3, 0xA9
		}
	}
	append(&m.texts, b)
	return string(b), true
}

take_icon :: proc(m: ^Media_Ctx) -> (icon: st.Icon, ok: bool) {
	w := take(m) or_return
	h := take(m) or_return
	bits := take(m) or_return
	tm := take(m) or_return
	ptr := take(m) or_return
	neg := take(m) or_return
	mag := take(m) or_return
	if w > 0xFFFF_FFFF || h > 0xFFFF_FFFF || tm > 1 || ptr > 1 || neg > 1 {
		return {}, false
	}
	ic := st.Icon {
		width    = u32(w),
		height   = u32(h),
		scale    = transmute(f64)bits,
		template = tm != 0,
	}
	if neg != 0 {
		return {}, false // a signed-invalid length cannot be a real slice
	}
	if ptr == 0 {
		if mag != 0 {
			return {}, false // nil data with a positive length cannot be a real slice
		}
	} else {
		if mag > u64(len(media_backing)) {
			return {}, false
		}
		ic.pixels = media_backing[:mag]
	}
	return ic, true
}

do_media :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	m := Media_Ctx {
		cur = v,
	}
	defer media_free(&m)
	grp := take(&m) or_return
	title := take_text(&m) or_return
	tip := take_text(&m) or_return
	legacy := take_icon(&m) or_return
	one := take_icon(&m) or_return
	two := take_icon(&m) or_return
	nsec := take(&m) or_return
	if nsec > 64 {
		return false
	}
	counts := make([dynamic]int)
	defer delete(counts)
	for _ in 0 ..< nsec {
		n := take(&m) or_return
		if n > 200 {
			return false
		}
		for _ in 0 ..< n {
			kind := take(&m) or_return
			rid := take(&m) or_return
			flags := take(&m) or_return
			if flags > 3 {
				return false
			}
			rtitle := take_text(&m) or_return
			ri := take_icon(&m) or_return
			rj := take_icon(&m) or_return
			append(
				&m.rows,
				st.Row {
					kind = st.Row_Kind(kind),
					id = rid,
					title = rtitle,
					enabled = flags & 1 != 0,
					checked = flags & 2 != 0,
					images = st.Image_Pair{one = ri, two = rj},
				},
			)
		}
		append(&counts, int(n))
	}
	if m.pos != len(m.cur) {
		return false
	}
	secs := make([dynamic]st.Section)
	defer delete(secs)
	at := 0
	for n in counts {
		append(&secs, st.Section{m.rows[at:at + n]})
		at += n
	}
	spec := st.Spec {
		title    = title,
		tooltip  = tip,
		icon     = legacy,
		sections = secs[:],
		images   = st.Image_Pair{one = one, two = two},
	}

	// Attach on an empty registry; the plan is read before anything is consumed.
	ra := new(st.Registry)
	defer free(ra)
	ca := new(st.Candidate)
	defer free(ca)
	res_a := st.prepare_attach(ra, spec, ca)
	nrows := 0
	ids: strings.Builder
	strings.builder_init(&ids)
	defer strings.builder_destroy(&ids)
	if res_a == .Ok {
		nrows = ca.plan.n
		for i in 0 ..< nrows {
			if i > 0 {
				strings.write_byte(&ids, ',')
			}
			fmt.sbprintf(&ids, "%d", ca.plan.rows[i].id)
		}
	}

	// Update of a live slot holding three queued events and a set overflow bit.
	ru := new(st.Registry)
	defer free(ru)
	s := &ru.slots[0]
	s.live, s.lifetime, s.serial, s.revision = true, 1, 1, 1
	for k in 1 ..= 3 {
		_ = st.push(s, u64(k))
	}
	s.overflow = true
	cu := new(st.Candidate)
	defer free(cu)
	res_u := st.prepare_update(ru, st.Handle{0, 1}, spec, cu)
	if res_u == .Ok {
		_, _ = st.commit(ru, cu)
	}
	fmt.sbprintf(
		sb,
		"%d media grp=%d ok=%d att=%d upd=%d rev=%d cnt=%d ovf=%d n=%d ids=%s",
		id,
		grp,
		int(res_a == .Ok),
		code_of(res_a),
		code_of(res_u),
		s.revision,
		s.count,
		int(s.overflow),
		nrows,
		strings.to_string(ids),
	)
	return true
}

do_guard :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 2 || v[0] > 15 || v[1] > 4 {return false}
	r := new(st.Registry)
	defer free(r)
	r.mutation, r.dispatch, r.pump, r.action = v[0] & 1 != 0, v[0] & 2 != 0, v[0] & 4 != 0, v[0] & 8 != 0
	fmt.sbprintf(sb, "%d guard busy=%d", id, int(st.busy(r, st.Entry(v[1]))))
	return true
}

do_reuse :: proc(sb: ^strings.Builder, id: u64, v: []u64) -> bool {
	if len(v) != 1 || v[0] >= st.U64_MAX {return false}
	r := new(st.Registry)
	defer free(r)
	for i in 1 ..< st.MAX_SLOTS {
		r.slots[i].live, r.slots[i].lifetime = true, 1
	}
	r.slots[0].serial = v[0]
	secs: [1]st.Section
	c := new(st.Candidate)
	defer free(c)
	res1 := st.prepare_attach(r, spec_for(true, &secs), c)
	h1, ok1 := st.commit(r, c)
	if res1 != .Ok || !ok1 {return false}
	if st.detach(r, h1) != .Ok {return false}
	res2 := st.prepare_attach(r, spec_for(true, &secs), c)
	h2: st.Handle
	if res2 == .Ok {
		h2, _ = st.commit(r, c)
	}
	fmt.sbprintf(
		sb,
		"%d reuse r1=%d l1=%d r2=%d l2=%d old=%d new=%d",
		id,
		code_of(res1),
		h1.lifetime,
		code_of(res2),
		h2.lifetime,
		int(st.slot_of(r, h1) != nil),
		int(st.slot_of(r, h2) != nil),
	)
	return true
}

run :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read corpus:", path)
		return 2
	}
	defer delete(data)
	big_pixels = make([]u8, 512 * 512 * 4 + 16)
	defer delete(big_pixels)
	media_backing = make([]u8, MEDIA_BACKING)
	defer delete(media_backing)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	text := string(data)
	count := 0
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {
			continue
		}
		fields := strings.fields(line)
		defer delete(fields)
		if len(fields) < 2 {
			fmt.eprintln("malformed line:", line)
			return 2
		}
		nums := make([dynamic]u64)
		defer delete(nums)
		id, ok := strconv.parse_u64(fields[0], 10)
		if !ok {
			fmt.eprintln("bad id:", line)
			return 2
		}
		for f in fields[2:] {
			n: u64
			n, ok = strconv.parse_u64(f, 10)
			if !ok {
				fmt.eprintln("bad integer:", line)
				return 2
			}
			append(&nums, n)
		}
		before := strings.builder_len(sb)
		handled := false
		switch fields[1] {
		case "sel":
			handled = do_sel(&sb, id, nums[:])
		case "att":
			handled = do_att(&sb, id, nums[:])
		case "upd":
			handled = do_upd(&sb, id, nums[:])
		case "send":
			handled = do_send(&sb, id, nums[:])
		case "take":
			handled = do_take(&sb, id, nums[:])
		case "fifo":
			handled = do_fifo(&sb, id, nums[:])
		case "norm":
			handled = do_norm(&sb, id, nums[:])
		case "icon":
			handled = do_icon(&sb, id, nums[:])
		case "media":
			handled = do_media(&sb, id, nums[:])
		case "guard":
			handled = do_guard(&sb, id, nums[:])
		case "reuse":
			handled = do_reuse(&sb, id, nums[:])
		}
		if !handled {
			fmt.eprintln("unknown or malformed case:", line)
			return 2
		}
		_ = before
		strings.write_byte(&sb, '\n')
		count += 1
	}
	fmt.print(strings.to_string(sb))
	fmt.eprintfln("ORACLE cases=%d", count)
	return 0
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintfln("usage: %s CORPUS", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	code := run(os.args[1])

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
