package gekko_region_blur_lifetime

// Pure ticket ledger for region_blur. No platform import: production and the
// Quint replay (region_blur/replay) drive the same procedures. It mirrors
// region_blur/lifetime.qnt. A refused operation changes nothing.

MAX_CAPACITY :: 8

Result :: enum {
	Ok,
	Busy, // tickets outstanding, or capacity reached
	Invalid_Use, // closed, or opened twice
	Incompatible, // foreign, repeated or unknown ticket
	Exhausted, // serial ceiling reached; serials never wrap
}

Ledger :: struct {
	live:     bool,
	owner:    u64, // instance number, nonzero while live
	next:     u64, // next serial to issue, starts at 1
	capacity: int,
	ceiling:  u64, // largest serial that may be issued
	serials:  [MAX_CAPACITY]u64, // 0 marks a free slot
	count:    int,
}

open :: proc(l: ^Ledger, owner: u64, capacity: int, ceiling: u64) -> Result {
	if l.live || owner == 0 || capacity < 1 || capacity > MAX_CAPACITY {
		return .Invalid_Use
	}
	l^ = Ledger{live = true, owner = owner, next = 1, capacity = capacity, ceiling = ceiling}
	return .Ok
}

// Whether a new serial may be issued now. Changes nothing.
admit :: proc(l: ^Ledger) -> Result {
	switch {
	case !l.live:
		return .Invalid_Use
	case l.count >= l.capacity:
		return .Busy
	case l.next > l.ceiling:
		return .Exhausted
	}
	return .Ok
}

// How one admitted-or-refused frame ends. Only Issued records a ticket.
Finish :: enum {
	Invalid_Use, // closed
	Invisible, // nothing to encode
	Busy,
	Exhausted,
	Scratch_Failed,
	Encode_Failed,
	Issued,
}

// The one decision of how a frame ends, shared by production and the Quint replay. Order:
// liveness, visibility, admission, scratch, every encode, and only then issuance, so a
// refusal or a failure at any step leaves the ledger unchanged. `owner` and `serial` are
// zero unless Issued. The callbacks run at most once each and must not touch the ledger.
finish :: proc(
	l: ^Ledger,
	visible: bool,
	user: rawptr,
	scratch, encode: proc(user: rawptr) -> bool,
) -> (
	owner, serial: u64,
	res: Finish,
) {
	if !l.live {
		return 0, 0, .Invalid_Use
	}
	if !visible {
		return 0, 0, .Invisible
	}
	#partial switch admit(l) {
	case .Busy:
		return 0, 0, .Busy
	case .Exhausted:
		return 0, 0, .Exhausted
	}
	if !scratch(user) {
		return 0, 0, .Scratch_Failed
	}
	if !encode(user) {
		return 0, 0, .Encode_Failed
	}
	issued, issue_res := issue(l)
	assert(issue_res == .Ok, "admitted frame must be issued")
	return l.owner, issued, .Issued
}

// Issue the next serial. A refusal returns 0 and changes nothing.
issue :: proc(l: ^Ledger) -> (serial: u64, res: Result) {
	if res = admit(l); res != .Ok {
		return 0, res
	}
	for &slot in l.serials[:l.capacity] {
		if slot == 0 {
			slot = l.next
			l.next += 1
			l.count += 1
			return slot, .Ok
		}
	}
	return 0, .Busy
}

// The zero ticket is Ok. Any other ticket must be outstanding in this instance.
retire :: proc(l: ^Ledger, owner, serial: u64) -> Result {
	if owner == 0 && serial == 0 {
		return .Ok
	}
	if !l.live {
		return .Invalid_Use
	}
	if owner != l.owner || serial == 0 {
		return .Incompatible
	}
	for &slot in l.serials[:l.capacity] {
		if slot == serial {
			slot = 0
			l.count -= 1
			return .Ok
		}
	}
	return .Incompatible
}

retire_all :: proc(l: ^Ledger) {
	l.serials = {}
	l.count = 0
}

trim :: proc(l: ^Ledger) -> Result {
	if !l.live {
		return .Invalid_Use
	}
	return l.count > 0 ? .Busy : .Ok
}

close :: proc(l: ^Ledger) -> Result {
	if !l.live {
		return .Invalid_Use
	}
	if l.count > 0 {
		return .Busy
	}
	l^ = {}
	return .Ok
}
