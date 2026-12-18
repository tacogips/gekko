package retirement

// Portable decision package for retained window retirement. Platform free: no
// window, Metal, AppKit or GPU imports. The `window` driver and the relative
// import replay both call `start`, `step` and `delay` directly. Semantics are
// exactly the Lean declarations in proofs/Retirement.lean (Nat debt is carried
// as u32 here; step only compares debt and remaining, so no overflow differs).

Phase :: enum u8 {
	Waiting,
	Releasing,
	Done,
}

Effect :: enum u8 {
	Hold,
	Release,
	Destroy,
}

State :: struct {
	phase: Phase,
	debt:  u32,
	timed: bool,
}

Event_Kind :: enum u8 {
	Sample,
	Returned,
}

// Sample(remaining, expired, ready), or the Returned acknowledgement that a
// completed dependent release happened. `expired` is bit 0 and `ready`
// (host consent) is bit 1 in the Quint model.
Event :: struct {
	kind:      Event_Kind,
	remaining: u32,
	expired:   bool,
	ready:     bool,
}

sample :: proc(remaining: u32, expired: bool, ready: bool) -> Event {
	return Event{kind = .Sample, remaining = remaining, expired = expired, ready = ready}
}

returned :: proc() -> Event {
	return Event{kind = .Returned}
}

start :: proc(n: u32) -> State {
	return State{phase = .Waiting, debt = n, timed = false}
}

// The only decision procedure. Total: an inapplicable event is the identity
// with Hold. A sample larger than the stored debt is stale and ignored.
step :: proc(s: State, e: Event) -> (State, Effect) {
	if s.phase == .Waiting {
		if e.kind != .Sample {
			return s, .Hold
		}
		if e.remaining > s.debt {
			return s, .Hold
		}
		if e.remaining == 0 {
			if e.ready {
				return State{phase = .Releasing, debt = 0, timed = s.timed}, .Release
			}
			return State{phase = .Waiting, debt = 0, timed = s.timed}, .Hold
		}
		return State{phase = .Waiting, debt = e.remaining, timed = s.timed || e.expired}, .Hold
	}
	if s.phase == .Releasing && e.kind == .Returned {
		return State{phase = .Done, debt = s.debt, timed = s.timed}, .Destroy
	}
	return s, .Hold
}

// Bounded sleep cap: 0 with no slots left, elapsed at or past budget, or a
// nonpositive remainder; otherwise min(1ms, budget - elapsed). Mirrors the
// Lean `delay` (natural subtraction saturates at zero).
delay :: proc(budget_ns: i64, elapsed_ns: i64, slots: u32) -> i64 {
	if slots == 0 {
		return 0
	}
	remaining := budget_ns - elapsed_ns
	if remaining < 0 {
		remaining = 0
	}
	return min(i64(1_000_000), remaining)
}

// Numeric phase for differential vectors: Waiting 0, Releasing 1, Done 2.
vector_phase :: proc(p: Phase) -> u32 {
	if p == .Releasing {
		return 1
	}
	if p == .Done {
		return 2
	}
	return 0
}

// Numeric effect for differential vectors: Hold 0, Release 1, Destroy 2.
vector_effect :: proc(fx: Effect) -> u32 {
	if fx == .Release {
		return 1
	}
	if fx == .Destroy {
		return 2
	}
	return 0
}

// One differential vector row, structured exactly like Retirement.vector in
// proofs/Retirement.lean: (phase, debt, timed, effect) as numbers.
vector :: proc(p: u32, d: u32, t: u32, op: u32, n: u32, late: u32, ready: u32) -> (ph: u32, debt: u32, timed: bool, fx: Effect) {
	phase := Phase.Waiting
	if p == 1 {
		phase = .Releasing
	} else if p != 0 {
		phase = .Done
	}
	e := sample(n, late == 1, ready == 1) if op == 0 else returned()
	s, f := step(State{phase = phase, debt = d, timed = t == 1}, e)
	return vector_phase(s.phase), s.debt, s.timed, f
}
