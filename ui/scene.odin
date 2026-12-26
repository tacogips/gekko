package ui

// Paint-ordered scene, double-buffered frame transaction and window ownership.
// See design.md "Ownership and frame transaction".
//
// Ownership
//   - A Window owns two Buffers (committed + staging) and the ID set of the
//     open build. Each Buffer owns two dynamic arrays. All of it is allocated
//     from `Window.allocator`, which must outlive the window. Windows are passed
//     by pointer and never shallow-copied.
//   - Commands store values only: no client objects, event pointers,
//     Objective-C handles or borrowed frame memory.
//   - `window_commands` returns a borrowed view of the committed buffer. It
//     expires at the next successful commit or at window_close.
//   - IDs are window-local, nonzero, and assigned by the client from logical
//     identity. A retired ID must never name another entity in that window.

import "core:mem"

ID :: distinct u64
NO_ID :: ID(0)

Color :: [4]f32

Command_Kind :: enum u8 {
	Decoration, // paint only, never picked
	Blocker, // picked, ID 0: occludes lower commands
	Target, // picked, nonzero unique ID
}

Decoration_Shape :: enum u8 { Rectangle, Triangle }

Command :: struct {
	shape: Decoration_Shape,
	vertices: [3]Point,
	triangle_bounds: Bounds,
	kind:      Command_Kind,
	mode:      Hit_Mode,
	focusable: bool,
	id:        ID,
	rect:      Rect,
	clip:      Clip, // effective clip snapshot at submission
	color:     Color, // RGBA, source-over; opacity has no input semantics
}

Frame_Error :: enum u8 {
	None,
	Not_Initialized,
	Not_Building,
	Already_Building,
	Invalid_Viewport,
	Invalid_Rect,
	Clip_Underflow,
	Duplicate_Id,
	Missing_Id,
	Unbalanced_Clips,
	Allocation_Failed,
	Deferred, // accepted during effect delivery; publishes when delivery finishes
	Queue_Full, // deferred commit could not be queued; staging was discarded
}

// Work of target registration, for the cost test. Counted in test builds only.
@(private, thread_local)
registration_work: struct {
	probes: int,
}

Buffer :: struct {
	commands: [dynamic]Command,
	clips:    [dynamic]Clip, // clips[0] is the viewport root
}

PENDING_CAP :: 16

Pending_Kind :: enum u8 {
	Down,
	Move,
	Up,
	Cancel,
	Request_Focus,
	Deactivate,
	Commit,
	Close,
	Activate,
}

Pending :: struct {
	kind:  Pending_Kind,
	point: Point,
	id:    ID,
}

Window :: struct {
	allocator:        mem.Allocator,
	buffers:          [2]Buffer,
	staged_ids:       ID_Set, // target IDs of the open build; reset by begin_frame
	committed:        int, // index of the committed buffer; the other is staging
	initialized:      bool,
	building:         bool,
	sealed:           bool, // the open build was accepted for a deferred commit
	build_error:      Frame_Error, // first error since begin_frame
	capture:          ID, // C
	focus:            ID, // F
	active:           bool,
	// ID allocation
	next_id:          ID,
	ids_exhausted:    bool,
	// reentrancy: changes requested from an effect sink wait here
	delivering:       bool,
	close_after:      bool,
	close_requested:  bool, // close asked for during delivery; a flag, so saturation cannot drop it
	pending:          [PENDING_CAP]Pending,
	pending_count:    int,
	pending_dropped:  int, // reentrant changes lost to a full queue
	deferred_error:   Frame_Error, // result of the last deferred commit
}

// Starts with an empty committed scene, no capture and no focus. The allocator
// must outlive the window.
window_init :: proc(w: ^Window, allocator := context.allocator) {
	w^ = {}
	w.allocator = allocator
	w.staged_ids.allocator = allocator
	for i in 0 ..< 2 {
		w.buffers[i].commands = make([dynamic]Command, 0, 0, allocator)
		w.buffers[i].clips = make([dynamic]Clip, 0, 0, allocator)
	}
	w.initialized = true
	w.active = true
	w.next_id = 1
}

// Allocates the next window-local ID. Exhaustion is an allocation failure.
window_allocate_id :: proc(w: ^Window) -> (id: ID, ok: bool) {
	if !w.initialized || w.ids_exhausted {
		return NO_ID, false
	}
	id = w.next_id
	if id == max(ID) {
		w.ids_exhausted = true
	} else {
		w.next_id += 1
	}
	return id, true
}

// Borrowed view of the committed commands in paint order (back to front).
window_commands :: proc(w: ^Window) -> []Command {
	if !w.initialized {
		return nil
	}
	return w.buffers[w.committed].commands[:]
}

window_capture :: proc(w: ^Window) -> ID {return w.capture}
window_focus :: proc(w: ^Window) -> ID {return w.focus}

// True once close was requested, including while its effects are delivering.
@(private)
closing :: proc(w: ^Window) -> bool {
	return w.close_after || w.close_requested
}

@(private)
staging :: proc(w: ^Window) -> ^Buffer {
	return &w.buffers[1 - w.committed]
}

@(private)
release_buffers :: proc(w: ^Window) {
	for i in 0 ..< 2 {
		delete(w.buffers[i].commands)
		delete(w.buffers[i].clips)
	}
	id_set_destroy(&w.staged_ids)
	w^ = {}
}

// ---- builder -------------------------------------------------------------

// Opens the single builder: resets staging lengths (capacity is retained),
// validates the viewport and installs the root clip.
begin_frame :: proc(w: ^Window, viewport: Rect) -> Frame_Error {
	if !w.initialized {
		return .Not_Initialized
	}
	if closing(w) {
		return .Not_Initialized // a closing window accepts no new builders
	}
	if w.building {
		return .Already_Building
	}
	root, ok := clip_from_viewport(viewport)
	if !ok {
		return .Invalid_Viewport
	}
	s := staging(w)
	clear(&s.commands)
	clear(&s.clips)
	id_set_clear(&w.staged_ids)
	if _, err := append(&s.clips, root); err != nil {
		return .Allocation_Failed
	}
	w.building = true
	w.build_error = .None
	return .None
}

// Discards staging, retaining capacity, and cancels its deferred commit. Safe to call at
// any time.
abort_frame :: proc(w: ^Window) {
	if !w.initialized {
		return
	}
	s := staging(w)
	clear(&s.commands)
	clear(&s.clips)
	w.building = false
	w.sealed = false
	w.build_error = .None
	kept := 0
	for i in 0 ..< w.pending_count {
		if w.pending[i].kind != .Commit {
			w.pending[kept] = w.pending[i]
			kept += 1
		}
	}
	w.pending_count = kept
}

@(private)
builder_ready :: proc(w: ^Window) -> Frame_Error {
	if !w.initialized {
		return .Not_Initialized
	}
	if closing(w) {
		return .Not_Initialized
	}
	if !w.building || w.sealed {
		return .Not_Building
	}
	return w.build_error // an invalid build ignores further operations
}

@(private)
invalidate :: proc(w: ^Window, e: Frame_Error) -> Frame_Error {
	if w.build_error == .None {
		w.build_error = e
	}
	return e
}

push_clip :: proc(w: ^Window, r: Rect) -> Frame_Error {
	if e := builder_ready(w); e != .None {
		return e
	}
	if !rect_valid(r) {
		return invalidate(w, .Invalid_Rect)
	}
	s := staging(w)
	next := clip_intersect(s.clips[len(s.clips) - 1], r)
	if _, err := append(&s.clips, next); err != nil {
		return invalidate(w, .Allocation_Failed)
	}
	return .None
}

// Restores the previous clip exactly. The root clip cannot be popped.
pop_clip :: proc(w: ^Window) -> Frame_Error {
	if e := builder_ready(w); e != .None {
		return e
	}
	s := staging(w)
	if len(s.clips) <= 1 {
		return invalidate(w, .Clip_Underflow)
	}
	_ = pop(&s.clips)
	return .None
}

@(private)
append_command :: proc(w: ^Window, c: Command) -> Frame_Error {
	if e := builder_ready(w); e != .None {
		return e
	}
	if !rect_valid(c.rect) {
		return invalidate(w, .Invalid_Rect)
	}
	s := staging(w)
	if c.kind == .Target {
		if c.id == NO_ID {
			return invalidate(w, .Missing_Id)
		}
		if id_set_contains(&w.staged_ids, c.id) {
			return invalidate(w, .Duplicate_Id)
		}
		// Room first: once the command is published its ID must be registered.
		if !id_set_reserve(&w.staged_ids) {
			return invalidate(w, .Allocation_Failed)
		}
	}
	cmd := c
	cmd.clip = s.clips[len(s.clips) - 1]
	if _, err := append(&s.commands, cmd); err != nil {
		return invalidate(w, .Allocation_Failed)
	}
	if c.kind == .Target {
		id_set_insert(&w.staged_ids, c.id)
	}
	return .None
}

add_decoration :: proc(w: ^Window, r: Rect, mode: Hit_Mode, color: Color) -> Frame_Error {
	return append_command(w, Command{kind = .Decoration, mode = mode, rect = r, color = color})
}

// Vertices are absolute logical view coordinates. Degenerate triangles paint nothing.
add_triangle :: proc(w: ^Window, a, b, c: Point, color: Color) -> Frame_Error {
	if e := builder_ready(w); e != .None {return e}
	if !point_finite(a) || !point_finite(b) || !point_finite(c) {
		return invalidate(w, .Invalid_Rect)
	}
	orientation := triangle_orientation(a, b, c)
	if orientation == 0 {return .None}
	v := [3]Point{a, b, c}
	if orientation < 0 {v[1], v[2] = v[2], v[1]}
	start := 0
	for i in 1..<3 {
		if v[i].x < v[start].x || (v[i].x == v[start].x && v[i].y < v[start].y) {start = i}
	}
	v = [3]Point{v[start], v[(start+1)%3], v[(start+2)%3]}
	x0 := min(a.x, min(b.x, c.x)); x1 := max(a.x, max(b.x, c.x))
	y0 := min(a.y, min(b.y, c.y)); y1 := max(a.y, max(b.y, c.y))
	// The exact extrema remain available even when a finite f32 extent cannot represent their span.
	width := f32(min(f64(x1)-f64(x0), f64(F32_MAX)))
	height := f32(min(f64(y1)-f64(y0), f64(F32_MAX)))
	return append_command(w, Command{kind = .Decoration, shape = .Triangle, vertices = v,
		triangle_bounds = Bounds{x0, y0, x1, y1}, rect = Rect{x0, y0, width, height}, color = color})
}

add_blocker :: proc(w: ^Window, r: Rect, mode: Hit_Mode, color: Color) -> Frame_Error {
	return append_command(w, Command{kind = .Blocker, mode = mode, rect = r, color = color})
}

// A fully clipped target stays registered so its identity survives scrolling
// out of view.
add_target :: proc(
	w: ^Window,
	id: ID,
	r: Rect,
	mode: Hit_Mode,
	focusable: bool,
	color: Color,
) -> Frame_Error {
	return append_command(
		w,
		Command{kind = .Target, mode = mode, id = id, focusable = focusable, rect = r, color = color},
	)
}

// ---- picking -------------------------------------------------------------

Pick_Kind :: enum u8 {
	Miss,
	Blocker,
	Target,
}

Pick :: struct {
	kind:      Pick_Kind,
	id:        ID, // 0 for Miss and Blocker
	focusable: bool,
	index:     int, // command index of the winner, -1 for Miss
}

command_contains :: proc "contextless" (c: Command, p: Point) -> bool {
	if !point_finite(p) || c.clip.empty {
		return false
	}
	if !bounds_contains(c.clip.b, p, c.mode) {
		return false
	}
	return rect_contains_mode(c.rect, p, c.mode)
}

@(private)
rect_contains_mode :: proc "contextless" (r: Rect, p: Point, mode: Hit_Mode) -> bool {
	b, ok := rect_bounds(r)
	return ok && bounds_contains(b, p, mode)
}

// Reverse submission order; skips decorations and misses; stops at the first
// containing blocker or target.
scene_pick :: proc "contextless" (commands: []Command, p: Point) -> Pick {
	for i := len(commands) - 1; i >= 0; i -= 1 {
		c := commands[i]
		if c.kind == .Decoration || !command_contains(c, p) {
			continue
		}
		if c.kind == .Blocker {
			return Pick{kind = .Blocker, index = i}
		}
		return Pick{kind = .Target, id = c.id, focusable = c.focusable, index = i}
	}
	return Pick{index = -1}
}

window_pick :: proc(w: ^Window, p: Point) -> Pick {
	return scene_pick(window_commands(w), p)
}

@(private)
find_target :: proc(commands: []Command, id: ID) -> (c: Command, found: bool) {
	if id == NO_ID {
		return {}, false
	}
	for cmd in commands {
		if cmd.kind == .Target && cmd.id == id {
			return cmd, true
		}
	}
	return {}, false
}
