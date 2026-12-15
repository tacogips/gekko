#+test
package state

import "core:math"
import "core:testing"

act :: proc(id: u64, title := "x", enabled := true, checked := false) -> Row {
	return Row{kind = .Action, id = id, title = title, enabled = enabled, checked = checked}
}

sep :: proc() -> Row {
	return Row{kind = .Separator}
}

spec_of :: proc(sections: []Section) -> Spec {
	return Spec{sections = sections}
}

attach_ok :: proc(t: ^testing.T, r: ^Registry, sections: []Section) -> Handle {
	c: Candidate
	res := prepare_attach(r, spec_of(sections), &c)
	testing.expect_value(t, res, Result.Ok)
	h, ok := commit(r, &c)
	testing.expect(t, ok)
	return h
}

@(test)
string_limits :: proc(t: ^testing.T) {
	buf: [MAX_STRING + 1]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'a'
	}
	testing.expect(t, valid_string(string(buf[:MAX_STRING])))
	testing.expect(t, !valid_string(string(buf[:MAX_STRING + 1])))
	testing.expect(t, valid_string(""))
	testing.expect(t, valid_string("héllo ✓ 😀"))
	bad := [?]u8{'a', 0xC3}
	testing.expect(t, !valid_string(string(bad[:])))
	nul := [?]u8{'a', 0, 'b'}
	testing.expect(t, !valid_string(string(nul[:])))
	overlong := [?]u8{0xC0, 0x80}
	testing.expect(t, !valid_string(string(overlong[:])))
	surrogate := [?]u8{0xED, 0xA0, 0x80}
	testing.expect(t, !valid_string(string(surrogate[:])))
}

@(test)
icon_rules :: proc(t: ^testing.T) {
	px := make([]u8, 512 * 512 * 4 + 8) // heap: worker thread stacks are small
	defer delete(px)
	good := Icon{width = 2, height = 3, scale = 2, pixels = px[:24]}
	testing.expect(t, valid_icon(Icon{}))
	testing.expect(t, valid_icon(good))
	testing.expect(t, valid_icon(Icon{width = 2, height = 3, scale = 1, pixels = px[:24], template = true}))
	g := good
	g.pixels = px[:23]
	testing.expect(t, !valid_icon(g))
	g.pixels = px[:25]
	testing.expect(t, !valid_icon(g))
	g = good
	g.width = 0
	testing.expect(t, !valid_icon(g))
	g = good
	g.width = 513
	testing.expect(t, !valid_icon(g))
	g.width, g.height = 512, 512
	g.pixels = px[:512 * 512 * 4]
	testing.expect(t, valid_icon(g))
	g.height = 513
	testing.expect(t, !valid_icon(g))
	g = good
	g.width, g.height = 0xFFFF_FFFF, 0xFFFF_FFFF
	testing.expect(t, !valid_icon(g))
	for sc in ([?]f64{0.99, 8.01, 0, -1, math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		g = good
		g.scale = sc
		testing.expect(t, !valid_icon(g))
	}
	for sc in ([?]f64{1, 8, 1.5}) {
		g = good
		g.scale = sc
		testing.expect(t, valid_icon(g))
	}
	// Partial absence: every field alone breaks the all-zero icon.
	testing.expect(t, !valid_icon(Icon{template = true}))
	testing.expect(t, !valid_icon(Icon{scale = 1}))
	testing.expect(t, !valid_icon(Icon{scale = math.copy_sign_f64(0, -1)}))
	testing.expect(t, !valid_icon(Icon{width = 1}))
	testing.expect(t, !valid_icon(Icon{pixels = px[:0]})) // non-nil empty storage
	testing.expect(t, !valid_icon(Icon{pixels = px[:4]}))
}

@(test)
section_normalization :: proc(t: ^testing.T) {
	p: Plan
	a := []Row{act(1), sep(), act(2)}
	b := []Row{act(3, "y", false, true)}
	secs := []Section{{a}, {b}}
	testing.expect(t, normalize(secs, &p))
	testing.expect_value(t, p.n, 5)
	kinds := [?]Row_Kind{.Action, .Separator, .Action, .Separator, .Action}
	ids := [?]u64{1, 0, 2, 0, 3}
	for i in 0 ..< 5 {
		testing.expect_value(t, p.rows[i].kind, kinds[i])
		testing.expect_value(t, p.rows[i].id, ids[i])
	}
	testing.expect(t, !p.rows[4].enabled && p.rows[4].checked)

	testing.expect(t, normalize(nil, &p))
	testing.expect_value(t, p.n, 0)

	cases := [][]Row {
		{},
		{sep()},
		{sep(), act(1)},
		{act(1), sep()},
		{act(1), sep(), sep(), act(2)},
		{act(0)},
		{act(1, "")},
		{act(1), act(1)},
		{Row{kind = .Separator, id = 1}},
		{act(1), Row{kind = .Separator, title = "t"}, act(2)},
		{act(1), Row{kind = .Separator, enabled = true}, act(2)},
		{act(1), Row{kind = .Separator, checked = true}, act(2)},
		{Row{kind = Row_Kind(7), id = 1, title = "x"}},
	}
	for c, i in cases {
		secs1 := []Section{{c}}
		testing.expectf(t, !normalize(secs1, &p), "case %d accepted", i)
	}
	// Duplicate IDs across sections; separator-only section; empty section among valid ones.
	d1, d2 := []Row{act(7)}, []Row{act(7)}
	testing.expect(t, !normalize([]Section{{d1}, {d2}}, &p))
	only := []Row{sep()}
	testing.expect(t, !normalize([]Section{{d1}, {only}}, &p))
	testing.expect(t, !normalize([]Section{{d1}, {}}, &p))
	// Extremal IDs.
	m := []Row{act(U64_MAX), act(1)}
	testing.expect(t, normalize([]Section{{m}}, &p))
	// Section-local validation must not let separators join across sections.
	e1, e2 := []Row{act(1), sep()}, []Row{act(2)}
	testing.expect(t, !normalize([]Section{{e1}, {e2}}, &p))
}

@(test)
count_limits :: proc(t: ^testing.T) {
	p: Plan
	rows: [MAX_ROWS + 1]Row
	for i in 0 ..< len(rows) {
		rows[i] = act(u64(i + 1))
	}
	testing.expect(t, normalize([]Section{{rows[:MAX_ROWS]}}, &p))
	testing.expect_value(t, p.n, MAX_ROWS)
	testing.expect(t, !normalize([]Section{{rows[:MAX_ROWS + 1]}}, &p))
	// 127 rows in two sections need one inserted separator: exactly 128.
	testing.expect(t, normalize([]Section{{rows[:64]}, {rows[64:127]}}, &p))
	testing.expect_value(t, p.n, 128)
	// 64 + 64 rendered 129 once the separator is counted.
	testing.expect(t, !normalize([]Section{{rows[:64]}, {rows[64:128]}}, &p))
	// Sections: 16 allowed, 17 rejected.
	secs: [MAX_SECTIONS + 1]Section
	for i in 0 ..< len(secs) {
		secs[i] = Section{rows[i:i + 1]}
	}
	testing.expect(t, normalize(secs[:MAX_SECTIONS], &p))
	testing.expect_value(t, p.n, 31)
	testing.expect(t, !normalize(secs[:MAX_SECTIONS + 1], &p))
	// Spec level strings.
	buf: [MAX_STRING + 1]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'z'
	}
	testing.expect(t, validate_spec(Spec{title = string(buf[:MAX_STRING]), tooltip = string(buf[:MAX_STRING])}, &p))
	testing.expect(t, !validate_spec(Spec{title = string(buf[:]), }, &p))
	testing.expect(t, validate_spec(Spec{tooltip = string(buf[:])}, &p)) // 1025 bytes: the tooltip limit is separate
	long_title := []Row{act(1, string(buf[:]))}
	testing.expect(t, !validate_spec(spec_of([]Section{{long_title}}), &p))
	testing.expect_value(t, p.n, 0)
}

@(test)
publication_and_serials :: proc(t: ^testing.T) {
	r: Registry
	rows := []Row{act(1), act(2, "b", false)}
	h := attach_ok(t, &r, []Section{{rows}})
	testing.expect_value(t, h, Handle{0, 1})
	s := &r.slots[0]
	testing.expect_value(t, s.serial, u64(1))
	testing.expect_value(t, s.revision, u64(1))
	// Identical content still advances the revision and keeps the lifetime.
	c: Candidate
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{rows}}), &c), Result.Ok)
	h2, ok := commit(&r, &c)
	testing.expect(t, ok)
	testing.expect_value(t, h2, h)
	testing.expect_value(t, s.revision, u64(2))
	testing.expect_value(t, s.lifetime, u64(1))
	// Detach then attach never revives the old handle.
	testing.expect_value(t, detach(&r, h), Result.Ok)
	testing.expect_value(t, detach(&r, h), Result.Invalid_Handle)
	h3 := attach_ok(t, &r, []Section{{rows}})
	testing.expect_value(t, h3, Handle{0, 3})
	_, res := poll(&r, h)
	testing.expect_value(t, res, Result.Invalid_Handle)
	// Invalid handles never index.
	for bad in ([?]Handle{{0, 0}, {16, 3}, {0xFFFF_FFFF, 1}, {1, 1}, {0, 2}}) {
		testing.expect_value(t, detach(&r, bad), Result.Invalid_Handle)
	}
}

@(test)
rejected_update_preserves_everything :: proc(t: ^testing.T) {
	r: Registry
	rows := []Row{act(1), act(2)}
	h := attach_ok(t, &r, []Section{{rows}})
	s := &r.slots[0]
	testing.expect(t, push(s, 1))
	testing.expect(t, push(s, 2))
	s.overflow = true
	before := r
	dup := []Row{act(5), act(5)}
	c: Candidate
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{dup}}), &c), Result.Bad_Input)
	testing.expect(t, !c.valid)
	testing.expect_value(t, r, before)
	// A prepared candidate aborted instead of committed also changes nothing.
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{rows}}), &c), Result.Ok)
	abort(&c)
	testing.expect_value(t, r, before)
	_, ok := commit(&r, &c)
	testing.expect(t, !ok)
	testing.expect_value(t, r, before)
	// Queued events survive and are delivered once.
	e, res := poll(&r, h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, e.id, u64(1))
	// Successful update clears both.
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{rows}}), &c), Result.Ok)
	_, ok = commit(&r, &c)
	testing.expect(t, ok)
	_, res = poll(&r, h)
	testing.expect_value(t, res, Result.Empty)
	ov, res2 := take_overflow(&r, h)
	testing.expect(t, !ov)
	testing.expect_value(t, res2, Result.Ok)
}

@(test)
capacity_and_exhaustion :: proc(t: ^testing.T) {
	r: Registry
	rows := []Row{act(1)}
	secs := []Section{{rows}}
	hs: [MAX_SLOTS]Handle
	for i in 0 ..< MAX_SLOTS {
		hs[i] = attach_ok(t, &r, secs)
		testing.expect_value(t, hs[i].slot, u32(i))
	}
	c: Candidate
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Capacity)
	// Full occupancy wins over a bad spec and over exhaustion.
	bad := []Row{act(0)}
	testing.expect_value(t, prepare_attach(&r, spec_of([]Section{{bad}}), &c), Result.Capacity)
	r.slots[3].serial = U64_MAX
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Capacity)
	r.slots[3].serial = 3
	// Free two; the lower is reused first.
	testing.expect_value(t, detach(&r, hs[9]), Result.Ok)
	testing.expect_value(t, detach(&r, hs[4]), Result.Ok)
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Ok)
	testing.expect_value(t, c.slot, u32(4))
	// Exhausted vacancies are skipped; all exhausted rejects unchanged.
	r.slots[4].serial = U64_MAX
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Ok)
	testing.expect_value(t, c.slot, u32(9))
	r.slots[9].serial = U64_MAX
	before := r
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Serial_Exhausted)
	testing.expect_value(t, prepare_attach(&r, spec_of([]Section{{bad}}), &c), Result.Serial_Exhausted)
	testing.expect_value(t, r, before)
	// Final permitted increment, then update is refused but detach still works.
	r.slots[9].serial = U64_MAX - 1
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &c), Result.Ok)
	testing.expect_value(t, c.lifetime, U64_MAX)
	h, ok := commit(&r, &c)
	testing.expect(t, ok)
	testing.expect_value(t, h, Handle{9, U64_MAX})
	testing.expect_value(t, prepare_update(&r, h, spec_of(secs), &c), Result.Serial_Exhausted)
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{bad}}), &c), Result.Serial_Exhausted)
	testing.expect_value(t, detach(&r, h), Result.Ok)
	testing.expect_value(t, r.slots[9].serial, U64_MAX)
}

@(test)
fifo_semantics :: proc(t: ^testing.T) {
	r: Registry
	rows: [MAX_EVENTS + 4]Row
	for i in 0 ..< len(rows) {
		rows[i] = act(u64(i + 1))
	}
	h := attach_ok(t, &r, []Section{{rows[:]}})
	tok := Token{h.slot, h.lifetime, 1}
	for i in 0 ..< MAX_EVENTS {
		testing.expect_value(t, send(&r, tok, true, i), Send_Outcome.Accepted)
	}
	before := r.slots[0].fifo
	testing.expect_value(t, send(&r, tok, true, MAX_EVENTS), Send_Outcome.Full)
	testing.expect_value(t, r.slots[0].fifo, before)
	// Overflow is sticky through poll; acknowledged twice.
	e, res := poll(&r, h)
	testing.expect_value(t, res, Result.Ok)
	testing.expect_value(t, e.id, u64(1))
	testing.expect_value(t, e.revision, u64(1))
	testing.expect_value(t, e.handle, h)
	ov, _ := take_overflow(&r, h)
	testing.expect(t, ov)
	ov, _ = take_overflow(&r, h)
	testing.expect(t, !ov)
	// Append across the wrap and drain in order.
	testing.expect_value(t, send(&r, tok, true, MAX_EVENTS), Send_Outcome.Accepted)
	for i in 2 ..= MAX_EVENTS + 1 {
		e, res = poll(&r, h)
		testing.expect_value(t, res, Result.Ok)
		testing.expect_value(t, e.id, u64(i))
	}
	_, res = poll(&r, h)
	testing.expect_value(t, res, Result.Empty)
	testing.expect_value(t, send(&r, tok, true, 1), Send_Outcome.Accepted)
	e, res = poll(&r, h)
	testing.expect_value(t, e.id, u64(2))
	// Overflow set on a full queue is also preserved by a failed take (invalid handle).
	_, res = take_overflow(&r, Handle{h.slot, h.lifetime + 1})
	testing.expect_value(t, res, Result.Invalid_Handle)
}

@(test)
send_precedence_and_identity :: proc(t: ^testing.T) {
	r: Registry
	a := []Row{act(10), act(11, "d", false), sep(), act(12)}
	h := attach_ok(t, &r, []Section{{a}})
	good := Token{h.slot, h.lifetime, 1}
	testing.expect_value(t, send(&r, good, true, 0), Send_Outcome.Accepted)
	testing.expect_value(t, send(&r, Token{16, 1, 1}, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, send(&r, Token{1, 1, 1}, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, send(&r, Token{0, 2, 1}, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, send(&r, Token{0, 1, 2}, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, send(&r, good, false, 0), Send_Outcome.Foreign)
	testing.expect_value(t, send(&r, good, true, -1), Send_Outcome.Foreign)
	testing.expect_value(t, send(&r, good, true, 4), Send_Outcome.Foreign)
	testing.expect_value(t, send(&r, good, true, 2), Send_Outcome.Invalid_Row)
	testing.expect_value(t, send(&r, good, true, 1), Send_Outcome.Disabled)
	testing.expect_value(t, r.slots[0].count, 1)
	// Stale beats Foreign beats Invalid_Row; Full still reports at capacity for identity faults.
	for _ in 0 ..< MAX_EVENTS {
		_ = send(&r, good, true, 0)
	}
	testing.expect_value(t, r.slots[0].count, MAX_EVENTS)
	r.slots[0].overflow = false
	testing.expect_value(t, send(&r, good, true, 1), Send_Outcome.Disabled)
	testing.expect_value(t, send(&r, good, false, 0), Send_Outcome.Foreign)
	testing.expect(t, !r.slots[0].overflow)
	testing.expect_value(t, send(&r, good, true, 0), Send_Outcome.Full)
	testing.expect(t, r.slots[0].overflow)
	// A retired revision cannot deliver, even for the same ID.
	c: Candidate
	testing.expect_value(t, prepare_update(&r, h, spec_of([]Section{{a}}), &c), Result.Ok)
	_, ok := commit(&r, &c)
	testing.expect(t, ok)
	testing.expect_value(t, send(&r, good, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, r.slots[0].count, 0)
	testing.expect_value(t, detach(&r, h), Result.Ok)
	testing.expect_value(t, send(&r, Token{0, 1, 2}, true, 0), Send_Outcome.Stale)
}

@(test)
guard_masks :: proc(t: ^testing.T) {
	entries := [?]Entry{.Mutation, .Observe, .Dispatch, .Pump, .Action}
	// rejects[e] lists the guard bits (mutation, dispatch, pump, action) that exclude e.
	excl := [5][4]bool {
		{true, false, false, true},
		{true, false, false, true},
		{true, true, false, true},
		{true, true, true, true},
		{true, false, false, true},
	}
	for mask in 0 ..< 16 {
		for e, ei in entries {
			r: Registry
			r.mutation = mask & 1 != 0
			r.dispatch = mask & 2 != 0
			r.pump = mask & 4 != 0
			r.action = mask & 8 != 0
			bits := [4]bool{r.mutation, r.dispatch, r.pump, r.action}
			want := false
			for k in 0 ..< 4 {
				want ||= excl[ei][k] && bits[k]
			}
			testing.expectf(t, busy(&r, e) == want, "mask %d entry %v", mask, e)
			before := r
			res := enter(&r, e)
			testing.expect_value(t, res, Result.Busy if want else Result.Ok)
			if want {
				testing.expect_value(t, r, before)
			} else {
				leave(&r, e)
				testing.expect_value(t, r, before)
			}
		}
	}
	// A busy send changes nothing and reports Busy before anything else.
	r: Registry
	h := attach_ok(t, &r, []Section{{[]Row{act(1)}}})
	r.mutation = true
	before := r
	testing.expect_value(t, send(&r, Token{h.slot, h.lifetime, 1}, true, 0), Send_Outcome.Busy)
	testing.expect_value(t, r, before)
}

@(test)
dispatch_state_precedence :: proc(t: ^testing.T) {
	r: Registry
	h := attach_ok(t, &r, []Section{{[]Row{act(1)}}})
	testing.expect_value(t, send(&r, Token{h.slot, h.lifetime, 1}, true, 0), Send_Outcome.Accepted)
	_, res := dispatch_pop(&r, Handle{}, false)
	testing.expect_value(t, res, Result.Invalid_Handle)
	_, res = dispatch_pop(&r, h, false)
	testing.expect_value(t, res, Result.Bad_Input)
	testing.expect_value(t, r.slots[0].count, 1) // not consumed
	e, res2 := dispatch_pop(&r, h, true)
	testing.expect_value(t, res2, Result.Ok)
	testing.expect_value(t, e.id, u64(1))
	_, res = dispatch_pop(&r, h, true)
	testing.expect_value(t, res, Result.Empty)
	testing.expect(t, valid_timeout(0) && valid_timeout(1000))
	testing.expect(t, !valid_timeout(-1) && !valid_timeout(1001))
}

@(test)
candidate_commit_guards :: proc(t: ^testing.T) {
	r: Registry
	rows := []Row{act(1)}
	secs := []Section{{rows}}
	a, b: Candidate
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &a), Result.Ok)
	testing.expect_value(t, prepare_attach(&r, spec_of(secs), &b), Result.Ok)
	h, ok := commit(&r, &a)
	testing.expect(t, ok)
	// Two candidates prepared for the same vacant slot: the loser changes nothing.
	before := r
	_, ok = commit(&r, &b)
	testing.expect(t, !ok)
	testing.expect_value(t, r, before)
	// A committed candidate is consumed and cannot publish twice.
	_, ok = commit(&r, &a)
	testing.expect(t, !ok)
	testing.expect_value(t, r, before)
	// An update candidate prepared before a detach never revives the slot.
	testing.expect_value(t, prepare_update(&r, h, spec_of(secs), &a), Result.Ok)
	testing.expect_value(t, detach(&r, h), Result.Ok)
	before = r
	_, ok = commit(&r, &a)
	testing.expect(t, !ok)
	testing.expect_value(t, r, before)
	// An out-of-range candidate slot is refused before indexing.
	b.valid = true
	b.slot = MAX_SLOTS
	_, ok = commit(&r, &b)
	testing.expect(t, !ok)
	testing.expect_value(t, r, before)
}

@(test)
independent_slots :: proc(t: ^testing.T) {
	r: Registry
	h0 := attach_ok(t, &r, []Section{{[]Row{act(1)}}})
	// Recycle slot 0 so its lifetime (2) differs from slot 1's first lifetime (1).
	testing.expect_value(t, detach(&r, h0), Result.Ok)
	h0 = attach_ok(t, &r, []Section{{[]Row{act(1)}}})
	h1 := attach_ok(t, &r, []Section{{[]Row{act(1), act(2)}}})
	testing.expect_value(t, h0.slot, u32(0))
	testing.expect_value(t, h0.lifetime, u64(2))
	testing.expect_value(t, h1.lifetime, u64(1))
	testing.expect_value(t, send(&r, Token{h1.slot, h1.lifetime, 1}, true, 1), Send_Outcome.Accepted)
	_, res := poll(&r, h0)
	testing.expect_value(t, res, Result.Empty)
	// A token from slot 0 with slot 1's lifetime never routes.
	testing.expect_value(t, send(&r, Token{0, h1.lifetime, 1}, true, 0), Send_Outcome.Stale)
	testing.expect_value(t, send(&r, Token{0, h0.lifetime, 2}, true, 0), Send_Outcome.Accepted)
	e0, res0 := poll(&r, h0)
	testing.expect_value(t, res0, Result.Ok)
	testing.expect_value(t, e0.id, u64(1))
	e, _ := poll(&r, h1)
	testing.expect_value(t, e.id, u64(2))
	testing.expect_value(t, detach(&r, h0), Result.Ok)
	testing.expect(t, slot_of(&r, h1) != nil)
}
