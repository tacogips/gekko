package state

// Portable decisions of the status item facade: value types, spec validation, the
// 16-slot registry with per-slot serials, the bounded FIFO, the reentrancy guards and
// the action routing decision. Base/core only: no AppKit, no globals. The caller owns
// and serializes one Registry. The facade (status_item) and the replay and oracle
// drivers call exactly these procedures.

import "core:unicode/utf8"

MAX_SLOTS :: 16
MAX_SECTIONS :: 16
MAX_ROWS :: 128 // rendered rows including inserted separators
MAX_STRING :: 1024 // UTF-8 bytes
MAX_EVENTS :: 32 // queued events per slot
MAX_DIM :: 512 // icon pixels per side
MAX_TIMEOUT_MS :: 1000
U64_MAX :: max(u64)

Icon :: struct {
	width, height: u32,
	scale:         f64,
	pixels:        []u8,
	template:      bool,
}

Row_Kind :: enum {
	Action,
	Separator,
}

Row :: struct {
	kind:             Row_Kind,
	id:               u64,
	title:            string,
	enabled, checked: bool,
}

Section :: struct {
	rows: []Row,
}

Spec :: struct {
	title, tooltip: string,
	icon:           Icon,
	sections:       []Section,
}

Handle :: struct {
	slot:     u32,
	lifetime: u64,
}

Event :: struct {
	handle:        Handle,
	revision, id: u64,
}

Result :: enum {
	Ok,
	Wrong_Thread,
	Busy,
	Invalid_Handle,
	Bad_Input,
	Capacity,
	Serial_Exhausted,
	Native_Failure,
	Missing_App,
	Existing_App,
	Not_Owner,
	Running,
	Empty,
}

Pump_Status :: enum {
	Idle,
	Dispatched,
}

// ---- guards ----------------------------------------------------------------------

// Entry classes of the reentrancy matrix. `Observe` (poll, take_overflow) acquires none.
Entry :: enum {
	Mutation, // attach, update, detach, begin_accessory
	Observe,
	Dispatch,
	Pump,
	Action,
}

Registry :: struct {
	slots:                                [MAX_SLOTS]Slot,
	mutation, dispatch, pump, action: bool,
}

// Rejects entry when any guard that the class excludes is set. First failing check
// wins; callers test the thread before this.
busy :: proc(r: ^Registry, e: Entry) -> bool {
	switch e {
	case .Mutation, .Observe, .Action:
		return r.mutation || r.action
	case .Dispatch:
		return r.mutation || r.dispatch || r.action
	case .Pump:
		return r.mutation || r.dispatch || r.pump || r.action
	}
	return true
}

// Acquires the guard of the class after the busy check. Observe acquires none.
enter :: proc(r: ^Registry, e: Entry) -> Result {
	if busy(r, e) {
		return .Busy
	}
	switch e {
	case .Mutation:
		r.mutation = true
	case .Dispatch:
		r.dispatch = true
	case .Pump:
		r.pump = true
	case .Action:
		r.action = true
	case .Observe:
	}
	return .Ok
}

// Releases only the flag this class acquired.
leave :: proc(r: ^Registry, e: Entry) {
	switch e {
	case .Mutation:
		r.mutation = false
	case .Dispatch:
		r.dispatch = false
	case .Pump:
		r.pump = false
	case .Action:
		r.action = false
	case .Observe:
	}
}

// ---- validation ------------------------------------------------------------------

valid_string :: proc(s: string) -> bool {
	if len(s) > MAX_STRING {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return utf8.valid_string(s)
}

valid_timeout :: proc(ms: int) -> bool {
	return ms >= 0 && ms <= MAX_TIMEOUT_MS
}

// An absent icon is the exact zero value: both dimensions zero, scale bits +0, nil data
// pointer with zero length and template false. Anything else must be a complete icon.
icon_absent :: proc(ic: Icon) -> bool {
	return ic.width == 0 && ic.height == 0 && transmute(u64)ic.scale == 0 && raw_data(ic.pixels) == nil && len(ic.pixels) == 0 && !ic.template
}

// Exact packed length for accepted dimensions, computed in a widened type.
icon_length :: proc(width, height: u32) -> u64 {
	return u64(width) * u64(height) * 4
}

valid_icon :: proc(ic: Icon) -> bool {
	if icon_absent(ic) {
		return true
	}
	if ic.width < 1 || ic.width > MAX_DIM || ic.height < 1 || ic.height > MAX_DIM {
		return false
	}
	if !(ic.scale >= 1 && ic.scale <= 8) { // false for NaN and infinities
		return false
	}
	if raw_data(ic.pixels) == nil {
		return false
	}
	return u64(len(ic.pixels)) == icon_length(ic.width, ic.height)
}

// One rendered row of a validated menu. Titles are borrowed from the caller's spec.
Flat :: struct {
	kind:             Row_Kind,
	id:               u64,
	title:            string,
	enabled, checked: bool,
}

Plan :: struct {
	n:    int,
	rows: [MAX_ROWS]Flat,
}

plan_has_id :: proc(p: ^Plan, id: u64) -> bool {
	for i in 0 ..< p.n {
		if p.rows[i].kind == .Action && p.rows[i].id == id {
			return true
		}
	}
	return false
}

// Validates sections independently and joins them with one inserted separator each.
// Counts are checked before indexing or summing. Zero sections yield an empty plan.
normalize :: proc(sections: []Section, p: ^Plan) -> bool {
	p.n = 0
	if len(sections) > MAX_SECTIONS {
		return false
	}
	for si in 0 ..< len(sections) {
		rows := sections[si].rows
		if len(rows) == 0 || len(rows) > MAX_ROWS {
			return false
		}
		if si > 0 {
			if p.n >= MAX_ROWS {
				return false
			}
			p.rows[p.n] = Flat{kind = .Separator}
			p.n += 1
		}
		prev_sep := true // a leading separator is rejected like a consecutive one
		for ri in 0 ..< len(rows) {
			row := rows[ri]
			if p.n >= MAX_ROWS {
				return false
			}
			switch row.kind {
			case .Action:
				if row.id == 0 || len(row.title) == 0 || !valid_string(row.title) || plan_has_id(p, row.id) {
					return false
				}
				prev_sep = false
			case .Separator:
				if row.id != 0 || len(row.title) != 0 || row.enabled || row.checked || prev_sep {
					return false
				}
				prev_sep = true
			case:
				return false
			}
			p.rows[p.n] = Flat{row.kind, row.id, row.title, row.enabled, row.checked}
			p.n += 1
		}
		if prev_sep { // trailing separator
			return false
		}
	}
	return true
}

validate_spec :: proc(spec: Spec, p: ^Plan) -> bool {
	if !valid_string(spec.title) || !valid_string(spec.tooltip) || !valid_icon(spec.icon) {
		p.n = 0
		return false
	}
	if !normalize(spec.sections, p) {
		p.n = 0
		return false
	}
	return true
}

// ---- slots -----------------------------------------------------------------------

Route :: struct {
	kind:    Row_Kind,
	id:      u64,
	enabled: bool,
}

Slot :: struct {
	live:     bool,
	lifetime: u64,
	serial:   u64, // monotonic high-water mark, never reset or wrapped
	revision: u64,
	nroutes:  int,
	routes:   [MAX_ROWS]Route,
	head:     int, // ring start
	count:    int,
	fifo:     [MAX_EVENTS]u64,
	overflow: bool,
}

// A handle is valid only with nonzero lifetime, an in-range slot and an equal lifetime
// on a live slot. The slot is never indexed before the range check.
slot_of :: proc(r: ^Registry, h: Handle) -> ^Slot {
	if h.lifetime == 0 || h.slot >= MAX_SLOTS {
		return nil
	}
	s := &r.slots[h.slot]
	if !s.live || s.lifetime != h.lifetime {
		return nil
	}
	return s
}

slot_clear_events :: proc(s: ^Slot) {
	s.head = 0
	s.count = 0
	s.fifo = {}
	s.overflow = false
}

// Lowest vacant index with a spare serial. Capacity when every slot is live, otherwise
// Serial_Exhausted when every vacancy is exhausted.
choose_slot :: proc(r: ^Registry) -> (int, Result) {
	all_live := true
	for i in 0 ..< MAX_SLOTS {
		s := &r.slots[i]
		if !s.live {
			all_live = false
			if s.serial < U64_MAX {
				return i, .Ok
			}
		}
	}
	if all_live {
		return -1, Result.Capacity
	}
	return -1, Result.Serial_Exhausted
}

// A validated, uncommitted publication. Preparing mutates nothing.
Candidate :: struct {
	valid:    bool,
	update:   bool,
	slot:     u32,
	lifetime: u64,
	revision: u64,
	plan:     Plan,
}

abort :: proc(c: ^Candidate) {
	c.valid = false
	c.plan.n = 0
}

// attach: Capacity, Serial_Exhausted, Bad_Input (Missing_App is the facade's).
prepare_attach :: proc(r: ^Registry, spec: Spec, c: ^Candidate) -> Result {
	c.valid = false
	i, res := choose_slot(r)
	if res != .Ok {
		return res
	}
	if !validate_spec(spec, &c.plan) {
		return .Bad_Input
	}
	next := r.slots[i].serial + 1
	c^ = Candidate{valid = true, update = false, slot = u32(i), lifetime = next, revision = next, plan = c.plan}
	return .Ok
}

// update: Invalid_Handle, Serial_Exhausted, Bad_Input.
prepare_update :: proc(r: ^Registry, h: Handle, spec: Spec, c: ^Candidate) -> Result {
	c.valid = false
	s := slot_of(r, h)
	if s == nil {
		return .Invalid_Handle
	}
	if s.serial == U64_MAX {
		return .Serial_Exhausted
	}
	if !validate_spec(spec, &c.plan) {
		return .Bad_Input
	}
	c^ = Candidate{valid = true, update = true, slot = h.slot, lifetime = s.lifetime, revision = s.serial + 1, plan = c.plan}
	return .Ok
}

// Publishes a prepared candidate: advances the serial, installs routes and clears the
// FIFO and overflow. Returns false (changing nothing) when the candidate no longer
// matches the registry. Never allocates or fails otherwise.
commit :: proc(r: ^Registry, c: ^Candidate) -> (Handle, bool) {
	if !c.valid || c.slot >= MAX_SLOTS {
		return {}, false
	}
	s := &r.slots[c.slot]
	if s.serial == U64_MAX || s.serial + 1 != c.revision {
		return {}, false
	}
	if c.update {
		if !s.live || s.lifetime != c.lifetime {
			return {}, false
		}
	} else {
		if s.live {
			return {}, false
		}
		s.lifetime = c.revision
		s.live = true
	}
	s.serial = c.revision
	s.revision = c.revision
	s.nroutes = c.plan.n
	s.routes = {}
	for i in 0 ..< c.plan.n {
		f := c.plan.rows[i]
		s.routes[i] = Route{f.kind, f.id, f.enabled}
	}
	slot_clear_events(s)
	h := Handle{c.slot, s.lifetime}
	c.valid = false
	return h, true
}

// Makes the slot unroutable and clears everything but the serial high-water mark.
detach :: proc(r: ^Registry, h: Handle) -> Result {
	s := slot_of(r, h)
	if s == nil {
		return .Invalid_Handle
	}
	s.live = false
	s.nroutes = 0
	s.routes = {}
	slot_clear_events(s)
	return .Ok
}

// ---- FIFO ------------------------------------------------------------------------

push :: proc(s: ^Slot, id: u64) -> bool {
	if s.count >= MAX_EVENTS {
		return false
	}
	s.fifo[(s.head + s.count) % MAX_EVENTS] = id
	s.count += 1
	return true
}

pop :: proc(s: ^Slot) -> (u64, bool) {
	if s.count == 0 {
		return 0, false
	}
	id := s.fifo[s.head]
	s.fifo[s.head] = 0
	s.head = (s.head + 1) % MAX_EVENTS
	s.count -= 1
	if s.count == 0 {
		s.head = 0
	}
	return id, true
}

// poll: Invalid_Handle, Empty.
poll :: proc(r: ^Registry, h: Handle) -> (Event, Result) {
	s := slot_of(r, h)
	if s == nil {
		return {}, .Invalid_Handle
	}
	id, ok := pop(s)
	if !ok {
		return {}, .Empty
	}
	return Event{handle = h, revision = s.revision, id = id}, .Ok
}

// take_overflow: Invalid_Handle. Returns the prior bit and clears it.
take_overflow :: proc(r: ^Registry, h: Handle) -> (bool, Result) {
	s := slot_of(r, h)
	if s == nil {
		return false, .Invalid_Handle
	}
	prior := s.overflow
	s.overflow = false
	return prior, .Ok
}

// dispatch_one's state half: Invalid_Handle, Bad_Input (nil callback), Empty.
dispatch_pop :: proc(r: ^Registry, h: Handle, have_callback: bool) -> (Event, Result) {
	if slot_of(r, h) == nil {
		return {}, .Invalid_Handle
	}
	if !have_callback {
		return {}, .Bad_Input
	}
	return poll(r, h)
}

// ---- action routing --------------------------------------------------------------

Token :: struct {
	slot:     u32,
	lifetime: u64,
	revision: u64,
}

Send_Outcome :: enum {
	Busy,
	Stale,
	Foreign,
	Invalid_Row,
	Disabled,
	Full,
	Accepted,
}

// Decision with the action guard already acquired by the caller. `receiver_ok` and `row`
// are the native identity resolution: the receiver is the current target, and `row` is
// the route index bound to the exact sender (-1 when no row matches).
send_entered :: proc(r: ^Registry, t: Token, receiver_ok: bool, row: int) -> Send_Outcome {
	if t.slot >= MAX_SLOTS {
		return .Stale
	}
	s := &r.slots[t.slot]
	if !s.live || s.lifetime != t.lifetime || s.revision != t.revision {
		return .Stale
	}
	if !receiver_ok || row < 0 || row >= s.nroutes {
		return .Foreign
	}
	route := s.routes[row]
	if route.kind != .Action || route.id == 0 {
		return .Invalid_Row
	}
	if !route.enabled {
		return .Disabled
	}
	if !push(s, route.id) {
		s.overflow = true
		return .Full
	}
	return .Accepted
}

// Complete decision including the guard transition.
send :: proc(r: ^Registry, t: Token, receiver_ok: bool, row: int) -> Send_Outcome {
	if enter(r, .Action) != .Ok {
		return .Busy
	}
	defer leave(r, .Action)
	return send_entered(r, t, receiver_ok, row)
}
