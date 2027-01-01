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
MAX_STRING :: 1024 // UTF-8 bytes, button titles and action labels
MAX_TOOLTIP :: 16384 // UTF-8 bytes, tooltip only
MAX_EVENTS :: 32 // queued events per slot
MAX_DIM :: 512 // legacy icon and menu image pixels per side
MAX_STRIP_W :: 4096 // widest strip representation
MAX_STRIP_H :: 512 // tallest strip representation
MAX_IMAGE_BYTES :: 16 * 1024 * 1024 // packed image bytes per proposed revision
SCALE_ONE_BITS :: u64(0x3FF0_0000_0000_0000) // 1.0
SCALE_TWO_BITS :: u64(0x4000_0000_0000_0000) // 2.0
MAX_TIMEOUT_MS :: 1000
U64_MAX :: max(u64)

Icon :: struct {
	width, height: u32,
	scale:         f64,
	pixels:        []u8,
	template:      bool,
}

// A 1x member and its exact 2x sibling. Both zero is absence.
Image_Pair :: struct {
	one, two: Icon,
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
	images:           Image_Pair,
	keep_open:        bool,
}

Section :: struct {
	rows: []Row,
}

Spec :: struct {
	title, tooltip: string,
	icon:           Icon,
	sections:       []Section,
	images:         Image_Pair,
	popover:        bool,
	primary_action_id: u64, // zero means no primary action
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

// Byte-limited text rule shared by titles, labels and the tooltip: a non-negative length,
// storage when positive, no NUL and well-formed UTF-8.
valid_text :: proc(s: string, limit: int) -> bool {
	n := len(s)
	if n < 0 || n > limit {
		return false
	}
	if !slice_span_ok(n, raw_data(s), 1) {
		return false
	}
	for i in 0 ..< n {
		if s[i] == 0 {
			return false
		}
	}
	return utf8.valid_string(s)
}

valid_string :: proc(s: string) -> bool {
	return valid_text(s, MAX_STRING)
}

valid_tooltip :: proc(s: string) -> bool {
	return valid_text(s, MAX_TOOLTIP)
}

// Checks a slice descriptor before any traversal: no negative count, storage for a
// positive count, no multiplication overflow and no pointer-end wrap.
slice_span_ok :: proc(count: int, data: rawptr, elem: int) -> bool {
	if count < 0 || elem <= 0 {
		return false
	}
	if count == 0 {
		return true
	}
	if data == nil {
		return false
	}
	n, e := u64(count), u64(elem)
	if n > U64_MAX / e {
		return false
	}
	start := u64(uintptr(data))
	return start <= U64_MAX - n * e
}

valid_timeout :: proc(ms: int) -> bool {
	return ms >= 0 && ms <= MAX_TIMEOUT_MS
}

// An absent icon is the exact zero value: both dimensions zero, scale bits +0, nil data
// pointer with zero length and template false. Anything else must be a complete icon.
icon_absent :: proc(ic: Icon) -> bool {
	return ic.width == 0 && ic.height == 0 && transmute(u64)ic.scale == 0 && raw_data(ic.pixels) == nil && len(ic.pixels) == 0 && !ic.template
}

// Exact packed length for dimensions inside the largest accepted extent. Anything larger
// returns the invalid sentinel U64_MAX, which no accepted length equals.
icon_length :: proc(width, height: u32) -> u64 {
	if width > MAX_STRIP_W || height > MAX_STRIP_H {
		return U64_MAX
	}
	return u64(width) * u64(height) * 4
}

// Cost of one present member inside the given extents: dimensions, descriptor and exact
// packed length. The scale and pairing rules belong to the callers.
present_cost :: proc(ic: Icon, max_w, max_h: u32) -> (cost: u64, ok: bool) {
	if ic.width < 1 || ic.width > max_w || ic.height < 1 || ic.height > max_h {
		return 0, false
	}
	if raw_data(ic.pixels) == nil || !slice_span_ok(len(ic.pixels), raw_data(ic.pixels), 1) {
		return 0, false
	}
	want := icon_length(ic.width, ic.height)
	if want == U64_MAX || u64(len(ic.pixels)) != want {
		return 0, false
	}
	return want, true
}

legacy_scale_ok :: proc(scale: f64) -> bool {
	return scale >= 1 && scale <= 8 // false for NaN and infinities
}

valid_icon :: proc(ic: Icon) -> bool {
	if icon_absent(ic) {
		return true
	}
	if !legacy_scale_ok(ic.scale) {
		return false
	}
	_, ok := present_cost(ic, MAX_DIM, MAX_DIM)
	return ok
}

pair_absent :: proc(p: Image_Pair) -> bool {
	return icon_absent(p.one) && icon_absent(p.two)
}

// One pair of a destination whose second member may be at most max_w by max_h. Absence is
// ok with zero cost and present false. A present pair needs both members, exact scales
// 1.0 then 2.0, equal template, exactly doubled width and height and exact lengths.
pair_cost :: proc(p: Image_Pair, max_w, max_h: u32) -> (cost: u64, present: bool, ok: bool) {
	a1, a2 := icon_absent(p.one), icon_absent(p.two)
	if a1 && a2 {
		return 0, false, true
	}
	if a1 || a2 {
		return 0, false, false
	}
	if transmute(u64)p.one.scale != SCALE_ONE_BITS || transmute(u64)p.two.scale != SCALE_TWO_BITS {
		return 0, false, false
	}
	if p.one.template != p.two.template {
		return 0, false, false
	}
	if u64(p.two.width) != 2 * u64(p.one.width) || u64(p.two.height) != 2 * u64(p.one.height) {
		return 0, false, false
	}
	c1, ok1 := present_cost(p.one, max_w, max_h)
	c2, ok2 := present_cost(p.two, max_w, max_h)
	if !ok1 || !ok2 {
		return 0, false, false
	}
	return c1 + c2, true, true
}

// Takes cost from the remaining allowance, or fails leaving it unchanged.
debit :: proc(remaining: ^u64, cost: u64) -> bool {
	if cost > remaining^ {
		return false
	}
	remaining^ -= cost
	return true
}

// Button media: neither source, the legacy icon alone or one strip pair alone. Debits the
// shared allowance for every present buffer. Both fields are always inspected.
valid_button_media :: proc(spec: Spec, remaining: ^u64) -> bool {
	legacy_ok := valid_icon(spec.icon)
	strip_cost, strip_present, strip_ok := pair_cost(spec.images, MAX_STRIP_W, MAX_STRIP_H)
	if !legacy_ok || !strip_ok {
		return false
	}
	legacy_present := !icon_absent(spec.icon)
	if legacy_present && strip_present {
		return false
	}
	if legacy_present {
		cost, _ := present_cost(spec.icon, MAX_DIM, MAX_DIM)
		return debit(remaining, cost)
	}
	return debit(remaining, strip_cost)
}

// One rendered row of a validated menu. Titles and images are borrowed from the caller's
// spec for the duration of one operation only.
Flat :: struct {
	kind:             Row_Kind,
	id:               u64,
	title:            string,
	enabled, checked: bool,
	images:           Image_Pair,
	keep_open:        bool,
}

Plan :: struct {
	n:    int,
	rows: [MAX_ROWS]Flat,
	popover: bool,
	primary: u64,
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
// Starts with the full image allowance; validate_spec shares the button's remainder.
normalize :: proc(sections: []Section, p: ^Plan) -> bool {
	remaining := u64(MAX_IMAGE_BYTES)
	return normalize_budget(sections, p, &remaining)
}

normalize_budget :: proc(sections: []Section, p: ^Plan, remaining: ^u64) -> (ok: bool) {
	p^ = {}
	defer if !ok {
		p^ = {} // no borrowed title or pixel reference survives a rejection
	}
	if !slice_span_ok(len(sections), raw_data(sections), size_of(Section)) || len(sections) > MAX_SECTIONS {
		return false
	}
	for si in 0 ..< len(sections) {
		rows := sections[si].rows
		if !slice_span_ok(len(rows), raw_data(rows), size_of(Row)) || len(rows) == 0 || len(rows) > MAX_ROWS {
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
				cost, _, cost_ok := pair_cost(row.images, MAX_DIM, MAX_DIM)
				if !cost_ok || !debit(remaining, cost) {
					return false
				}
				prev_sep = false
			case .Separator:
				if row.id != 0 || len(row.title) != 0 || row.enabled || row.checked || prev_sep || !pair_absent(row.images) {
					return false
				}
				prev_sep = true
			case:
				return false
			}
			p.rows[p.n] = Flat {
				kind    = row.kind,
				id      = row.id,
				title   = row.title,
				enabled = row.enabled,
				checked = row.checked,
				images  = row.images,
				keep_open = row.kind == .Action && row.keep_open,
			}
			p.n += 1
		}
		if prev_sep { // trailing separator
			return false
		}
	}
	return true
}

// Rejection leaves an empty plan: no borrowed string or pixel reference survives.
validate_spec :: proc(spec: Spec, p: ^Plan) -> bool {
	remaining := u64(MAX_IMAGE_BYTES)
	if !valid_string(spec.title) || !valid_tooltip(spec.tooltip) || !valid_button_media(spec, &remaining) {
		p^ = {}
		return false
	}
	if !normalize_budget(spec.sections, p, &remaining) {
		p^ = {}
		return false
	}
	p.popover = spec.popover && p.n != 0
	if spec.primary_action_id != 0 && plan_has_id(p, spec.primary_action_id) {
		p.primary = spec.primary_action_id
	}
	return true
}

// ---- slots -----------------------------------------------------------------------

Route :: struct {
	kind:    Row_Kind,
	id:      u64,
	enabled: bool,
	keep_open: bool,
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
	popover, open: bool,
	primary: u64,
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
	c.plan = {}
}

// attach: Capacity, Serial_Exhausted, Bad_Input (Missing_App is the facade's).
prepare_attach :: proc(r: ^Registry, spec: Spec, c: ^Candidate) -> Result {
	abort(c)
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
	abort(c)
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
	s.popover = c.plan.popover
	s.open = c.update && s.open && s.popover
	s.primary = c.plan.primary
	s.nroutes = c.plan.n
	s.routes = {}
	for i in 0 ..< c.plan.n {
		f := c.plan.rows[i]
		s.routes[i] = Route{f.kind, f.id, f.enabled, f.keep_open}
	}
	slot_clear_events(s)
	h := Handle{c.slot, s.lifetime}
	c.valid = false
	c.plan = {} // discard the borrowed plan data
	return h, true
}

// Makes the slot unroutable and clears everything but the serial high-water mark.
detach :: proc(r: ^Registry, h: Handle) -> Result {
	s := slot_of(r, h)
	if s == nil {
		return .Invalid_Handle
	}
	s.live = false
	s.popover, s.open, s.primary = false, false, 0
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
