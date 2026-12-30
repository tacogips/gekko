#+build darwin
package gekko_text_panes

import "base:runtime"
import "core:strings"
import ime "../ime"

MAX_PANES :: 16
MAX_PARTS :: 64
Id :: distinct u64
Resolve :: enum u8 {Unset, Commit, Cancel}
Error :: enum u8 {
	None, Not_Main_Thread, Not_Ready, Bad_Config, Root_Is_Client, Class, Full, Allocation,
	Unknown, No_Client, No_Resolve, Composing, Refused, Busy, Bad_Placement,
}

Client :: struct {
	user:    rawptr, // lifetime: the caller owns this through entry to closed.
	resolve: proc(user: rawptr, how: Resolve) -> bool,
	focus:   proc(user: rawptr, focused: bool),
	closed:  proc(user: rawptr), // detach the session before freeing it.
}
Pane_Config :: struct {
	name:    string, // copied by open
	resolve: Resolve,
	client:  Client,
}
Group_Config :: struct {
	user: rawptr, // lifetime: the caller owns this until group_destroy succeeds.
	wake: proc(user: rawptr), // arrange service from outside any callback.
}

@(private)
Phase :: enum u8 {Free, Open, Closing, Closed, Retired}

@(private)
Pane :: struct {
	g:          ^Group, // lifetime: stable caller storage until group_destroy.
	view:       rawptr, // lifetime: owned by the group through sweep.
	id:         Id,
	phase:      Phase,
	depth:      int,
	resolving:  bool,
	policy:     Resolve,
	client:     Client,
	gate:       ime.Gate,
	name:       string,
	parts:      [MAX_PARTS]ime.Rect,
	part_count: int,
}

Group :: struct {
	root:      rawptr, // lifetime: borrowed from the host until group_destroy.
	config:    Group_Config,
	ctx:       runtime.Context,
	allocator: runtime.Allocator,
	slots:     [MAX_PANES]Pane,
	serial:    u64,
	current:   Id,
	pending:   Id,
	has_move:  bool,
	move_seq:  u64,
	moving:    int,
	waking:    bool,
	destroying: bool,
	pressed:   proc() -> bool,
}

group_init :: proc(g: ^Group, root: rawptr, c: Group_Config, allocator := context.allocator) -> Error {
	if !main_thread() do return .Not_Main_Thread
	if g == nil || !root_is_view(root) || c.wake == nil do return .Bad_Config
	if g.root != nil do return .Busy
	if root_is_client(root) do return .Root_Is_Client
	if !prepare_class() do return .Class
	g.root = root
	g.config = c
	g.ctx = context
	g.allocator = allocator
	g.pressed = mouse_pressed
	return .None
}

group_destroy :: proc(g: ^Group) -> Error {
	if err := ready(g); err != .None do return err
	if g.moving > 0 || g.waking do return .Busy
	for &p in g.slots {
		if p.phase != .Free && p.phase != .Retired do return .Busy
	}
	// Removing a native view can call the root's willRemoveSubview: hook.
	g.destroying = true
	sweep(g, true)
	g^ = {}
	return .None
}

open :: proc(g: ^Group, c: Pane_Config) -> (Id, Error) {
	if err := ready(g); err != .None do return 0, err
	if g.destroying do return 0, .Busy
	sweep(g)
	if c.client.closed == nil || !valid_policy(c.resolve) do return 0, .Bad_Config
	if g.serial >= max(u64)/MAX_PANES do return 0, .Full
	for &p, i in g.slots {
		if p.phase != .Free do continue
		name, err := strings.clone(c.name, g.allocator)
		if err != nil || len(name) != len(c.name) do return 0, .Allocation
		native := make_view(g.root)
		if native == nil {
			delete(name, g.allocator)
			return 0, .Allocation
		}
		g.serial += 1
		id := Id(g.serial*MAX_PANES + u64(i))
		p = {
			g = g, view = native, id = id, phase = .Open, policy = c.resolve,
			client = c.client, name = name,
			// lifetime: this slot is stable through gate removal and the final leave.
			gate = {user = &p, enter = gate_enter, permit = gate_permit, clip = gate_clip, leave = gate_leave},
		}
		g.moving += 1
		install_view(&p)
		g.moving -= 1
		wake_if_waiting(g)
		return id, .None
	}
	return 0, .Full
}

// The group owns the view. Its borrowed lifetime ends at entry to closed.
view :: proc(g: ^Group, id: Id) -> rawptr {
	if ready(g) != .None do return nil
	sweep(g)
	p := lookup(g, id)
	return p.view if p != nil && p.phase == .Open else nil
}

place :: proc(g: ^Group, id: Id, parts: []ime.Rect) -> Error {
	if err := ready(g); err != .None do return err
	sweep(g)
	p := lookup(g, id)
	if p == nil || p.phase != .Open do return .Unknown
	if len(parts) > MAX_PARTS do return .Bad_Placement
	same := len(parts) == p.part_count
	for r, i in parts {
		if !valid_part(r) do return .Bad_Placement
		same = same && p.parts[i] == r
	}
	if !same {
		copy(p.parts[:], parts)
		p.part_count = len(parts)
		notify(p, false)
	}
	return .None
}

changed :: proc(g: ^Group, id: Id) {
	if ready(g) != .None do return
	sweep(g)
	p := lookup(g, id)
	if p != nil && p.phase == .Open do notify(p, true)
}

focused :: proc(g: ^Group) -> Id {
	if ready(g) != .None do return 0
	sweep(g)
	return g.current
}

at :: proc(g: ^Group, x, y: f64) -> Id {
	if ready(g) != .None do return 0
	sweep(g)
	return pane_at(g, x, y)
}

focus :: proc(g: ^Group, id: Id) -> (bool, Error) {
	if err := ready(g); err != .None do return false, err
	sweep(g)
	if err := focus_target(g, id); err != .None do return false, err
	if g.moving > 0 || !idle(lookup(g, g.current)) {
		g.pending, g.has_move = id, true
		g.move_seq += 1
		wake(g)
		return false, .None
	}
	g.has_move = false
	g.moving += 1
	done, err := act_focus(g, id)
	g.moving -= 1
	wake_if_waiting(g)
	return done, err
}

close :: proc(g: ^Group, id: Id, how := Resolve.Unset) -> (bool, Error) {
	if err := ready(g); err != .None do return false, err
	sweep(g)
	if how != .Unset && !valid_policy(how) do return false, .Bad_Config
	p := lookup(g, id)
	if p == nil || p.phase == .Closed || p.phase == .Retired do return false, .Unknown
	if p.phase == .Open {
		p.phase = .Closing
		if how != .Unset do p.policy = how
	}
	if g.has_move && g.pending == id do g.has_move = false
	if g.moving > 0 || !idle(p) {
		wake(g)
		return false, .None
	}
	g.moving += 1
	done := act_close(g, id)
	g.moving -= 1
	wake_if_waiting(g)
	return done, .None
}

service :: proc(g: ^Group) {
	if ready(g) != .None do return
	sweep(g)
	finish(g, g.moving != 0)
}

@(private)
ready :: proc(g: ^Group) -> Error {
	if !main_thread() do return .Not_Main_Thread
	if g == nil || g.root == nil do return .Not_Ready
	return .None
}

@(private)
valid_policy :: proc(how: Resolve) -> bool {return how == .Commit || how == .Cancel}

// lifetime: a slot belongs to the caller's group and is looked up again after client callbacks.
@(private)
lookup :: proc(g: ^Group, id: Id) -> ^Pane {
	if id == 0 do return nil
	p := &g.slots[u64(id)%MAX_PANES]
	return p if p.id == id else nil
}

@(private)
pane_at :: proc(g: ^Group, x, y: f64) -> Id {
	best: Id
	for &p in g.slots {
		if p.phase != .Open || (best != 0 && p.id >= best) do continue
		for r in p.parts[:p.part_count] {
			if x >= r.x && x < r.x+r.w && y >= r.y && y < r.y+r.h {
				best = p.id
				break
			}
		}
	}
	return best
}

@(private)
idle :: proc(p: ^Pane) -> bool {
	if p == nil do return true
	if p.depth != 0 do return false
	s := ime.bound_session(p.view)
	return s == nil || (s.pins == 0 && s.busy == 0)
}

@(private)
focus_target :: proc(g: ^Group, id: Id) -> Error {
	if id == 0 do return .None
	p := lookup(g, id)
	if p == nil || p.phase != .Open do return .Unknown
	s := ime.bound_session(p.view)
	if s == nil do return .No_Client
	if p.client.resolve == nil && (s.route.deliver != nil || s.route.snapshot != nil) do return .No_Resolve
	return .None
}

@(private)
act_focus :: proc(g: ^Group, id: Id) -> (bool, Error) {
	if err := focus_target(g, id); err != .None do return false, err
	target := g.root
	if id != 0 do target = lookup(g, id).view
	old := g.current
	if old == id && first_responder(g) == target do return true, .None
	if make_first_responder(g, target) && first_responder(g) == target && g.current == id do return true, .None
	if p := lookup(g, old); p != nil && g.current == old {
		if v, ok := ime.view_document(p.view); ok && v.has_mark do return false, .Composing
	}
	return false, .Refused
}

@(private)
act_close :: proc(g: ^Group, id: Id) -> bool {
	p := lookup(g, id)
	if p.phase == .Closing {
		if g.current == id {
			make_first_responder(g, g.root)
			if g.current == id do return false
			p = lookup(g, id)
		}
		p.phase = .Closed
		cb, user := p.client.closed, p.client.user
		p.client = {}
		context = g.ctx
		cb(user)
		p = lookup(g, id)
	}
	if ime.detach(p.view) == .Busy do return false
	if !ime.view_set_gate(p.view, nil) do return false
	clear_view_slot(p.view)
	p.phase = .Retired
	return true
}

@(private)
finish :: proc(g: ^Group, moving: bool) {
	if moving {
		wake_if_waiting(g)
		return
	}
	// Snapshot this pass's requests. Callbacks can queue work for the next pass.
	closes: [MAX_PANES]Id
	for &p, i in g.slots {
		if p.phase == .Closing || p.phase == .Closed do closes[i] = p.id
	}
	move_seq := g.move_seq
	g.moving += 1
	for id in closes {
		if p := lookup(g, id); p != nil && idle(p) do act_close(g, id)
	}
	if g.has_move && g.move_seq == move_seq && idle(lookup(g, g.current)) {
		id := g.pending
		g.has_move = false
		act_focus(g, id)
	}
	g.moving -= 1
	wake_if_waiting(g)
}

@(private)
wake_if_waiting :: proc(g: ^Group) {
	if g.has_move {
		wake(g)
		return
	}
	for &p in g.slots {
		if p.phase == .Closing || p.phase == .Closed {
			wake(g)
			return
		}
	}
}

@(private)
wake :: proc(g: ^Group) {
	if g.waking do return
	g.waking = true
	context = g.ctx
	g.config.wake(g.config.user)
	g.waking = false
}

@(private)
sweep :: proc(g: ^Group, force := false) {
	if g.moving > 0 || (!force && g.pressed()) do return
	g.moving += 1
	defer g.moving -= 1
	for &p in g.slots {
		if p.phase != .Retired do continue
		remove_view(p.view)
		delete(p.name, g.allocator)
		p = {}
	}
}
