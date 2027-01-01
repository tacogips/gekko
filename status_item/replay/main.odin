#+feature dynamic-literals
package main

// Replay of status_item/lifecycle.qnt traces against the REAL production transitions of
// status_item/state. Only `op` and its arguments `a b c` are decoded as stimuli; every
// other column is compared with what the production registry actually holds after the
// step. Nothing is restored or repaired from expected columns. Native identity
// resolution is the abstract `recv`/`row` input of a send. Captured tokens come from the
// production registry at capture time and are replayed even when stale.
//
// Usage: replay TRACE...        Prints one `TRACE` line per file and a final `REPLAY` line.
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../vendor/raven/quint-odin"
import st "../state"

// Caller-owned storage of one operation. Specs borrow it; it outlives prepare, commit and
// abort because it lives in the operation's frame. `px` holds the small asymmetric images.
Spec_Store :: struct {
	a:    [16]st.Row,
	b:    [1]st.Row,
	secs: [2]st.Section,
	px:   [6][256]u8,
}

// One bounded zero-filled heap buffer (512 x 512 x 4) shared by every member of the
// over-budget fixture; freed once at exit.
g_backing: []u8

big_backing :: proc() -> []u8 {
	if g_backing == nil {
		g_backing = make([]u8, 512 * 512 * 4)
	}
	return g_backing
}

// Deterministic translucent, asymmetric content that differs per buffer and seed.
fill :: proc(buf: []u8, seed: int) {
	for i in 0 ..< len(buf) {
		buf[i] = u8(seed * 31 + i * 7 + (i / 4) * 3)
	}
}

icon_of :: proc(buf: []u8, w, h: u32, scale: f64, template: bool) -> st.Icon {
	return st.Icon{width = w, height = h, scale = scale, pixels = buf[:int(w) * int(h) * 4], template = template}
}

pair_of :: proc(one, two: []u8, w, h: u32, template: bool) -> st.Image_Pair {
	return st.Image_Pair{one = icon_of(one, w, h, 1, template), two = icon_of(two, 2 * w, 2 * h, 2, template)}
}

// Kinds 7, 8 and 9: a strip pair of sw x sh (template) and two imaged actions with ids 1
// and 2. `bad2` breaks the second row pair (second scale 3), which production rejects.
media_spec :: proc(s: ^Spec_Store, sw, sh: u32, seed: int, en2, bad2: bool) -> st.Spec {
	for i in 0 ..< 6 {
		fill(s.px[i][:], seed + i)
	}
	strip := pair_of(s.px[0][:], s.px[1][:], sw, sh, true)
	r1 := pair_of(s.px[2][:], s.px[3][:], 3, 2, false)
	r2 := pair_of(s.px[4][:], s.px[5][:], 3, 2, true)
	if bad2 {
		r2.two.scale = 3
	}
	s.a[0] = st.Row{kind = .Action, id = 1, title = "x", enabled = true, images = r1}
	s.a[1] = st.Row{kind = .Action, id = 2, title = "x", enabled = en2, images = r2}
	s.secs[0] = {s.a[:2]}
	return st.Spec{images = strip, sections = s.secs[:1]}
}

build_spec :: proc(k: i64, s: ^Spec_Store) -> st.Spec {
	act :: proc(id: u64, en: bool) -> st.Row {
		return st.Row{kind = .Action, id = id, title = "x", enabled = en}
	}
	switch k {
	case 0:
		s.a[0] = act(7, true)
		s.secs[0] = {s.a[:1]}
		return st.Spec{sections = s.secs[:1]}
	case 1:
		s.a[0], s.a[1] = act(1, true), act(2, false)
		s.secs[0] = {s.a[:2]}
		return st.Spec{sections = s.secs[:1]}
	case 2:
		s.a[0], s.b[0] = act(1, true), act(3, true)
		s.secs[0], s.secs[1] = {s.a[:1]}, {s.b[:1]}
		return st.Spec{sections = s.secs[:2]}
	case 3:
		s.a[0], s.a[1] = act(5, true), act(5, true)
		s.secs[0] = {s.a[:2]}
		return st.Spec{sections = s.secs[:1]}
	case 4:
		return st.Spec{}
	case 5:
		for i in 0 ..< 8 {
			s.a[i] = act(u64(i + 1), i != 7)
		}
		s.secs[0] = {s.a[:8]}
		return st.Spec{sections = s.secs[:1]}
	case 6:
		s.a[0], s.a[1] = act(1, true), act(2, true)
		s.secs[0] = {s.a[:2]}
		return st.Spec{sections = s.secs[:1]}
	case 7:
		return media_spec(s, 4, 2, 1, false, false)
	case 8:
		return media_spec(s, 4, 2, 1, false, true)
	case 9:
		return media_spec(s, 5, 3, 5, true, false)
	case 10:
		// Thirteen maximal menu pairs (1,310,720 bytes each) exceed the 16 MiB budget.
		bk := big_backing()
		img := pair_of(bk, bk, 256, 256, false)
		for i in 0 ..< 13 {
			s.a[i] = st.Row{kind = .Action, id = u64(i + 1), title = "x", enabled = true, images = img}
		}
		s.secs[0] = {s.a[:13]}
		return st.Spec{sections = s.secs[:1]}
	case 11, 12, 13, 14:
		s.a[0], s.a[1] = act(1, true), act(2, k != 14)
		s.a[0].keep_open = k == 11 || k == 12
		if k == 11 {
			s.a[2] = act(3, false)
		}
		s.secs[0] = {s.a[:3 if k == 11 else 2]}
		return st.Spec{
			sections = s.secs[:1],
			popover = k != 13,
			primary_action_id = 0 if k == 11 else (1 if k == 13 else 2),
		}
	}
	return st.Spec{}
}

Sut :: struct {
	ready:                bool,
	r:                    ^st.Registry,
	snap:                 ^st.Registry,
	cand:                 ^st.Candidate,
	op:                   string, // a literal owned by the model, never freed
	a, b, c:              i64,
	cs, cl, cr:           i64, // the captured token
	scs, scl, scr:        i64, // captured token before the step
	res, dlv, acc, unch:  i64,
	log:                  strings.Builder, // `op:res:dlv` per executed step of this trace
}

// Totals across traces.
g_ops: map[string]int
g_pairs: map[string]int
g_steps: int
g_traces: int
g_updates: int

MAX_KIND :: 14 // spec kinds 0..14 of lifecycle.qnt
g_kinds: [3][MAX_KIND + 1]int // spec kind counts of attach, update and prepfail steps

code_of :: proc(r: st.Result) -> i64 {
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

destroy :: proc(s: ^Sut) {
	if s.ready {
		free(s.r)
		free(s.snap)
		free(s.cand)
		strings.builder_destroy(&s.log)
	}
	s^ = {}
}

arg :: proc(row: q.Row, key: string, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row[key])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", key, lo, hi)
		return 0, false
	}
	return v, true
}

// Captures the pre-state and decodes the stimulus. `ranges` bound a, b and c.
begin_step :: proc(s: ^Sut, op: string, row: q.Row, ra, rb, rc: [2]i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	ok := true
	s.a, ok = arg(row, "a", ra[0], ra[1])
	if !ok {return false}
	s.b, ok = arg(row, "b", rb[0], rb[1])
	if !ok {return false}
	s.c, ok = arg(row, "c", rc[0], rc[1])
	if !ok {return false}
	s.op = op
	s.snap^ = s.r^
	s.scs, s.scl, s.scr = s.cs, s.cl, s.cr
	s.res, s.dlv, s.acc = 0, 0, 0
	return true
}

end_step :: proc(s: ^Sut) {
	same := s.r^ == s.snap^ && s.scs == s.cs && s.scl == s.cl && s.scr == s.cr
	s.unch = 1 if same else 0
	g_steps += 1
	g_ops[s.op] += 1
	key := fmt.aprintf("%s:%d", s.op, s.res)
	if _, found := g_pairs[key]; found {
		g_pairs[key] += 1
		delete(key)
	} else {
		g_pairs[key] = 1
	}
	fmt.sbprintf(&s.log, "%s:%d:%d,", s.op, s.res, s.dlv)
}

handle_of :: proc(s: ^Sut, slot, hm: i64) -> st.Handle {
	life := s.r.slots[slot].lifetime
	if hm != 0 {
		life += 1
	}
	return st.Handle{u32(slot), life}
}

R15 :: [2]i64{0, 15}
R1 :: [2]i64{0, 1}
R0 :: [2]i64{0, 0}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if v, ok := arg(row, "a", 0, 0); !ok || v != 0 {return false}
	destroy(s)
	s.ready = true
	s.r = new(st.Registry)
	s.snap = new(st.Registry)
	s.cand = new(st.Candidate)
	strings.builder_init(&s.log)
	s.op = "init"
	s.unch = 1
	return true
}

// Shared by update and prepfail: a prepared candidate is committed or aborted.
mutate :: proc(s: ^Sut, row: q.Row, name: string, commit: bool) -> bool {
	if !begin_step(s, name, row, R15, {0, MAX_KIND}, R1) {return false}
	g_kinds[1 if commit else 2][s.b] += 1
	if st.enter(s.r, .Mutation) != .Ok {
		s.res = 6
	} else {
		store: Spec_Store
		res := st.prepare_update(s.r, handle_of(s, s.a, s.c), build_spec(s.b, &store), s.cand)
		s.res = code_of(res)
		if res == .Ok {
			if commit {
				_, ok := st.commit(s.r, s.cand)
				if !ok {
					s.res = 99
				}
				g_updates += 1
			} else {
				st.abort(s.cand) // injected preparation failure
				s.res = 8
			}
		}
		st.leave(s.r, .Mutation)
	}
	end_step(s)
	return true
}

act_attach :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "attach", row, {0, MAX_KIND}, R0, R0) {return false}
	g_kinds[0][s.a] += 1
	if st.enter(s.r, .Mutation) != .Ok {
		s.res = 6
	} else {
		store: Spec_Store
		res := st.prepare_attach(s.r, build_spec(s.a, &store), s.cand)
		s.res = code_of(res)
		if res == .Ok {
			if _, ok := st.commit(s.r, s.cand); !ok {
				s.res = 99
			}
		}
		st.leave(s.r, .Mutation)
	}
	end_step(s)
	return true
}

act_update :: proc(s: ^Sut, row: q.Row) -> bool {
	return mutate(s, row, "update", true)
}

act_prepfail :: proc(s: ^Sut, row: q.Row) -> bool {
	return mutate(s, row, "prepfail", false)
}

act_detach :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "detach", row, R15, R1, R0) {return false}
	if st.enter(s.r, .Mutation) != .Ok {
		s.res = 6
	} else {
		s.res = code_of(st.detach(s.r, handle_of(s, s.a, s.b)))
		st.leave(s.r, .Mutation)
	}
	end_step(s)
	return true
}

act_poll :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "poll", row, R15, R1, R0) {return false}
	if st.enter(s.r, .Observe) != .Ok {
		s.res = 6
	} else {
		h := handle_of(s, s.a, s.b)
		live_rev := s.r.slots[s.a].revision
		ev, res := st.poll(s.r, h)
		s.res = code_of(res)
		if res == .Ok {
			s.dlv = i64(ev.id)
			if ev.handle != h || ev.revision != live_rev {
				s.res = 98 // the event must carry the live generation
			}
		}
	}
	end_step(s)
	return true
}

act_take :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "take", row, R15, R1, R0) {return false}
	if st.enter(s.r, .Observe) != .Ok {
		s.res = 6
	} else {
		bit, res := st.take_overflow(s.r, handle_of(s, s.a, s.b))
		s.res = code_of(res)
		if res == .Ok {
			s.dlv = 1 if bit else 0
		}
	}
	end_step(s)
	return true
}

// Begins a dispatch: the guard stays set after success until `dend` (the callback body).
act_dbegin :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "dbegin", row, R15, R1, R0) {return false}
	if st.enter(s.r, .Dispatch) != .Ok {
		s.res = 6
	} else {
		h := handle_of(s, s.a, s.b)
		live_rev := s.r.slots[s.a].revision
		ev, res := st.dispatch_pop(s.r, h, true)
		s.res = code_of(res)
		if res == .Ok {
			s.dlv = i64(ev.id)
			if ev.handle != h || ev.revision != live_rev {
				s.res = 98 // the event must carry the live generation
			}
		} else {
			st.leave(s.r, .Dispatch)
		}
	}
	end_step(s)
	return true
}

act_dend :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "dend", row, R0, R0, R0) {return false}
	st.leave(s.r, .Dispatch)
	end_step(s)
	return true
}

act_pump :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "pump", row, R0, R0, R0) {return false}
	if st.enter(s.r, .Pump) != .Ok {
		s.res = 6
	} else {
		st.leave(s.r, .Pump) // admitted: ownership is outside the abstract model
	}
	end_step(s)
	return true
}

guard_entry :: proc(g: i64) -> st.Entry {
	switch g {
	case 0:
		return .Mutation
	case 1:
		return .Pump
	}
	return .Action
}

act_hold :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "hold", row, {0, 2}, R0, R0) {return false}
	if st.enter(s.r, guard_entry(s.a)) != .Ok {
		s.res = 6
	}
	end_step(s)
	return true
}

act_release :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "release", row, {0, 2}, R0, R0) {return false}
	st.leave(s.r, guard_entry(s.a))
	end_step(s)
	return true
}

act_capture :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "capture", row, R15, R0, R0) {return false}
	slot := &s.r.slots[s.a]
	s.cs, s.cl, s.cr = s.a, i64(slot.lifetime), i64(slot.revision)
	end_step(s)
	return true
}

route_action :: proc(s: ^Sut, row: q.Row, op: string) -> bool {
	if !begin_step(s, op, row, R15, {0, 8}, {0, 3}) {return false}
	slot := &s.r.slots[s.a]
	tok := st.Token{u32(s.a), slot.lifetime, slot.revision}
	if s.c == 1 {
		tok = st.Token{u32(s.cs), u64(s.cl), u64(s.cr)} // saved token, even when stale
	}
	rowi := int(s.b)
	if s.c == 3 {
		rowi = -1
	}
	out: st.Send_Outcome
	if op == "press" {
		out, _ = st.press(s.r, tok, s.c != 2, rowi)
	} else {
		out = st.send(s.r, tok, s.c != 2, rowi)
	}
	s.res = 10 + i64(out)
	if out == .Accepted {
		target := &s.r.slots[tok.slot]
		s.acc = i64(target.fifo[(target.head + target.count - 1) % st.MAX_EVENTS])
	}
	end_step(s)
	return true
}

act_send :: proc(s: ^Sut, row: q.Row) -> bool {
	return route_action(s, row, "send")
}

act_press :: proc(s: ^Sut, row: q.Row) -> bool {
	return route_action(s, row, "press")
}

act_click :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "click", row, R15, R1, R0) {return false}
	slot := &s.r.slots[s.a]
	decision, out := st.click(s.r, st.Token{u32(s.a), slot.lifetime, slot.revision}, true, s.b != 0)
	switch decision {
	case .Busy:    s.res = 10
	case .Ignored: s.res = 11
	case .Opened:  s.res = 20
	case .Closed:  s.res = 21
	case .Menu:    s.res = 22
	case .Primary:
		s.res = 10 + i64(out)
		if out == .Accepted {
			s.acc = i64(slot.fifo[(slot.head + slot.count - 1) % st.MAX_EVENTS])
		}
	}
	end_step(s)
	return true
}

act_dismiss :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "dismiss", row, R15, R0, R0) {return false}
	s.res = code_of(st.dismiss(s.r, u32(s.a)))
	end_step(s)
	return true
}

// ---- comparison ------------------------------------------------------------------------

KNOWN :: [?]string{
	"op", "a", "b", "c", "live", "life", "ser", "rev", "rid", "ren", "q", "ovf", "mut", "dsp", "pmp",
	"act", "cs", "cl", "cr", "pop", "opn", "pri", "kee", "was", "res", "dlv", "acc", "unch", "pc", "#meta",
}

cmp_int :: proc(ok: ^bool, row: q.Row, key: string, got: i64) {
	want, parsed := q.integer(row[key])
	if !parsed {
		fmt.eprintfln("  field %s: missing or malformed", key)
		ok^ = false
	} else if want != got {
		fmt.eprintfln("  field %s: expected %d actual %d", key, want, got)
		ok^ = false
	}
}

ints_equal :: proc(v: json.Value, got: []i64) -> bool {
	arr, is_arr := v.(json.Array)
	if !is_arr || len(arr) != len(got) {
		return false
	}
	for item, i in arr {
		n, parsed := q.integer(item)
		if !parsed || n != got[i] {
			return false
		}
	}
	return true
}

cmp_ints :: proc(ok: ^bool, row: q.Row, key: string, got: []i64) {
	if !ints_equal(row[key], got) {
		fmt.eprintfln("  field %s: expected %v actual %v", key, row[key], got)
		ok^ = false
	}
}

cmp_nested :: proc(ok: ^bool, row: q.Row, key: string, got: [st.MAX_SLOTS][]i64) {
	outer, is_arr := row[key].(json.Array)
	if !is_arr || len(outer) != st.MAX_SLOTS {
		fmt.eprintfln("  field %s: missing or malformed", key)
		ok^ = false
		return
	}
	for i in 0 ..< st.MAX_SLOTS {
		if !ints_equal(outer[i], got[i]) {
			fmt.eprintfln("  field %s[%d]: expected %v actual %v", key, i, outer[i], got[i])
			ok^ = false
		}
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	if !s.ready {
		return false
	}
	ok := true
	for key in row {
		known := false
		for k in KNOWN {
			if k == key {
				known = true
			}
		}
		if !known {
			fmt.eprintfln("  Unexpected_Field: %s", key)
			ok = false
		}
	}
	for k in KNOWN {
		if k == "#meta" {continue}
		if _, found := row[k]; !found {
			fmt.eprintfln("  Missing_Field: %s", k)
			ok = false
		}
	}
	if name, is_str := row["op"].(json.String); !is_str || name != s.op {
		fmt.eprintfln("  field op: expected %v actual %s", row["op"], s.op)
		ok = false
	}
	cmp_int(&ok, row, "a", s.a)
	cmp_int(&ok, row, "b", s.b)
	cmp_int(&ok, row, "c", s.c)

	live, life, ser, rev, ovf := make([]i64, st.MAX_SLOTS, context.temp_allocator), make([]i64, st.MAX_SLOTS, context.temp_allocator), make([]i64, st.MAX_SLOTS, context.temp_allocator), make([]i64, st.MAX_SLOTS, context.temp_allocator), make([]i64, st.MAX_SLOTS, context.temp_allocator)
	rid, ren, qs, kee: [st.MAX_SLOTS][]i64
	pop, opn, pri, was: [st.MAX_SLOTS]i64
	keep_storage: [st.MAX_SLOTS][st.MAX_ROWS]i64
	for i in 0 ..< st.MAX_SLOTS {
		slot := &s.r.slots[i]
		live[i] = 1 if slot.live else 0
		pop[i] = 1 if slot.popover else 0
		opn[i] = 1 if slot.open else 0
		pri[i] = i64(slot.primary)
		was[i] = 1 if s.snap.slots[i].open else 0
		// lifetime: the keep_storage array stays live through cmp_nested below.
		kee[i] = keep_storage[i][:slot.nroutes]
		life[i], ser[i], rev[i] = i64(slot.lifetime), i64(slot.serial), i64(slot.revision)
		ovf[i] = 1 if slot.overflow else 0
		rid[i] = make([]i64, slot.nroutes, context.temp_allocator)
		ren[i] = make([]i64, slot.nroutes, context.temp_allocator)
		for j in 0 ..< slot.nroutes {
			rid[i][j] = i64(slot.routes[j].id)
			ren[i][j] = 1 if slot.routes[j].enabled else 0
			kee[i][j] = 1 if slot.routes[j].keep_open else 0
		}
		qs[i] = make([]i64, slot.count, context.temp_allocator)
		for j in 0 ..< slot.count {
			qs[i][j] = i64(slot.fifo[(slot.head + j) % st.MAX_EVENTS]) // logical order
		}
	}
	cmp_ints(&ok, row, "live", live)
	cmp_ints(&ok, row, "life", life)
	cmp_ints(&ok, row, "ser", ser)
	cmp_ints(&ok, row, "rev", rev)
	cmp_ints(&ok, row, "ovf", ovf)
	cmp_nested(&ok, row, "rid", rid)
	cmp_nested(&ok, row, "ren", ren)
	cmp_nested(&ok, row, "q", qs)
	cmp_ints(&ok, row, "pop", pop[:])
	cmp_ints(&ok, row, "opn", opn[:])
	cmp_ints(&ok, row, "pri", pri[:])
	cmp_ints(&ok, row, "was", was[:])
	cmp_nested(&ok, row, "kee", kee)
	cmp_int(&ok, row, "mut", 1 if s.r.mutation else 0)
	cmp_int(&ok, row, "dsp", 1 if s.r.dispatch else 0)
	cmp_int(&ok, row, "pmp", 1 if s.r.pump else 0)
	cmp_int(&ok, row, "act", 1 if s.r.action else 0)
	cmp_int(&ok, row, "cs", s.cs)
	cmp_int(&ok, row, "cl", s.cl)
	cmp_int(&ok, row, "cr", s.cr)
	cmp_int(&ok, row, "res", s.res)
	cmp_int(&ok, row, "dlv", s.dlv)
	cmp_int(&ok, row, "acc", s.acc)
	cmp_int(&ok, row, "unch", s.unch)
	if pcv, parsed := q.integer(row["pc"]); !parsed || pcv < 0 {
		fmt.eprintln("  field pc: missing or malformed")
		ok = false
	}
	return ok
}

make_model :: proc() -> q.Model(Sut) {
	return q.Model(Sut) {
		selector = "op",
		actions = {
			"init"     = act_init,
			"attach"   = act_attach,
			"update"   = act_update,
			"prepfail" = act_prepfail,
			"detach"   = act_detach,
			"poll"     = act_poll,
			"take"     = act_take,
			"dbegin"   = act_dbegin,
			"dend"     = act_dend,
			"pump"     = act_pump,
			"hold"     = act_hold,
			"release"  = act_release,
			"capture"  = act_capture,
			"send"     = act_send,
			"click"    = act_click,
			"press"    = act_press,
			"dismiss"  = act_dismiss,
		},
		matches = matches,
	}
}

replay_all :: proc(model: q.Model(Sut), paths: []string) -> int {
	for path in paths {
		s: Sut
		before := g_steps
		ok := q.replay(model, &s, path)
		fmt.printfln("TRACE %s steps=%d log=%s", path, g_steps - before, strings.to_string(s.log))
		destroy(&s)
		free_all(context.temp_allocator)
		if !ok {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
		g_traces += 1
	}
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := make_model()
	code := replay_all(model, os.args[1:])
	delete(model.actions)

	if code == 0 {
		parts: strings.Builder
		strings.builder_init(&parts)
		for key, n in g_pairs {
			fmt.sbprintf(&parts, "%s=%d;", key, n)
		}
		fmt.printfln("REPLAY traces=%d steps=%d updates=%d ops=%d pairs=%d", g_traces, g_steps, g_updates, len(g_ops), len(g_pairs))
		fmt.printfln("PAIRS %s", strings.to_string(parts))
		strings.builder_destroy(&parts)
		// Per-kind stimulus counts: `KINDS attach:0=n,...;update:0=n,...;prepfail:0=n,...`
		kinds: strings.Builder
		strings.builder_init(&kinds)
		names := [3]string{"attach", "update", "prepfail"}
		for name, oi in names {
			for k in 0 ..= MAX_KIND {
				fmt.sbprintf(&kinds, "%s:%d=%d;", name, k, g_kinds[oi][k])
			}
		}
		fmt.printfln("KINDS %s", strings.to_string(kinds))
		strings.builder_destroy(&kinds)
	}
	delete(g_backing)
	for key in g_pairs {
		delete(key)
	}
	delete(g_pairs)
	delete(g_ops)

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
