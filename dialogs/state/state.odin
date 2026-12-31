package dialogs_state

// Pure decisions of the native dialog primitives (contract in
// impl-plans/gekko-dialogs/design.md). No native types, no IO, no allocation. The
// production facade and the replay driver call exactly these procedures.

import "core:unicode/utf8"

MAX_TEXT :: 256 // title, prompt and each label, in bytes
MAX_MESSAGE :: 4096
MIN_CHOICES :: 2
MAX_CHOICES :: 4

// Same members and order as the public dialogs.Result.
Outcome :: enum {
	Accepted,
	Cancelled,
	Invalid,
	Unavailable,
	Allocation,
}

Phase :: enum {
	Idle,
	Pending,
	Done,
}

Kind :: enum {
	Choose,
	Open,
}

// ---- argument validation -------------------------------------------------------------

// Valid UTF-8 without an embedded NUL and within [lo, hi] bytes.
valid_text :: proc(s: string, lo, hi: int) -> bool {
	if len(s) < lo || len(s) > hi {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return utf8.valid_string(s)
}

// The count is judged before any label is indexed.
valid_label_count :: proc(n: int) -> bool {
	return n >= MIN_CHOICES && n <= MAX_CHOICES
}

valid_choose :: proc(title, message: string, labels: []string) -> bool {
	if !valid_label_count(len(labels)) {
		return false
	}
	if !valid_text(title, 1, MAX_TEXT) || !valid_text(message, 0, MAX_MESSAGE) {
		return false
	}
	for l in labels {
		if !valid_text(l, 1, MAX_TEXT) {
			return false
		}
	}
	return true
}

valid_open :: proc(title, prompt: string) -> bool {
	return valid_text(title, 1, MAX_TEXT) && valid_text(prompt, 1, MAX_TEXT)
}

// A file URL authority is acceptable when absent, empty or the local host.
valid_authority :: proc(host: string, present: bool) -> bool {
	return !present || host == "" || host == "localhost"
}

// ---- choice mapping ----------------------------------------------------------------------

// Maps a zero-based native button index to the public outcome. The last button is the
// caller's cancel escape; every index outside 0..count-1 is an unexpected response.
choice_outcome :: proc(count, native: int) -> (Outcome, int) {
	if !valid_label_count(count) || native < 0 || native >= count {
		return .Unavailable, -1
	}
	if native == count - 1 {
		return .Cancelled, -1
	}
	return .Accepted, native
}

// ---- one-shot completion -------------------------------------------------------------------

// The single call in flight. `token` identifies the admission that owns every later
// transition; a transition carrying another token is ignored.
Machine :: struct {
	phase:     Phase,
	kind:      Kind,
	count:     int, // label count of a Choose admission
	token:     u64,
	admitted:  int,
	completed: int,
	result:    Outcome, // pending payload, meaningful in Done
	index:     int,
	has_path:  bool,
}

Admit :: enum {
	Admitted,
	Not_Main,
	Busy,
	Invalid,
}

// Order: thread, in progress, arguments. Only Admitted changes the machine.
admit :: proc(m: ^Machine, main: bool, valid: bool, kind: Kind, count: int) -> (Admit, u64) {
	if !main {
		return .Not_Main, 0
	}
	if m.phase != .Idle {
		return .Busy, 0
	}
	if !valid {
		return .Invalid, 0
	}
	m.token += 1
	m.phase = .Pending
	m.kind = kind
	m.count = count
	m.admitted += 1
	m.result, m.index, m.has_path = .Unavailable, -1, false
	return .Admitted, m.token
}

// The first terminal transition of the owning admission publishes. A result that does
// not satisfy its payload contract is published as Unavailable without a payload.
finish :: proc(m: ^Machine, token: u64, o: Outcome, index: int, has_path: bool) -> bool {
	if m.phase != .Pending || token == 0 || token != m.token {
		return false
	}
	out, idx, hp := o, index, has_path
	switch o {
	case .Accepted:
		ok := false
		switch m.kind {
		case .Choose:
			ok = idx >= 0 && idx <= m.count - 2 && !hp
		case .Open:
			ok = idx == -1 && hp
		}
		if !ok {
			out, idx, hp = .Unavailable, -1, false
		}
	case .Cancelled, .Invalid, .Unavailable, .Allocation:
		idx, hp = -1, false
	}
	m.result, m.index, m.has_path = out, idx, hp
	m.phase = .Done
	m.completed += 1
	return true
}

// Consumes the published value once and resets to Idle.
take :: proc(m: ^Machine, token: u64) -> (o: Outcome, index: int, has_path: bool, ok: bool) {
	if m.phase != .Done || token == 0 || token != m.token {
		return .Unavailable, -1, false, false
	}
	o, index, has_path = m.result, m.index, m.has_path
	m.phase = .Idle
	m.result, m.index, m.has_path = .Unavailable, -1, false
	return o, index, has_path, true
}

// Final reset for every exit of the owning admission. An admission still pending counts
// as completed (without a published value), so admissions and completions stay paired.
release :: proc(m: ^Machine, token: u64) {
	if token != 0 && token == m.token && m.phase != .Idle {
		if m.phase == .Pending {
			m.completed += 1
		}
		m.phase = .Idle
		m.result, m.index, m.has_path = .Unavailable, -1, false
	}
}

// An inactive accessory process must ask to bring its modal window forward.
wants_activation :: proc(accessory, active: bool) -> bool {
	return accessory && !active
}
