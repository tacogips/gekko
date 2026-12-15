package gputest_lifecycle

// Device-free lifecycle transition function shared by the gputest wrapper and the ITF
// replay runner (gputest/replay). It imports nothing: no GPU, Objective-C or Darwin code.
//
// The wrapper owns inline Fixture/Color/Diag/Cmd records and calls `transition` with
// references to the affected records. Replay owns a bounded `State` (two colors, two
// commands, one diagnostic pass) and calls the very same `transition` through `apply`.
// Eligibility is checked before effects. The observed outcome is applied once. A rejected
// request never mutates a record and reports zero effects.
//
// Check order within an operation: identity and generations (.Owner), allowed source and
// live dependencies (.Phase), scope reservation and pin and children conflicts (.Busy),
// arguments (.Bad_Input), generation exhaustion (.Overflow), then the acquisition outcome.
// Inactive slots short-circuit first (see gputest/scopes/design.md, "Ordered guards").

Phase :: enum u8 {
	Empty            = 0,
	Recording        = 1,
	Encoding         = 2,
	Observing        = 3,
	Sealed           = 4,
	Submitted        = 5,
	Completed        = 6,
	Failed           = 7,
	Discard_Required = 8,
}

Storage :: enum u8 {
	None    = 0,
	Shared  = 1,
	Private = 2,
}

Status :: enum u8 {
	Ok              = 0,
	Owner           = 1,
	Phase           = 2,
	Busy            = 3,
	Bad_Input       = 4,
	Overflow        = 5,
	Device_Mismatch = 6,
	Unavailable     = 7,
	Allocation      = 8,
	Observation     = 9,
	Pending         = 10,
	GPU_Error       = 11,
	Not_Staged      = 12,
	Unsupported     = 13, // verified device incapability, produced only by Make_Diag
}

// Exogenous result of the native or allocation step an operation performs after its
// eligibility checks. Success is the default.
Outcome :: enum u8 {
	Success         = 0,
	Bad_Input       = 1,
	Device_Mismatch = 2,
	Overflow        = 3,
	Unavailable     = 4,
	Allocation      = 5,
	Observation     = 6,
	Pending         = 7,
	GPU_Error       = 8,
	Unsupported     = 9, // guarded to Make_Diag: any other operation rejects it as .Bad_Input
}

// Owner-wide exclusive scope reservation (separate from the private observer scope).
Scope :: enum u8 {
	None             = 0,
	Absent           = 1,
	Completed_Borrow = 2,
}

Op :: enum u8 {
	Init,
	Destroy,
	Make_Color,
	Release_Color,
	Make_Diag,
	Release_Diag,
	Begin,
	Renderer,
	Target,
	Diag_Pass,
	Handle,
	Pass,
	Open,
	End,
	Observe_Enter,
	Observe_Exit,
	Stage,
	Commit,
	Wait,
	Take,
	Interval,
	Discard,
	Close,
	Diag_Target, // 23
	Absent_Enter, // 24
	Absent_Exit, // 25
	Completed_Enter, // 26
	Completed_Exit, // 27
}

OP_NAMES :: [Op]string {
	.Init            = "init",
	.Destroy         = "destroy",
	.Make_Color      = "make_color",
	.Release_Color   = "release_color",
	.Make_Diag       = "make_diag",
	.Release_Diag    = "release_diag",
	.Begin           = "begin",
	.Renderer        = "renderer",
	.Target          = "target",
	.Diag_Pass       = "diag_pass",
	.Handle          = "handle",
	.Pass            = "pass",
	.Open            = "open",
	.End             = "end",
	.Observe_Enter   = "observe_enter",
	.Observe_Exit    = "observe_exit",
	.Stage           = "stage",
	.Commit          = "commit",
	.Wait            = "wait",
	.Take            = "take",
	.Interval        = "interval",
	.Discard         = "discard",
	.Close           = "close",
	.Diag_Target     = "diag_target",
	.Absent_Enter    = "absent_enter",
	.Absent_Exit     = "absent_exit",
	.Completed_Enter = "completed_enter",
	.Completed_Exit  = "completed_exit",
}

op_from_name :: proc(name: string) -> (Op, bool) {
	names := OP_NAMES
	for n, op in names {
		if n == name {return op, true}
	}
	return {}, false
}

Fixture :: struct {
	live:     bool,
	gen:      u64,
	next_gen: u64, // initially 1; preserved across destroy and re-init
	children: u64, // live colors + live diagnostics + nonempty commands
	// Exclusive scope reservation. scope_cmd_gen is the designated command generation and is
	// zero exactly when scope is None. observing_count is the number of Observing commands.
	scope:           Scope,
	scope_cmd_gen:   u64,
	observing_count: u64,
}

Color :: struct {
	live:        bool,
	gen:         u64,
	fixture_gen: u64,
	storage:     Storage,
	pin_cmd_gen: u64, // zero when unpinned (generations start at 1)
}

Diag :: struct {
	live:        bool,
	gen:         u64,
	fixture_gen: u64,
	has_target:  bool, // a textured diagnostic owns a target; false for .Missing and when released
}

Cmd :: struct {
	phase:       Phase,
	gen:         u64,
	fixture_gen: u64,
	color_index: int, // -1 when absent
	color_gen:   u64,
	staged:      bool,
	consumed:    bool,
}

// Per-step logical effect counts. Acquire and release count logical owners. Open and end
// count fixture and observed render encoders only.
Effects :: struct {
	acquire: u64,
	release: u64,
	pin:     u64,
	unpin:   u64,
	open:    u64,
	end:     u64,
	blit:    u64,
	submit:  u64,
	wait:    u64,
	copy:    u64,
}

effects_add :: proc(a: ^Effects, b: Effects) {
	a.acquire += b.acquire
	a.release += b.release
	a.pin += b.pin
	a.unpin += b.unpin
	a.open += b.open
	a.end += b.end
	a.blit += b.blit
	a.submit += b.submit
	a.wait += b.wait
	a.copy += b.copy
}

Input :: struct {
	op:                  Op,
	color_index:         int, // begin only: the color to pin
	storage:             Storage, // make_color only
	expected_gen:        u64, // the caller's binding of the acted-on child (or fixture)
	expected_parent_gen: u64, // the caller's binding of the parent (fixture; color for begin)
	identity_mismatch:   bool, // wrong pointer, thread or reciprocal binding
	outcome:             Outcome,
	opens:               u64, // observe_exit: real render encoders opened in scope
	callback_ok:         bool, // observe_exit
	fault:               bool, // observe_exit: instrumentation fault
	imbalance:           bool, // observe_exit: an opened encoder was still unended
	has_target:          bool, // make_diag: the new diagnostic owns a target (every textured kind)
	pipeline_absent:     bool, // absent_enter: !gpu.ready, including any missing readiness component
	callback_nil:        bool, // absent_enter and completed_enter: the supplied callback is nil
}

// References to the records an operation touches. Unused references are nil. `c` is the
// pinned color of a nonempty command (or the begin target); `d` the diagnostic pass.
Records :: struct {
	f: ^Fixture,
	c: ^Color,
	d: ^Diag,
	k: ^Cmd,
}

outcome_status :: proc(o: Outcome) -> Status {
	switch o {
	case .Success:
		return .Ok
	case .Bad_Input:
		return .Bad_Input
	case .Device_Mismatch:
		return .Device_Mismatch
	case .Overflow:
		return .Overflow
	case .Unavailable:
		return .Unavailable
	case .Allocation:
		return .Allocation
	case .Observation:
		return .Observation
	case .Pending:
		return .Pending
	case .GPU_Error:
		return .GPU_Error
	case .Unsupported:
		return .Unsupported
	}
	return .Unavailable
}

// Acquisition ordering shared by every child constructor.
@(private)
gen_exhausted :: proc(f: ^Fixture) -> bool {
	return f.next_gen == max(u64)
}

@(private)
take_gen :: proc(f: ^Fixture) -> u64 {
	g := f.next_gen
	f.next_gen += 1
	return g
}

transition :: proc(r: Records, inp: Input) -> (st: Status, fx: Effects) {
	if r.f == nil {return .Owner, {}}
	if inp.identity_mismatch {return .Owner, {}}
	// Unsupported is a Make_Diag-only outcome. Any other carrier is malformed.
	if inp.outcome == .Unsupported && inp.op != .Make_Diag {return .Bad_Input, {}}
	switch inp.op {
	case .Init, .Destroy, .Renderer:
		return transition_fixture(r.f, inp)
	case .Make_Color, .Release_Color, .Target:
		if r.c == nil {return .Owner, {}}
		return transition_color(r.f, r.c, inp)
	case .Make_Diag, .Release_Diag, .Diag_Pass, .Diag_Target:
		if r.d == nil {return .Owner, {}}
		return transition_diag(r.f, r.d, r.k, r.c, inp)
	case .Begin:
		if r.c == nil || r.k == nil {return .Owner, {}}
		return transition_begin(r.f, r.c, r.k, inp)
	case .Handle, .Pass, .Open, .End, .Observe_Enter, .Observe_Exit, .Stage, .Commit, .Wait, .Take, .Interval, .Discard, .Close,
	     .Absent_Enter, .Absent_Exit, .Completed_Enter, .Completed_Exit:
		if r.k == nil {return .Owner, {}}
		return transition_command(r.f, r.c, r.k, inp)
	}
	return .Owner, {}
}

@(private)
reserved :: proc(f: ^Fixture) -> bool {
	return f.scope != .None
}

@(private)
transition_fixture :: proc(f: ^Fixture, inp: Input) -> (st: Status, fx: Effects) {
	#partial switch inp.op {
	case .Init:
		if f.live {
			if reserved(f) {return .Busy, {}}
			return .Phase, {}
		}
		if gen_exhausted(f) {return .Overflow, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		f.live = true
		f.gen = take_gen(f)
		f.children = 0
		fx.acquire = 1
		return .Ok, fx
	case .Destroy:
		if !f.live {return .Ok, {}}
		if inp.expected_gen != f.gen {return .Owner, {}}
		if reserved(f) {return .Busy, {}}
		if f.children != 0 {return .Busy, {}}
		f.live = false
		fx.release = 1
		return .Ok, fx
	case .Renderer:
		if inp.expected_gen != f.gen {return .Owner, {}}
		if !f.live {return .Phase, {}}
		return .Ok, {}
	}
	return .Owner, {}
}

@(private)
transition_color :: proc(f: ^Fixture, c: ^Color, inp: Input) -> (st: Status, fx: Effects) {
	// An inactive slot short-circuits before any parent or scope read.
	if inp.op == .Release_Color && !c.live {return .Ok, {}}
	if inp.expected_parent_gen != f.gen {return .Owner, {}}
	#partial switch inp.op {
	case .Make_Color:
		if reserved(f) {return .Busy, {}}
		if !f.live || c.live {return .Phase, {}}
		if inp.storage != .Shared && inp.storage != .Private {return .Bad_Input, {}}
		if gen_exhausted(f) {return .Overflow, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		c.live = true
		c.gen = take_gen(f)
		c.fixture_gen = f.gen
		c.storage = inp.storage
		c.pin_cmd_gen = 0
		f.children += 1
		fx.acquire = 1
		return .Ok, fx
	case .Release_Color:
		if inp.expected_gen != c.gen || c.fixture_gen != f.gen {return .Owner, {}}
		if reserved(f) {return .Busy, {}}
		if c.pin_cmd_gen != 0 {return .Busy, {}}
		c.live = false
		c.storage = .None
		c.fixture_gen = 0
		f.children -= 1
		fx.release = 1
		return .Ok, fx
	case .Target:
		if inp.expected_gen != c.gen || c.fixture_gen != f.gen {return .Owner, {}}
		if !c.live {return .Phase, {}}
		return .Ok, {}
	}
	return .Owner, {}
}

@(private)
transition_diag :: proc(f: ^Fixture, d: ^Diag, k: ^Cmd, c: ^Color, inp: Input) -> (st: Status, fx: Effects) {
	#partial switch inp.op {
	case .Make_Diag:
		if inp.expected_parent_gen != f.gen {return .Owner, {}}
		if reserved(f) {return .Busy, {}}
		if !f.live || d.live {return .Phase, {}}
		if gen_exhausted(f) {return .Overflow, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		d.live = true
		d.gen = take_gen(f)
		d.fixture_gen = f.gen
		d.has_target = inp.has_target
		f.children += 1
		fx.acquire = 1
		return .Ok, fx
	case .Release_Diag:
		if !d.live {return .Ok, {}}
		if inp.expected_parent_gen != f.gen {return .Owner, {}}
		if inp.expected_gen != d.gen || d.fixture_gen != f.gen {return .Owner, {}}
		if reserved(f) {return .Busy, {}}
		d.live = false
		d.fixture_gen = 0
		d.has_target = false
		f.children -= 1
		fx.release = 1
		return .Ok, fx
	case .Diag_Pass:
		if !d.live || k == nil || k.phase == .Empty {return .Phase, {}}
		if inp.expected_parent_gen != f.gen {return .Owner, {}}
		if inp.expected_gen != d.gen || d.fixture_gen != f.gen || k.fixture_gen != f.gen {return .Owner, {}}
		if !f.live {return .Phase, {}}
		if reserved(f) {return .Busy, {}}
		if k.phase != .Recording {return .Phase, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		return .Ok, {}
	case .Diag_Target:
		// Read-only: allowed during any reservation. Needs only F and D.
		if !d.live {return .Phase, {}}
		if inp.expected_parent_gen != f.gen {return .Owner, {}}
		if inp.expected_gen != d.gen || d.fixture_gen != f.gen {return .Owner, {}}
		if d.gen == 0 || d.gen >= f.next_gen || f.gen == 0 || f.gen >= f.next_gen {return .Owner, {}}
		if !f.live {return .Phase, {}}
		if !d.has_target {return .Phase, {}}
		return .Ok, {}
	}
	return .Owner, {}
}

@(private)
transition_begin :: proc(f: ^Fixture, c: ^Color, k: ^Cmd, inp: Input) -> (st: Status, fx: Effects) {
	if inp.expected_parent_gen != c.gen || (c.live && c.fixture_gen != f.gen) {return .Owner, {}}
	if reserved(f) {return .Busy, {}}
	if !f.live || !c.live || k.phase != .Empty {return .Phase, {}}
	if c.pin_cmd_gen != 0 {return .Busy, {}}
	if inp.color_index < 0 || inp.color_index > 1 {return .Bad_Input, {}}
	if gen_exhausted(f) {return .Overflow, {}}
	if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
	k.gen = take_gen(f)
	k.phase = .Recording
	k.fixture_gen = f.gen
	k.color_index = inp.color_index
	k.color_gen = c.gen
	k.staged = false
	k.consumed = false
	c.pin_cmd_gen = k.gen
	f.children += 1
	fx.acquire = 1
	fx.pin = 1
	return .Ok, fx
}

@(private)
release_command :: proc(f: ^Fixture, c: ^Color, k: ^Cmd, fx: ^Effects) {
	k.phase = .Empty
	k.fixture_gen = 0
	k.color_index = -1
	k.color_gen = 0
	k.staged = false
	k.consumed = false
	c.pin_cmd_gen = 0
	f.children -= 1
	fx.unpin += 1
	fx.release += 1
}

@(private)
is_scope_exit :: proc(op: Op) -> bool {
	return op == .Absent_Exit || op == .Completed_Exit
}

@(private)
transition_command :: proc(f: ^Fixture, c: ^Color, k: ^Cmd, inp: Input) -> (st: Status, fx: Effects) {
	// Rule 1: empty slot.
	if k.phase == .Empty {
		if inp.op == .Discard || inp.op == .Close {return .Ok, {}}
		return .Phase, {}
	}
	// Rule 2: expected generations, reciprocal links and allocated ranges.
	if inp.expected_gen != k.gen || inp.expected_parent_gen != f.gen || k.fixture_gen != f.gen {return .Owner, {}}
	if c == nil || !c.live || c.gen != k.color_gen || c.pin_cmd_gen != k.gen || c.fixture_gen != f.gen {return .Owner, {}}
	if k.gen == 0 || k.gen >= f.next_gen || f.gen == 0 || c.gen == 0 || c.gen >= f.next_gen {return .Owner, {}}
	if !f.live {return .Phase, {}}

	// Rule 4: scope exits.
	if is_scope_exit(inp.op) {
		if !reserved(f) {return .Phase, {}}
		want := Scope.Absent if inp.op == .Absent_Exit else Scope.Completed_Borrow
		if f.scope != want || k.gen != f.scope_cmd_gen {return .Busy, {}}
		if inp.op == .Absent_Exit {
			if f.observing_count != 0 || k.phase == .Observing {return .Busy, {}}
			if k.phase != .Recording && k.phase != .Discard_Required {return .Phase, {}}
		} else if k.phase != .Completed {
			return .Phase, {}
		}
		f.scope = .None
		f.scope_cmd_gen = 0
		return .Ok, {}
	}

	// Rule 3: reservation. Only the designated command's observer pair runs under Absent.
	if reserved(f) {
		designated := f.scope == .Absent && k.gen == f.scope_cmd_gen
		if !(designated && (inp.op == .Observe_Enter || inp.op == .Observe_Exit)) {return .Busy, {}}
	}

	#partial switch inp.op {
	case .Handle:
		if k.phase != .Recording && k.phase != .Encoding && k.phase != .Sealed {return .Phase, {}}
		return .Ok, {}
	case .Pass:
		if k.phase != .Recording {return .Phase, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		return .Ok, {}
	case .Open:
		if k.phase != .Recording {return .Phase, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		k.phase = .Encoding
		fx.open = 1
		return .Ok, fx
	case .End:
		if k.phase != .Encoding {return .Phase, {}}
		k.phase = .Recording
		fx.end = 1
		return .Ok, fx
	case .Observe_Enter:
		if k.phase != .Recording {return .Phase, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		k.phase = .Observing
		if f.observing_count < max(u64) {f.observing_count += 1}
		return .Ok, {}
	case .Observe_Exit:
		if k.phase != .Observing {return .Phase, {}}
		// Every actual exit balances its accepted enter, including exits reporting .Observation.
		if f.observing_count > 0 {f.observing_count -= 1}
		fx.open = inp.opens
		fx.end = inp.opens
		if inp.fault || inp.imbalance {
			k.phase = .Discard_Required
			return .Observation, fx
		}
		if !inp.callback_ok && inp.opens > 0 {
			k.phase = .Discard_Required
			return .Ok, fx
		}
		k.phase = .Recording
		return .Ok, fx
	case .Stage:
		if k.phase != .Recording || k.staged {return .Phase, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		k.phase = .Sealed
		k.staged = true
		fx.blit = 1
		return .Ok, fx
	case .Commit:
		if k.phase != .Recording && k.phase != .Sealed {return .Phase, {}}
		k.phase = .Submitted
		fx.submit = 1
		return .Ok, fx
	case .Wait:
		if k.phase != .Submitted {return .Phase, {}}
		fx.wait = 1
		#partial switch inp.outcome {
		case .Pending:
			return .Pending, fx
		case .GPU_Error:
			k.phase = .Failed
			return .GPU_Error, fx
		}
		k.phase = .Completed
		return .Ok, fx
	case .Take:
		if k.phase != .Completed || k.consumed {return .Phase, {}}
		if !k.staged && c.storage != .Shared {return .Not_Staged, {}}
		if s := outcome_status(inp.outcome); s != .Ok {return s, {}}
		k.consumed = true
		fx.copy = 1
		return .Ok, fx
	case .Interval:
		if k.phase != .Completed {return .Phase, {}}
		return .Ok, {}
	case .Discard:
		#partial switch k.phase {
		case .Recording, .Sealed, .Discard_Required:
		case .Encoding:
			fx.end = 1
		case:
			return .Phase, {}
		}
		release_command(f, c, k, &fx)
		return .Ok, fx
	case .Close:
		if k.phase != .Completed && k.phase != .Failed {return .Phase, {}}
		release_command(f, c, k, &fx)
		return .Ok, fx
	case .Absent_Enter:
		// Reached only unreserved. Source, then outstanding observers, then arguments.
		if k.phase != .Recording || inp.pipeline_absent {return .Phase, {}}
		if f.observing_count != 0 {return .Busy, {}}
		if inp.callback_nil {return .Bad_Input, {}}
		f.scope = .Absent
		f.scope_cmd_gen = k.gen
		return .Ok, {}
	case .Completed_Enter:
		if k.phase != .Completed {return .Phase, {}}
		if f.observing_count != 0 {return .Busy, {}}
		if inp.callback_nil {return .Bad_Input, {}}
		f.scope = .Completed_Borrow
		f.scope_cmd_gen = k.gen
		return .Ok, {}
	}
	return .Owner, {}
}

// ---- bounded state for replay and directed tests ------------------------------------

State :: struct {
	f: Fixture,
	c: [2]Color,
	d: Diag,
	k: [2]Cmd,
}

initial :: proc() -> State {
	s: State
	s.f.next_gen = 1
	s.k[0].color_index = -1
	s.k[1].color_index = -1
	return s
}

// Step addresses a slot: the color for color ops, the command for command ops (begin
// selects its color through Input.color_index), ignored for fixture and diagnostic ops.
Step :: struct {
	slot: int,
	inp:  Input,
}

apply :: proc(s: ^State, step: Step) -> (st: Status, fx: Effects) {
	r := Records{f = &s.f, d = &s.d}
	inp := step.inp
	switch inp.op {
	case .Init, .Destroy, .Renderer, .Make_Diag, .Release_Diag, .Diag_Target:
	case .Make_Color, .Release_Color, .Target:
		if step.slot < 0 || step.slot > 1 {return .Bad_Input, {}}
		r.c = &s.c[step.slot]
	case .Begin:
		if step.slot < 0 || step.slot > 1 || inp.color_index < 0 || inp.color_index > 1 {return .Bad_Input, {}}
		r.k = &s.k[step.slot]
		r.c = &s.c[inp.color_index]
	case .Diag_Pass, .Handle, .Pass, .Open, .End, .Observe_Enter, .Observe_Exit, .Stage, .Commit, .Wait, .Take, .Interval, .Discard, .Close,
	     .Absent_Enter, .Absent_Exit, .Completed_Enter, .Completed_Exit:
		if step.slot < 0 || step.slot > 1 {return .Bad_Input, {}}
		r.k = &s.k[step.slot]
		if r.k.phase != .Empty && r.k.color_index >= 0 && r.k.color_index <= 1 {
			r.c = &s.c[r.k.color_index]
		}
	}
	return transition(r, inp)
}

live_children :: proc(s: ^State) -> u64 {
	n: u64
	for c in s.c {
		if c.live {n += 1}
	}
	if s.d.live {n += 1}
	for k in s.k {
		if k.phase != .Empty {n += 1}
	}
	return n
}

// Structural invariants of a snapshot. Returns a description of the first violation.
invariant :: proc(s: ^State) -> (ok: bool, why: string) {
	if s.f.children != live_children(s) {return false, "children != live colors + diagnostics + nonempty commands"}
	if s.f.next_gen == 0 {return false, "next_gen is zero"}
	if !s.f.live && s.f.children != 0 {return false, "inactive fixture has children"}
	pins: [2]int
	observing: u64
	for k, i in s.k {
		if k.phase == .Empty {
			if k.color_index != -1 || k.staged || k.consumed || k.color_gen != 0 {return false, "empty command holds payload"}
			continue
		}
		if k.color_index < 0 || k.color_index > 1 {return false, "command without color"}
		c := s.c[k.color_index]
		if !c.live || c.gen != k.color_gen || c.pin_cmd_gen != k.gen {return false, "pin conservation: command not reciprocally pinned"}
		if k.fixture_gen != s.f.gen || k.gen == 0 || k.gen >= s.f.next_gen {return false, "command identity"}
		if k.consumed && k.phase != .Completed {return false, "consumed outside Completed"}
		if k.staged && (k.phase == .Recording || k.phase == .Encoding || k.phase == .Observing) {return false, "staged before sealing"}
		if k.phase == .Observing {observing += 1}
		pins[k.color_index] += 1
		_ = i
	}
	for c, i in s.c {
		if c.pin_cmd_gen != 0 {
			if pins[i] != 1 {return false, "pin conservation: pinned color has no unique command"}
			if !c.live {return false, "pinned dead color"}
		} else if pins[i] != 0 {
			return false, "pin conservation: unpinned color has a command"
		}
		if c.live && (c.storage == .None || c.fixture_gen != s.f.gen) {return false, "color identity"}
	}
	if s.d.live && s.d.fixture_gen != s.f.gen {return false, "diagnostic identity"}
	if s.d.has_target && !s.d.live {return false, "diagnostic target without a live diagnostic"}
	if s.k[0].phase != .Empty && s.k[1].phase != .Empty && s.k[0].color_index == s.k[1].color_index {
		return false, "two commands pin one color"
	}
	if s.f.observing_count != observing {return false, "observing_count != number of Observing commands"}
	if (s.f.scope == .None) != (s.f.scope_cmd_gen == 0) {return false, "scope designation: None iff scope_cmd_gen is zero"}
	if s.f.scope != .None {
		if !s.f.live {return false, "active scope on an inactive fixture"}
		matches := 0
		for k in s.k {
			if k.phase != .Empty && k.gen == s.f.scope_cmd_gen {
				matches += 1
				switch s.f.scope {
				case .Absent:
					if k.phase != .Recording && k.phase != .Observing && k.phase != .Discard_Required {
						return false, "absent scope command in a disallowed phase"
					}
				case .Completed_Borrow:
					if k.phase != .Completed {return false, "completed borrow command outside Completed"}
				case .None:
				}
			}
		}
		if matches != 1 {return false, "active scope without exactly one designated command"}
		for k in s.k {
			if k.phase == .Observing && (s.f.scope != .Absent || k.gen != s.f.scope_cmd_gen) {
				return false, "only the designated command may observe during a scope"
			}
		}
	}
	return true, ""
}
