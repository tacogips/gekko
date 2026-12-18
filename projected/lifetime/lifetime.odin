package gekko_projected_lifetime

// Pure slot-lifetime transitions for the projected pass. This package imports
// nothing platform-specific: production (projected) and the Quint replay
// (projected/replay) both drive this one reducer, so replay needs no GPU.
//
// The numbers mirror projected/lifetime.qnt and proofs/Projected.lean:
// phases 0 idle, 1 reserved, 2 encoded, 3 submitted, 4 discard;
// ops 0 acquire, 1 encode, 2 cancel, 3 submit, 4 poll, 5 partial, 6 destroy.
// `obs` is op-specific native evidence: for ops 0,2,3 obs 1 means
// allocation/reuse success, valid cancellation or confirmed submission and
// obs 0 means refusal; for poll obs 0/1/2 means pending/completed/error.
// Result codes: 0 ok, 1 busy (wrong phase), 2 stale, 3 allocation failure
// (op 0) or pending (ops 2..4), 4 discard required, 5 GPU error,
// 6 exhausted, 7 closed. Admission errors stutter outside this model.

Slot :: struct {
	ph:     int,
	gen:    u64,
	extent: int,
}

Pin :: struct {
	gen:    u64,
	extent: int,
}

// One transition request. `token` is the generation the caller presented
// (0 for acquire/destroy), `size` the opaque extent code for acquire.
Event :: struct {
	op:    int,
	i:     int,
	token: u64,
	size:  int,
	obs:   int,
}

State :: struct {
	live:   bool,
	slots:  [2]Slot,
	pins:   [2]Pin,
	status: int,
	legal:  bool,
	// Generation ceiling injected by the caller: 4 in replay, max(u64) in
	// production. Acquire at the ceiling is Exhausted and never wraps.
	ceiling: u64,
}

EMPTY_SLOT :: Slot{ph = 0, gen = 0, extent = 0}
NONE_HELD :: Pin{gen = 0, extent = 0}

// Fresh initialized state, as after Quint `init`.
fresh :: proc(ceiling: u64) -> State {
	return State{live = true, slots = {EMPTY_SLOT, EMPTY_SLOT}, pins = {NONE_HELD, NONE_HELD}, status = 0, legal = true, ceiling = ceiling}
}

// result mirrors Quint `result`. The caller guarantees 0 <= ev.i <= 1.
result :: proc(slots: [2]Slot, live: bool, ev: Event, ceiling: u64) -> int {
	if !live {
		return 7
	}
	s := slots[ev.i]
	if ev.op == 6 {
		idle := slots[0].ph == 0 && slots[1].ph == 0
		return 0 if idle else 1
	}
	if ev.op == 0 {
		if s.ph != 0 {return 1}
		if s.gen == ceiling {return 6}
		return 3 if ev.obs == 0 else 0
	}
	if s.gen != ev.token || ev.token == 0 {
		return 2
	}
	if ev.op == 1 || ev.op == 5 {
		if s.ph != 1 {return 1}
		return 4 if ev.op == 5 else 0
	}
	if ev.op == 2 {
		if s.ph == 0 || s.ph == 3 {return 1}
		return 3 if ev.obs == 0 else 0
	}
	if ev.op == 3 {
		if s.ph != 2 {return 1}
		return 3 if ev.obs == 0 else 0
	}
	if ev.op == 4 {
		if s.ph != 3 {return 1}
		if ev.obs == 0 {return 3}
		return 5 if ev.obs == 2 else 0
	}
	return 1
}

// advance mirrors Quint `advance` for one slot.
advance :: proc(s: Slot, ev: Event, code: int) -> Slot {
	if code == 4 {
		return Slot{ph = 4, gen = s.gen, extent = s.extent}
	}
	if code == 5 {
		return Slot{ph = 0, gen = s.gen, extent = s.extent}
	}
	if code != 0 {
		return s
	}
	switch ev.op {
	case 0:
		return Slot{ph = 1, gen = s.gen + 1, extent = ev.size}
	case 1:
		return Slot{ph = 2, gen = s.gen, extent = s.extent}
	case 3:
		return Slot{ph = 3, gen = s.gen, extent = s.extent}
	case:
		return Slot{ph = 0, gen = s.gen, extent = s.extent}
	}
}

// apply is Quint `applyEvent`: it advances the selected slot, maintains the
// submitted pin ledger and the legal predicate, and returns the result code.
// The ghost ledger follows actual submit/terminal events independently of
// poll acceptance, exactly as in the model.
apply :: proc(st: ^State, ev: Event) -> int {
	if ev.i < 0 || ev.i > 1 {
		return 2
	}
	s := st.slots[ev.i]
	p := st.pins[ev.i]
	code := result(st.slots, st.live, ev, st.ceiling)
	closing := code == 0 && ev.op == 6
	n := advance(s, ev, code)
	release_pin := ev.op == 4 && p.gen > 0 && ev.token == p.gen && ev.obs != 0
	hold := ev.op == 3 && code == 0
	ledger := p
	if hold {
		ledger = Pin{gen = s.gen, extent = s.extent}
	} else if release_pin {
		ledger = NONE_HELD
	}
	both_idle := st.slots[0].ph == 0 && st.slots[1].ph == 0
	legal := true
	if hold && p.gen != 0 {legal = false}
	if !(p.gen == 0 || release_pin || (s == n && !closing)) {legal = false}
	if !(s.ph == 0 || (s.extent == n.extent && s.gen == n.gen)) {legal = false}
	if !(code == 0 || code == 4 || code == 5 || s == n) {legal = false}
	if closing && !both_idle {legal = false}

	st.live = st.live && !closing
	if closing {
		st.slots = {EMPTY_SLOT, EMPTY_SLOT}
	} else {
		st.slots[ev.i] = n
	}
	st.pins[ev.i] = ledger
	st.status = code
	st.legal = legal
	return code
}
