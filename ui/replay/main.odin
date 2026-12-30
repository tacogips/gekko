#+feature dynamic-literals
package main

// Test-only replay runner for ui/scene.qnt. Not part of the shipping package.
//
// Follows vendor/raven/replay/main.odin: a q.Model with selector `op`. Each
// action drives the REAL builder and dispatch procedures from the applied op
// and its integer argument alone. State is never restored from expected
// columns; matches() compares observed values against every column on every
// row, including init.
//
// Build/run: RAVEN_RUNNER=ui/replay bin/raven quint test ui/scene.qnt safe N S SEED
// Direct:    odin build ui/replay -out:"$(bin/raven home)/ui_replay" && "$(bin/raven home)/ui_replay" TRACE...
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../vendor/raven/quint-odin"
import ui ".."

// Event points by argument. The model samples 0..6, all on the diagonal, and a trace may carry
// no other. 7 and 8 are asymmetric and reachable only by check_asymmetric, so that swapped
// axes are visible.
POINTS :: [9]ui.Point{{0, 0}, {1, 1}, {2, 2}, {3, 3}, {4, 4}, {5, 5}, {7, 7}, {1, 2}, {5, 3}}
VIEWPORT :: ui.Rect{0, 0, 6, 6}
PROBE_DEFAULT :: ui.Point{3, 3}

Sut :: struct {
	w:        ui.Window,
	ready:    bool,
	op:       string, // applied op (a literal owned by the model, never freed)
	arg:      i64,
	probe:    ui.Point,
	fx:       ui.Effects,
	fixture:  bool, // check_asymmetric alone: the arguments 7 and 8 are accepted
	// history, captured from the observed pre-state of every step
	pcap:     ui.ID,
	pfoc:     ui.ID,
	pkind:    int,
	pactive:  bool,
}

// ---- fixtures -------------------------------------------------------------

add_a :: proc(w: ^ui.Window) -> ui.Frame_Error {
	return ui.add_target(w, 1, ui.Rect{0, 0, 4, 4}, .Ordinary, true, ui.Color{0.9, 0.2, 0.2, 1})
}

// B is overlay [1,5]^2, clipped first to [2,5]^2 then to [1,4]^2 (or, when
// disjoint, to [0,1]^2, which is inverted against [2,5]^2). Clips are popped
// before the next command, so they do not leak into A.
add_b :: proc(w: ^ui.Window, focusable, disjoint: bool) -> ui.Frame_Error {
	if e := ui.push_clip(w, ui.Rect{2, 2, 3, 3}); e != .None {return e}
	second := ui.Rect{0, 0, 1, 1} if disjoint else ui.Rect{1, 1, 3, 3}
	if e := ui.push_clip(w, second); e != .None {return e}
	if e := ui.add_target(w, 2, ui.Rect{1, 1, 4, 4}, .Overlay, focusable, ui.Color{0.2, 0.2, 0.9, 0.5}); e != .None {return e}
	if e := ui.pop_clip(w); e != .None {return e}
	return ui.pop_clip(w)
}

// Builds scene kind 0..6. A decoration above every target is part of every
// fixture; the model omits it from the winner calculation.
build_scene :: proc(w: ^ui.Window, kind: int) -> ui.Frame_Error {
	if e := ui.begin_frame(w, VIEWPORT); e != .None {return e}
	e: ui.Frame_Error
	switch kind {
	case 0:
	case 1: if e = add_a(w); e == .None {e = add_b(w, true, false)}
	case 2: if e = add_b(w, true, false); e == .None {e = add_a(w)}
	case 3: e = add_a(w)
	case 4: if e = add_a(w); e == .None {e = add_b(w, false, false)}
	case 5: if e = add_a(w); e == .None {e = add_b(w, true, true)}
	case 6:
		if e = add_a(w); e == .None {
			if e = add_b(w, true, false); e == .None {
				e = ui.add_blocker(w, ui.Rect{3, 3, 1, 1}, .Ordinary, ui.Color{0, 0, 0, 0})
			}
		}
	case: e = .Invalid_Rect
	}
	if e != .None {return e}
	if e := ui.push_clip(w, ui.Rect{1, 1, 4, 4}); e != .None {return e}
	if e := ui.add_triangle(w, ui.Point{0, 0}, ui.Point{6, 0}, ui.Point{0, 6}, ui.Color{0, 1, 0, 0.25}); e != .None {return e}
	if e := ui.pop_clip(w); e != .None {return e}
	return ui.add_decoration(w, VIEWPORT, .Overlay, ui.Color{0, 1, 0, 0.25})
}

// Recovers the scene kind from the committed commands alone.
classify :: proc(cmds: []ui.Command) -> int {
	items: [8]ui.Command
	n := 0
	for c in cmds {
		if c.kind == .Decoration {continue}
		if n == len(items) {return -1}
		items[n] = c
		n += 1
	}
	is_target :: proc(c: ui.Command, id: ui.ID) -> bool {return c.kind == .Target && c.id == id}
	switch n {
	case 0: return 0
	case 1: if is_target(items[0], 1) {return 3}
	case 2:
		if is_target(items[0], 1) && is_target(items[1], 2) {
			if items[1].clip.empty {return 5}
			if !items[1].focusable {return 4}
			return 1
		}
		if is_target(items[0], 2) && is_target(items[1], 1) {return 2}
	case 3:
		if is_target(items[0], 1) && is_target(items[1], 2) && items[2].kind == .Blocker {return 6}
	}
	return -1
}

// ---- action plumbing ------------------------------------------------------

bounded :: proc(row: q.Row, name: string, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row[name])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", name, lo, hi)
		return 0, false
	}
	return v, true
}

begin_step :: proc(s: ^Sut, op: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	arg, ok := bounded(row, "arg", lo, hi)
	if !ok {return false}
	s.op = op
	s.arg = arg
	s.pcap = s.w.capture
	s.pfoc = s.w.focus
	s.pkind = classify(ui.window_commands(&s.w))
	s.pactive = s.w.active
	s.fx = {}
	s.probe = PROBE_DEFAULT
	return true
}

pointer_max :: proc(s: ^Sut) -> i64 {
	return 8 if s.fixture else 6
}

event_point :: proc(s: ^Sut) {
	points := POINTS
	s.probe = points[s.arg]
}

// Exactly Down, Move and Up are positional, whatever the effect claims, and each carries
// both coordinates of the event point.
check_points :: proc(s: ^Sut) -> bool {
	ok := true
	for i in 0 ..< s.fx.count {
		e := s.fx.items[i]
		positional := e.kind == .Down || e.kind == .Move || e.kind == .Up
		if e.positional != positional {
			fmt.eprintfln("  effect %d (%v) positional: expected %v, actual %v", i, e.kind, positional, e.positional)
			ok = false
		}
		if positional && (e.point.x != s.probe.x || e.point.y != s.probe.y) {
			fmt.eprintfln("  effect %d (%v) point: expected %v, actual %v", i, e.kind, s.probe, e.point)
			ok = false
		}
	}
	return ok
}

destroy :: proc(s: ^Sut) {
	if s.ready {
		ui.window_close(&s.w)
		s.ready = false
	}
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arg, ok := bounded(row, "arg", 0, 0); !ok || arg != 0 {return false}
	destroy(s)
	ui.window_init(&s.w)
	s.ready = true
	s.op = "init"
	s.arg = 0
	s.pcap, s.pfoc, s.pkind = 0, 0, 0
	s.pactive = true
	s.fx = {}
	s.probe = PROBE_DEFAULT
	return true
}

act_down :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "down", row, 0, pointer_max(s)) {return false}
	event_point(s)
	s.fx = ui.input_down(&s.w, s.probe)
	return true
}

act_move :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "move", row, 0, pointer_max(s)) {return false}
	event_point(s)
	s.fx = ui.input_move(&s.w, s.probe)
	return true
}

act_up :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "up", row, 0, pointer_max(s)) {return false}
	event_point(s)
	s.fx = ui.input_up(&s.w, s.probe)
	return true
}

act_cancel :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "cancel", row, 0, 0) {return false}
	s.fx = ui.input_cancel(&s.w)
	return true
}

act_focus :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "focus", row, 0, 3) {return false}
	s.fx = ui.request_focus(&s.w, ui.ID(s.arg))
	return true
}

act_deactivate :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "deactivate", row, 0, 0) {return false}
	s.fx = ui.deactivate(&s.w)
	return true
}

act_activate :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "activate", row, 0, 0) {return false}
	ui.activate(&s.w)
	return true
}

act_commit :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "commit", row, 0, 6) {return false}
	if e := build_scene(&s.w, int(s.arg)); e != .None {
		ui.abort_frame(&s.w)
		fmt.eprintln("building the fixture failed:", e)
		return false
	}
	fx, e := ui.commit_frame(&s.w)
	if e != .None {
		fmt.eprintln("commit rejected:", e)
		return false
	}
	s.fx = fx
	return true
}

// A commit the model must reject: a duplicate target ID.
act_commit_dup :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "commit_dup", row, 0, 0) {return false}
	if e := ui.begin_frame(&s.w, VIEWPORT); e != .None {
		fmt.eprintln("begin_frame:", e)
		return false
	}
	_ = add_a(&s.w)
	dup := ui.add_target(&s.w, 1, ui.Rect{1, 1, 1, 1}, .Overlay, true, ui.Color{})
	fx, e := ui.commit_frame(&s.w)
	if dup != .Duplicate_Id || e != .Duplicate_Id || fx.count != 0 {
		ui.abort_frame(&s.w)
		fmt.eprintln("duplicate IDs were accepted:", dup, e)
		return false
	}
	return true
}

// ---- comparison -----------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: i64) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "frameKind", i64(classify(ui.window_commands(&s.w))))
	compare(&ok, row, "cap", i64(s.w.capture))
	compare(&ok, row, "foc", i64(s.w.focus))
	compare(&ok, row, "hit", i64(ui.window_pick(&s.w, s.probe).id))
	compare(&ok, row, "n", i64(s.fx.count))
	slot_names := [3][2]string{{"k0", "i0"}, {"k1", "i1"}, {"k2", "i2"}}
	for j in 0 ..< 3 {
		kind, id := i64(0), i64(0)
		if j < s.fx.count {
			kind, id = i64(s.fx.items[j].kind), i64(s.fx.items[j].id)
		}
		compare(&ok, row, slot_names[j][0], kind)
		compare(&ok, row, slot_names[j][1], id)
	}
	compare(&ok, row, "pcap", i64(s.pcap))
	compare(&ok, row, "pfoc", i64(s.pfoc))
	compare(&ok, row, "pvariant", i64(s.pkind))
	compare(&ok, row, "active", i64(s.w.active))
	compare(&ok, row, "pactive", i64(s.pactive))
	if !check_points(s) {ok = false}
	return ok
}

// ---- directed case --------------------------------------------------------

// Directed rows are written out in the model's columns and go through the same actions and
// comparator as a trace.
Step :: struct {
	op:     string,
	values: [17]i64,
}

run_directed :: proc(model: q.Model(Sut), name: string, steps: []Step, fixture: bool) -> bool {
	COLUMNS :: [17]string {
		"arg", "frameKind", "cap", "foc", "hit", "n",
		"k0", "i0", "k1", "i1", "k2", "i2", "pcap", "pfoc", "pvariant", "active", "pactive",
	}
	s := Sut{fixture = fixture}
	defer destroy(&s)
	columns := COLUMNS
	for step, i in steps {
		row := make(q.Row, context.temp_allocator)
		row["op"] = step.op
		for column, j in columns {
			row[column] = step.values[j]
		}
		if !model.actions[step.op](&s, row) || !model.matches(&s, row) {
			fmt.eprintfln("FAILED %s case at step %d (%s)", name, i, step.op)
			return false
		}
	}
	return true
}

// A alone, pressed at (1,2) and released at (5,3), outside A.
check_asymmetric :: proc(model: q.Model(Sut)) -> bool {
	steps := [?]Step {
		{"init", {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1}},
		{"commit", {3, 3, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1}},
		{"down", {7, 3, 1, 1, 1, 2, 5, 1, 1, 1, 0, 0, 0, 0, 3, 1, 1}},
		{"up", {8, 3, 0, 1, 0, 1, 3, 1, 0, 0, 0, 0, 1, 1, 3, 1, 1}},
	}
	return run_directed(model, "asymmetric", steps[:], true)
}

// A whole inactive interval: a commit, a move and a focus request between deactivate and
// activate emit nothing and own nothing, and the same move is delivered afterwards.
check_inactive :: proc(model: q.Model(Sut)) -> bool {
	steps := [?]Step {
		{"init", {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1}},
		{"commit", {3, 3, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1}},
		{"deactivate", {0, 3, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 1}},
		{"commit", {1, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0}},
		{"move", {3, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0}},
		{"focus", {2, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0}},
		{"activate", {0, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0}},
		{"move", {3, 1, 0, 0, 2, 1, 2, 2, 0, 0, 0, 0, 0, 0, 1, 1, 1}},
	}
	return run_directed(model, "inactive", steps[:], false)
}

// External pointer rows carry 0..6 as ui/scene.qnt samples them: 7 and 8 name the fixture
// points of check_asymmetric and must be refused in a trace, whatever effects the row expects.
check_domain :: proc(model: q.Model(Sut)) -> bool {
	OPS :: [?]string{"down", "move", "up"}
	fmt.eprintln("argument domain: the refusals of 7 and 8 below are expected")
	for op in OPS {
		for arg := i64(6); arg <= 8; arg += 1 {
			s: Sut
			defer destroy(&s)
			row := make(q.Row, context.temp_allocator)
			row["arg"] = i64(0)
			if !model.actions["init"](&s, row) {return false}
			row["op"] = op
			row["arg"] = arg
			if model.actions[op](&s, row) != (arg <= 6) {
				fmt.eprintfln("FAILED argument domain: %s arg %d", op, arg)
				return false
			}
		}
	}
	return true
}

// ---- driver ---------------------------------------------------------------

replay_all :: proc(model: q.Model(Sut)) -> int {
	passed := check_domain(model) && check_asymmetric(model) && check_inactive(model)
	free_all(context.temp_allocator)
	if !passed {
		return 1
	}
	for path in os.args[1:] {
		s: Sut
		ok := q.replay(model, &s, path)
		destroy(&s) // clean up before any nonzero exit
		free_all(context.temp_allocator) // release temporary storage between traces
		if !ok {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
	}
	fmt.println("Replayed", len(os.args) - 1, "traces")
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"down" = act_down,
			"move" = act_move,
			"up" = act_up,
			"cancel" = act_cancel,
			"focus" = act_focus,
			"deactivate" = act_deactivate,
			"activate" = act_activate,
			"commit" = act_commit,
			"commit_dup" = act_commit_dup,
		},
		matches  = matches,
	}
	code := replay_all(model)
	delete(model.actions)

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
