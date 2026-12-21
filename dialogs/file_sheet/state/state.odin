package file_sheet_state

// Pure decisions of the nonblocking file sheet (contract in impl-plans/gekko-sheets/design.md).
// No native types, no IO, no allocation, no thread query. The production host in
// dialogs/file_sheet and the replay driver in tests/file_sheet/replay call exactly these
// procedures; the host adds only the native calls between them.
//
// Lifecycle of one record (one request, one parent):
//
//   Free -reserve-> Setup -started-> Pending -publish-> Done -poll-> Dying -settle-> Free
//
// Setup may publish inline (a completion during the begin call). Any of cancel, parent
// close or setup rollback moves Setup, Pending or Done to Dying, which consumes the
// handle at once. Native resources (the sheet: panel and creator block, and the close
// observer) are released by `settle`, never while a frame still pins the record.

import "core:unicode/utf8"

MAX_TEXT :: 256 // title and prompt, bytes
MAX_MESSAGE :: 4096
MAX_EXTENSIONS :: 32
MAX_EXTENSION :: 16
MAX_PATH :: 4096 // filesystem representation bytes INCLUDING the terminating NUL
CAPACITY :: 8 // simultaneous records

// ---- argument validation -----------------------------------------------------------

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

// A nonempty bare ASCII alphanumeric suffix: no dot, separator, whitespace or wildcard.
valid_extension :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_EXTENSION {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
			return false
		}
	}
	return true
}

// The whole list is judged before anything native exists. An empty list is unrestricted.
valid_extensions :: proc(list: []string) -> bool {
	if len(list) > MAX_EXTENSIONS {
		return false
	}
	for e in list {
		if !valid_extension(e) {
			return false
		}
	}
	return true
}

valid_options :: proc(title, message, prompt: string, extensions: []string) -> bool {
	return valid_text(title, 0, MAX_TEXT) && valid_text(message, 0, MAX_MESSAGE) &&
		valid_text(prompt, 0, MAX_TEXT) && valid_extensions(extensions)
}

// The length of a NUL terminated filesystem representation that must fit MAX_PATH bytes
// including its NUL. An empty, unterminated or truncated representation is refused.
path_length :: proc(p: [^]u8) -> (n: int, ok: bool) {
	for i in 0 ..< MAX_PATH {
		if p[i] == 0 {
			return i, i > 0
		}
	}
	return 0, false
}

// ---- records -----------------------------------------------------------------------

Phase :: enum u8 {
	Free,
	Setup,
	Pending,
	Done,
	Dying,
}

Status :: enum u8 {
	None,
	Cancelled,
	Failed,
	Chosen,
}

Resource :: enum u8 {
	Sheet, // the panel and the creator's block ownership
	Observer, // the parent close observer
}
Release :: bit_set[Resource; u8]

Record :: struct {
	id:        u64,
	owner:     int,
	phase:     Phase,
	status:    Status,
	len:       int,
	pins:      int,
	live:      Release,
	began:     bool, // the sheet start was sent
	ended:     bool, // the sheet end was requested (at most once)
	claimed:   bool, // a completion owns this record
	path:      [MAX_PATH]u8,
}

Table :: struct {
	rec:      [CAPACITY]Record,
	limit:    int, // usable records, at most CAPACITY
	last:     u64, // last issued request id; ids are process unique and increasing
	acquired: [Resource]int,
	released: [Resource]int,
}

init :: proc(t: ^Table, limit: int) {
	t^ = Table{}
	t.limit = min(max(limit, 0), CAPACITY)
}

// The slot of a request that still holds the id, or -1.
find :: proc(t: ^Table, id: u64) -> int {
	if id == 0 {
		return -1
	}
	for i in 0 ..< t.limit {
		if t.rec[i].phase != .Free && t.rec[i].id == id {
			return i
		}
	}
	return -1
}

// Records not yet Free (what must return to zero) and live native resources.
count_records :: proc(t: ^Table) -> int {
	n := 0
	for i in 0 ..< t.limit {
		if t.rec[i].phase != .Free {
			n += 1
		}
	}
	return n
}

count_live :: proc(t: ^Table, r: Resource) -> int {
	n := 0
	for i in 0 ..< t.limit {
		if t.rec[i].phase != .Free && r in t.rec[i].live {
			n += 1
		}
	}
	return n
}

count_pins :: proc(t: ^Table) -> int {
	n := 0
	for i in 0 ..< t.limit {
		n += t.rec[i].pins
	}
	return n
}

// ---- admission ----------------------------------------------------------------------

Admit :: enum u8 {
	Admitted,
	Not_Main,
	Invalid,
	Busy, // the parent already has a record (including one still being torn down)
	Full, // no record storage left
	Exhausted, // the request id space is used up: fail closed
}

// Order: thread, arguments, parent reservation, storage, id space. Only Admitted changes the
// table. The new record is pinned by the begin frame.
reserve :: proc(t: ^Table, main, valid: bool, owner: int) -> (a: Admit, slot: int, id: u64) {
	if !main {
		return .Not_Main, -1, 0
	}
	if !valid || owner <= 0 {
		return .Invalid, -1, 0
	}
	spare := -1
	for i in 0 ..< t.limit {
		r := &t.rec[i]
		if r.phase == .Free {
			if spare < 0 {
				spare = i
			}
		} else if r.owner == owner {
			return .Busy, -1, 0
		}
	}
	if spare < 0 {
		return .Full, -1, 0
	}
	if t.last == max(u64) {
		return .Exhausted, -1, 0
	}
	t.last += 1
	t.rec[spare] = Record {
		id    = t.last,
		owner = owner,
		phase = .Setup,
		pins  = 1,
	}
	return .Admitted, spare, t.last
}

// Records a native acquisition made during setup. False when the request is no longer in
// setup (revoked by reentry): the caller must release what it just acquired itself.
acquire :: proc(t: ^Table, slot: int, id: u64, r: Resource) -> bool {
	rec := &t.rec[slot]
	if rec.id != id || rec.phase != .Setup || r in rec.live {
		return false
	}
	rec.live += {r}
	t.acquired[r] += 1
	return true
}

// Published BEFORE the sheet start is sent, so an inline completion finds a valid record.
begin_sent :: proc(t: ^Table, slot: int, id: u64) -> bool {
	rec := &t.rec[slot]
	if rec.id != id || rec.phase != .Setup || .Sheet not_in rec.live || rec.began {
		return false
	}
	rec.began = true
	return true
}

// True while the request is the live setup of the id.
in_setup :: proc(t: ^Table, slot: int, id: u64) -> bool {
	rec := &t.rec[slot]
	return rec.id == id && rec.phase == .Setup
}

Started :: enum u8 {
	Pending, // the sheet is presented, awaiting its completion
	Done, // the completion already ran inline; the result waits to be polled
	Revoked, // cancelled or closed during setup: the host rolls everything back
}

started :: proc(t: ^Table, slot: int, id: u64) -> Started {
	rec := &t.rec[slot]
	if rec.id != id {
		return .Revoked
	}
	#partial switch rec.phase {
	case .Setup:
		rec.phase = .Pending
		return .Pending
	case .Pending:
		return .Pending
	case .Done:
		return .Done
	}
	return .Revoked
}

// ---- completion -----------------------------------------------------------------------

// Claims the pending request once, before any native URL is read, and pins it. A duplicate
// or stale id, a request without a sent sheet and a revoked one claim nothing.
claim :: proc(t: ^Table, id: u64) -> (slot: int, ok: bool) {
	slot = find(t, id)
	if slot < 0 {
		return -1, false
	}
	rec := &t.rec[slot]
	if (rec.phase != .Setup && rec.phase != .Pending) || rec.claimed || !rec.began {
		return -1, false
	}
	rec.claimed = true
	rec.pins += 1
	return slot, true
}

// Publishes the claimed result if the request is still current after extraction. A chosen
// path must be nonempty and fit MAX_PATH-1 bytes; anything else is a failure. The bytes are
// copied into the record, so the source may change at once.
publish :: proc(t: ^Table, slot: int, id: u64, status: Status, path: []u8) -> bool {
	rec := &t.rec[slot]
	if rec.id != id || !rec.claimed || (rec.phase != .Setup && rec.phase != .Pending) {
		return false
	}
	s, n := status, len(path)
	if s == .Chosen && (n == 0 || n >= MAX_PATH) {
		s = .Failed
	}
	if s == .None {
		s = .Failed
	}
	if s != .Chosen {
		n = 0
	}
	rec.path = {}
	copy(rec.path[:n], path[:n])
	rec.len = n
	rec.status = s
	rec.phase = .Done
	return true
}

// ---- revocation and consumption -----------------------------------------------------------

Revoke :: struct {
	found:     bool,
	end_sheet: bool, // the attached sheet must be ended, once, after this revocation
}

// Cancel, parent close and setup rollback: consume the handle at once. Never ends a sheet
// that has not been sent, has completed or was already asked to end.
revoke :: proc(t: ^Table, id: u64) -> Revoke {
	slot := find(t, id)
	if slot < 0 {
		return {}
	}
	rec := &t.rec[slot]
	if rec.phase == .Dying {
		return {}
	}
	end := (rec.phase == .Setup || rec.phase == .Pending) && rec.began && !rec.ended
	if end {
		rec.ended = true
	}
	rec.phase = .Dying
	return Revoke{found = true, end_sheet = end}
}

// The record of the parent, whichever request it carries.
close_owner :: proc(t: ^Table, owner: int) -> (rv: Revoke, slot: int) {
	for i in 0 ..< t.limit {
		r := &t.rec[i]
		if r.phase != .Free && r.phase != .Dying && r.owner == owner {
			return revoke(t, r.id), i
		}
	}
	return {}, -1
}

Poll :: enum u8 {
	Stale,
	Pending,
	Cancelled,
	Failed,
	Chosen,
}

// Consumes a terminal result once. Insufficient capacity consumes as Failed without a
// byte. The caller copies `path(t, slot)[:n]` for Chosen BEFORE settling.
poll :: proc(t: ^Table, id: u64, capacity: int) -> (r: Poll, n: int, slot: int) {
	slot = find(t, id)
	if slot < 0 {
		return .Stale, 0, -1
	}
	rec := &t.rec[slot]
	switch rec.phase {
	case .Free, .Dying:
		return .Stale, 0, -1
	case .Setup, .Pending:
		return .Pending, 0, slot
	case .Done:
		switch rec.status {
		case .Chosen:
			if capacity < rec.len {
				r = .Failed
			} else {
				r, n = .Chosen, rec.len
			}
		case .Cancelled:
			r = .Cancelled
		case .Failed, .None:
			r = .Failed
		}
		rec.phase = .Dying
		return r, n, slot
	}
	return .Stale, 0, -1
}

path_bytes :: proc(t: ^Table, slot: int) -> []u8 {
	return t.rec[slot].path[:t.rec[slot].len]
}

// ---- pins and release -----------------------------------------------------------------------

// The physical release of resources of a record nothing pins any more. The sheet goes once
// the request is Done or Dying; the observer only when the handle is consumed (Dying).
// A Dying record without resources becomes Free (and forgets its bytes).
settle :: proc(t: ^Table, slot: int) -> Release {
	rec := &t.rec[slot]
	if rec.pins > 0 || rec.phase == .Free {
		return {}
	}
	rel: Release
	if (rec.phase == .Done || rec.phase == .Dying) && .Sheet in rec.live {
		rec.live -= {.Sheet}
		t.released[.Sheet] += 1
		rel += {.Sheet}
	}
	if rec.phase == .Dying {
		if .Observer in rec.live {
			rec.live -= {.Observer}
			t.released[.Observer] += 1
			rel += {.Observer}
		}
		if rec.live == {} {
			rec^ = {}
		}
	}
	return rel
}

pin :: proc(t: ^Table, slot: int) {
	t.rec[slot].pins += 1
}

unpin :: proc(t: ^Table, slot: int) -> Release {
	if t.rec[slot].pins > 0 {
		t.rec[slot].pins -= 1
	}
	return settle(t, slot)
}
