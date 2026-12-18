package gekko_pixel_buffer_decisions

// Pure fixed-width layout, path selection, ticket gate and slot lifecycle decisions for the
// CoreVideo importer. No IO, allocator, GPU, CoreVideo or test imports. The façade feeds it
// observations and executes the returned effects exactly once. The same transition contract is
// written in Decisions.lean (proved, and printed as vectors) and lifecycle.qnt (replayed).
//
// Status, Path, Phase, Op and the observation enums have stable numeric encodings that the
// Lean vectors and Quint traces share. Never reorder them.

MAX_SLOTS :: 16
MAX_AXIS :: u64(16384)
FOURCC_BGRA :: u32(0x42475241)
SIGNED_MAX :: u64(max(i64))
COPY_PITCH_LIMIT :: u64(65536)
// Pool-level obligations: state storage, device, cache, two pipelines.
POOL_OBLIGATIONS :: u64(5)

Status :: enum u8 {
	Ok            = 0,
	Owner         = 1,
	Closed        = 2,
	Busy          = 3,
	Input         = 4,
	Format        = 5,
	Dimensions    = 6,
	Layout        = 7,
	Overflow      = 8,
	Not_Shareable = 9,
	Full          = 10,
	Exhausted     = 11,
	Allocation    = 12,
	Mapping       = 13,
	Device        = 14,
	Access        = 15,
	Stale         = 16,
	Duplicate     = 17,
	Phase         = 18,
	Target        = 19,
	Encoding      = 20,
	Pending       = 21,
	GPU_Error     = 22,
}

Path :: enum u8 {
	None   = 0,
	Direct = 1,
	Copy   = 2,
}

// ---- layout ----------------------------------------------------------------------------------

// Raw observations of one borrowed buffer. Unsigned until checked. `extended` is true when any
// extended-pixel count is nonzero. `policy` 0 is Direct_Only and 1 Allow_Copy.
Layout_Input :: struct {
	fourcc:      u32,
	planar:      bool,
	planes:      u64,
	width:       u64,
	height:      u64,
	extended:    bool,
	pitch:       u64,
	data_size:   u64,
	has_surface: bool,
	policy:      u8,
}

// Every field is zero when status is not Ok.
Layout_Plan :: struct {
	status: Status,
	path:   Path,
	row:    u64,
	packed: u64,
	span:   u64,
}

plan_layout :: proc "contextless" (v: Layout_Input) -> Layout_Plan {
	if v.policy > 1 {return {status = .Input}}
	if v.fourcc != FOURCC_BGRA || v.planar || v.planes != 0 {return {status = .Format}}
	if v.width < 1 || v.width > MAX_AXIS || v.height < 1 || v.height > MAX_AXIS {
		return {status = .Dimensions}
	}
	if v.extended {return {status = .Layout}}
	row := 4 * v.width
	if v.pitch < row {return {status = .Layout}}
	// pitch >= row >= 4 here, so the division is defined.
	if v.pitch > SIGNED_MAX || (v.height - 1) > (SIGNED_MAX - row) / v.pitch {
		return {status = .Overflow}
	}
	span := (v.height - 1) * v.pitch + row
	if v.data_size < span {return {status = .Layout}}
	path: Path
	switch {
	case v.has_surface:
		path = .Direct
	case v.policy == 0:
		return {status = .Not_Shareable}
	case v.pitch > COPY_PITCH_LIMIT || v.pitch % 4 != 0:
		return {status = .Layout}
	case:
		path = .Copy
	}
	return {status = .Ok, path = path, row = row, packed = row * v.height, span = span}
}

// ---- lifecycle -------------------------------------------------------------------------------

Phase :: enum u8 {
	Vacant    = 0,
	Ready     = 1,
	Bound     = 2,
	In_Flight = 3,
}

Slot :: struct {
	phase: Phase,
	gen:   u64,
	path:  Path,
}

State :: struct {
	last_epoch:   u64,
	active_owner: u64,
	capacity:     int,
	slots:        [MAX_SLOTS]Slot,
}

Ticket :: struct {
	owner:      u64,
	generation: u64,
	slot:       u32,
}

// What the host's command reports at observation time.
Cmd_Obs :: enum u8 {
	Not_Enqueued = 0,
	Submitted    = 1, // Enqueued, Committed or Scheduled
	Completed    = 2,
	Error        = 3,
	Unknown      = 4,
}

Op :: enum u8 {
	Init    = 0,
	Destroy = 1,
	Acquire = 2,
	Draw    = 3,
	Cancel  = 4,
	Poll    = 5,
}

OP_NAMES :: [Op]string {
	.Init    = "init",
	.Destroy = "destroy",
	.Acquire = "acquire",
	.Draw    = "draw",
	.Cancel  = "cancel",
	.Poll    = "poll",
}

// Native acquisition outcome after layout and slot selection succeeded.
Acquire_Fail :: enum u8 {
	None       = 0,
	Allocation = 1,
	Mapping    = 2,
	Device     = 3,
	Layout     = 4,
	Access     = 5,
}

// Native draw-preparation outcome after the slot proved Ready.
Draw_Fail :: enum u8 {
	None     = 0,
	Input    = 1,
	Device   = 2,
	Target   = 3,
	Encoding = 4,
	Phase    = 5,
}

Step :: struct {
	op:             Op,
	identity_bad:   bool, // nil, copied or wrong-thread pool
	reentrant:      bool,
	// Init
	capacity_arg:   u64,
	renderer_ready: bool,
	init_fail_at:   u8, // 0 none; 1 storage, 3 cache (Mapping), 4/5 pipelines (Encoding); 6 cache and 7 pipeline descriptor object allocation (Allocation)
	// Acquire
	source_nil:     bool,
	layout_status:  Status,
	layout_path:    Path,
	acquire_fail:   Acquire_Fail,
	partial_image:  bool,
	// Draw
	draw_fail:      Draw_Fail,
	// Draw, Cancel, Poll
	ticket:         Ticket,
	cmd:            Cmd_Obs,
}

// Counts of the effects the adapter must execute once each.
Effects :: struct {
	epoch:    u64, // process-wide reservation
	pool_acq: u64,
	pool_rel: u64,
	input_acq: u64,
	input_rel: u64,
	image_acq: u64, // wrapper or owned upload
	image_rel: u64,
	cmd_acq:  u64,
	cmd_rel:  u64,
	submit:   u64, // submit observation edge
	flush:    u64, // CVMetalTextureCacheFlush
}

Result :: struct {
	status: Status,
	index:  u32,
	ticket: Ticket,
	path:   Path,
	fx:     Effects,
}

effects_add :: proc "contextless" (a: ^Effects, b: Effects) {
	a.epoch += b.epoch
	a.pool_acq += b.pool_acq
	a.pool_rel += b.pool_rel
	a.input_acq += b.input_acq
	a.input_rel += b.input_rel
	a.image_acq += b.image_acq
	a.image_rel += b.image_rel
	a.cmd_acq += b.cmd_acq
	a.cmd_rel += b.cmd_rel
	a.submit += b.submit
	a.flush += b.flush
}

@(private)
reject :: proc "contextless" (s: Status) -> Result {
	return {status = s}
}

init_fail_status :: proc "contextless" (at: u8) -> Status {
	switch {
	case at == 3:
		return .Mapping
	case at == 6 || at == 7:
		return .Allocation
	case at >= 4:
		return .Encoding
	}
	return .Allocation
}

// Obligations (storage, device, cache, pipeline A, pipeline B) acquired before `at` failed.
init_fail_prefix :: proc "contextless" (at: u8) -> u64 {
	switch at {
	case 6:
		return 2
	case 7:
		return 3
	}
	return u64(at) - 1
}

@(private)
vacate :: proc "contextless" (sl: ^Slot) {
	sl.phase = .Vacant
	sl.path = .None
}

// Release effects of retiring or cancelling one slot.
@(private)
release_fx :: proc "contextless" (sl: Slot, with_cmd: bool, submit: bool) -> Effects {
	fx := Effects {
		input_rel = 1,
		image_rel = 1,
	}
	if with_cmd {fx.cmd_rel = 1}
	if submit {fx.submit = 1}
	if sl.path == .Direct {fx.flush = 1}
	return fx
}

// Apply one operation. A rejected step never changes `s` and reports zero effects, except a
// post-reservation Init failure which spends exactly one epoch.
apply :: proc "contextless" (s: ^State, st: Step) -> Result {
	if st.identity_bad {return reject(.Owner)}
	if st.reentrant {return reject(.Busy)}
	switch st.op {
	case .Init:
		return apply_init(s, st)
	case .Destroy:
		return apply_destroy(s)
	case .Acquire:
		if s.active_owner == 0 {return reject(.Closed)}
		return apply_acquire(s, st)
	case .Draw, .Cancel, .Poll:
		if s.active_owner == 0 {return reject(.Closed)}
		idx, gate := ticket_gate(s, st.ticket)
		if gate != .Ok {return reject(gate)}
		#partial switch st.op {
		case .Draw:
			return apply_draw(s, st, idx)
		case .Cancel:
			return apply_cancel(s, st, idx)
		}
		return apply_poll(s, st, idx)
	}
	return reject(.Input)
}

@(private)
apply_init :: proc "contextless" (s: ^State, st: Step) -> Result {
	if s.active_owner != 0 {return reject(.Busy)}
	if st.capacity_arg < 1 || st.capacity_arg > MAX_SLOTS || !st.renderer_ready {
		return reject(.Input)
	}
	if s.last_epoch == max(u64) {return reject(.Exhausted)}
	e := s.last_epoch + 1
	s.last_epoch = e
	if st.init_fail_at != 0 {
		n := init_fail_prefix(st.init_fail_at)
		return {
			status = init_fail_status(st.init_fail_at),
			fx = {epoch = 1, pool_acq = n, pool_rel = n},
		}
	}
	s.active_owner = e
	s.capacity = int(st.capacity_arg)
	s.slots = {}
	return {status = .Ok, fx = {epoch = 1, pool_acq = POOL_OBLIGATIONS}}
}

@(private)
apply_destroy :: proc "contextless" (s: ^State) -> Result {
	if s.active_owner == 0 {return {status = .Ok}}
	for i in 0 ..< s.capacity {
		if s.slots[i].phase != .Vacant {return reject(.Busy)}
	}
	s.active_owner = 0
	s.capacity = 0
	s.slots = {}
	return {status = .Ok, fx = {pool_rel = POOL_OBLIGATIONS}}
}

@(private)
apply_acquire :: proc "contextless" (s: ^State, st: Step) -> Result {
	if st.source_nil {return reject(.Input)}
	if st.layout_status != .Ok {return reject(st.layout_status)}
	pick := -1
	any_vacant := false
	for i in 0 ..< s.capacity {
		if s.slots[i].phase == .Vacant {
			any_vacant = true
			if pick < 0 && s.slots[i].gen < max(u64) {pick = i}
		}
	}
	if pick < 0 {return reject(.Exhausted if any_vacant else .Full)}
	if st.acquire_fail != .None {
		fx := Effects {
			input_acq = 1,
			input_rel = 1,
		}
		if st.partial_image {
			fx.image_acq = 1
			fx.image_rel = 1
		}
		if st.layout_path == .Direct {fx.flush = 1}
		status: Status
		switch st.acquire_fail {
		case .None, .Allocation:
			status = .Allocation
		case .Mapping:
			status = .Mapping
		case .Device:
			status = .Device
		case .Layout:
			status = .Layout
		case .Access:
			status = .Access
		}
		return {status = status, fx = fx}
	}
	g := s.slots[pick].gen + 1
	s.slots[pick] = {
		phase = .Ready,
		gen   = g,
		path  = st.layout_path,
	}
	return {
		status = .Ok,
		index = u32(pick),
		ticket = {owner = s.active_owner, generation = g, slot = u32(pick)},
		path = st.layout_path,
		fx = {input_acq = 1, image_acq = 1},
	}
}

// Owner, then index and generation (Stale), then vacant matching generation (Duplicate).
ticket_gate :: proc "contextless" (s: ^State, t: Ticket) -> (idx: int, st: Status) {
	if t.owner != s.active_owner {return 0, .Owner}
	if u64(t.slot) >= u64(s.capacity) || u64(t.slot) >= u64(MAX_SLOTS) || t.generation == 0 {return 0, .Stale}
	sl := s.slots[t.slot]
	if t.generation != sl.gen {return 0, .Stale}
	if sl.phase == .Vacant {return 0, .Duplicate}
	return int(t.slot), .Ok
}

@(private)
apply_draw :: proc "contextless" (s: ^State, st: Step, idx: int) -> Result {
	sl := &s.slots[idx]
	if sl.phase != .Ready {return reject(.Phase)}
	switch st.draw_fail {
	case .None:
	case .Input:
		return reject(.Input)
	case .Device:
		return reject(.Device)
	case .Target:
		return reject(.Target)
	case .Encoding:
		return reject(.Encoding)
	case .Phase:
		return reject(.Phase)
	}
	sl.phase = .Bound
	return {status = .Ok, path = sl.path, fx = {cmd_acq = 1}}
}

@(private)
apply_cancel :: proc "contextless" (s: ^State, st: Step, idx: int) -> Result {
	sl := &s.slots[idx]
	switch sl.phase {
	case .Vacant, .In_Flight:
		return reject(.Phase)
	case .Ready:
		fx := release_fx(sl^, false, false)
		vacate(sl)
		return {status = .Ok, fx = fx}
	case .Bound:
		if st.cmd != .Not_Enqueued {return reject(.Phase)}
		fx := release_fx(sl^, true, false)
		vacate(sl)
		return {status = .Ok, fx = fx}
	}
	return reject(.Phase)
}

@(private)
apply_poll :: proc "contextless" (s: ^State, st: Step, idx: int) -> Result {
	sl := &s.slots[idx]
	if sl.phase == .Ready || sl.phase == .Vacant {return reject(.Phase)}
	#partial switch st.cmd {
	case .Submitted:
		if sl.phase == .Bound {
			sl.phase = .In_Flight
			return {status = .Pending, fx = {submit = 1}}
		}
		return reject(.Pending)
	case .Completed, .Error:
		fx := release_fx(sl^, true, sl.phase == .Bound)
		vacate(sl)
		return {status = .Ok if st.cmd == .Completed else .GPU_Error, fx = fx}
	}
	// Not_Enqueued and unknown observations fail closed as Pending.
	return reject(.Pending)
}

// ---- invariants ------------------------------------------------------------------------------

// Live obligations implied by the state alone. They must equal acquires minus releases.
Live :: struct {
	pool:  u64,
	input: u64,
	image: u64,
	cmd:   u64,
}

live_obligations :: proc "contextless" (s: ^State) -> Live {
	l: Live
	if s.active_owner != 0 {l.pool = POOL_OBLIGATIONS}
	for i in 0 ..< MAX_SLOTS {
		#partial switch s.slots[i].phase {
		case .Ready:
			l.input += 1
			l.image += 1
		case .Bound, .In_Flight:
			l.input += 1
			l.image += 1
			l.cmd += 1
		}
	}
	return l
}

// Structural well-formedness. Returns a reason on violation.
invariant :: proc "contextless" (s: ^State) -> (ok: bool, why: string) {
	if s.active_owner > s.last_epoch {return false, "active owner above last epoch"}
	if s.capacity < 0 || s.capacity > MAX_SLOTS {return false, "capacity out of range"}
	if s.active_owner == 0 && s.capacity != 0 {return false, "closed pool with capacity"}
	if s.active_owner != 0 && s.capacity == 0 {return false, "live pool without capacity"}
	for i in 0 ..< MAX_SLOTS {
		sl := s.slots[i]
		if i >= s.capacity && sl != {} {return false, "slot beyond capacity is not clear"}
		if sl.phase == .Vacant && sl.path != .None {return false, "vacant slot has a path"}
		if sl.phase != .Vacant && (sl.path == .None || sl.gen == 0) {return false, "live slot without path or generation"}
	}
	return true, ""
}

// The difference between acquisitions and releases equals the live obligations.
ledger_balanced :: proc "contextless" (s: ^State, tot: Effects) -> bool {
	l := live_obligations(s)
	return tot.pool_acq - tot.pool_rel == l.pool && tot.input_acq - tot.input_rel == l.input &&
		tot.image_acq - tot.image_rel == l.image && tot.cmd_acq - tot.cmd_rel == l.cmd &&
		tot.pool_acq >= tot.pool_rel && tot.input_acq >= tot.input_rel &&
		tot.image_acq >= tot.image_rel && tot.cmd_acq >= tot.cmd_rel
}
