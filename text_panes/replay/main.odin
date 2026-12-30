#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import rig "../../tests/text_panes/rig"
import q "../../vendor/raven/quint-odin"
import panes ".."

TOKENS :: 6
PANES :: 3

Ledger :: struct {
	items: [TOKENS]int,
	count: int,
}
Replay :: struct {
	fixture: rig.Rig,
	path: string,
	states: []q.Value, // lifetime: borrowed until the enclosing trace is destroyed.
	step: int,
	ok: bool,
	done: bool,
	fresh: int,
	owners: Ledger,
	mark: [PANES]int,
	dropped, gone: [PANES]Ledger,
	old: [PANES]rig.Object, // lifetime: retained until replaced by a later close or replay ends.
	requests: [PANES]int,
	stuck: bool,
}
Inputs :: struct {op: string, pane: int, commit: bool}

push :: proc(l: ^Ledger, token: int) {
	assert(l.count < len(l.items))
	l.items[l.count] = token
	l.count += 1
}

token :: proc(byte: u8) -> int {
	assert(byte >= '1' && byte <= '6')
	return int(byte - '0')
}

fail :: proc(r: ^Replay, field: string, expected, observed: any) {
	fmt.eprintf("%s step %d action %s expected matching trace state\n", r.path, r.step, read_inputs(r).op)
	fmt.eprintfln("  field %s: model %v, production %v", field, expected, observed)
	r.ok = false
}

record :: proc(v: q.Value) -> q.Record {
	rec, err := q.expect_record(v)
	assert(err == nil)
	return rec
}
field :: proc(row: q.Record, key: string) -> q.Value {
	v, err := q.require_field(row, key)
	assert(err == nil)
	return v
}
number :: proc(v: q.Value) -> int {
	n, err := q.expect_int(v, int)
	assert(err == nil)
	return n
}
flag :: proc(v: q.Value) -> bool {
	b, err := q.expect_bool(v)
	assert(err == nil)
	return b
}
list :: proc(v: q.Value) -> q.List {
	l, err := q.expect_list(v)
	assert(err == nil)
	return l
}
read_inputs :: proc(r: ^Replay) -> Inputs {
	row := record(r.states[r.step])
	op, err := q.expect_string(field(row, "op"))
	assert(err == nil)
	return {op, number(field(row, "arg")), flag(field(row, "commit"))}
}
cmp_int :: proc(r: ^Replay, name: string, expected: q.Value, observed: int) {
	n := number(expected)
	if n != observed do fail(r, name, n, observed)
}
cmp_flag :: proc(r: ^Replay, name: string, expected: q.Value, observed: bool) {
	b := flag(expected)
	if b != observed do fail(r, name, b, observed)
}
cmp_ledger :: proc(r: ^Replay, name: string, expected: q.Value, observed: ^Ledger) {
	values := list(expected)
	if len(values) != observed.count {
		fail(r, name, len(values), observed.count)
		return
	}
	for v, i in values do cmp_int(r, name, v, observed.items[i])
}
index_of :: proc(r: ^Replay, id: panes.Id) -> int {
	if id == 0 do return 0
	for &e, i in r.fixture.editors[:PANES] {
		if e.id == id do return i+1
	}
	return -2
}

check_row :: proc(r: ^Replay) {
	row := record(r.states[r.step])
	state := record(field(row, "s"))
	cmp_flag(r, "done", field(row, "done"), r.done)
	active := panes.focused(&r.fixture.group)
	focus := index_of(r, active)
	cmp_int(r, "focus", field(state, "focus"), focus)
	first := rig.first(&r.fixture)
	want_first := r.fixture.root
	if focus > 0 do want_first = r.fixture.editors[focus-1].view
	if first != want_first do fail(r, "firstResponder", want_first, first)
	pending := -1
	if r.fixture.group.has_move do pending = index_of(r, r.fixture.group.pending)
	cmp_int(r, "pending", field(state, "pending"), pending)
	cmp_int(r, "fresh", field(state, "fresh"), r.fresh)
	cmp_flag(r, "stuck", field(state, "stuck"), r.stuck)
	cmp_ledger(r, "owners", field(state, "owners"), &r.owners)
	pinned := false
	for &e, i in r.fixture.editors[:PANES] {
		phase := 0
		policy := false
		mark := 0
		doc: Ledger
		if e.session != nil {
			phase = 1 if panes.view(&r.fixture.group, e.id) != nil else 2
			policy = r.fixture.group.slots[u64(e.id)%panes.MAX_PANES].policy == .Commit
			pinned = pinned || e.session.in_key_down
			v, ok := ime.view_document(rawptr(e.view))
			assert(ok)
			for b, j in transmute([]u8)v.text {
				if v.has_mark && v.mark_lo <= j && j < v.mark_hi {
					assert(mark == 0)
					mark = token(b)
				} else {
					push(&doc, token(b))
				}
			}
		}
		prior := r.mark[i]
		if prior != 0 && prior != mark {
			if !slice.contains(doc.items[:doc.count], prior) && !slice.contains(r.gone[i].items[:r.gone[i].count], prior) {
				push(&r.dropped[i], prior)
			}
		}
		r.mark[i] = mark
		cmp_int(r, "phase", list(field(state, "phase"))[i], phase)
		cmp_int(r, "mark", list(field(state, "mark"))[i], mark)
		cmp_int(r, "calls", list(field(state, "calls"))[i], e.closes)
		cmp_int(r, "requests", list(field(state, "requests"))[i], r.requests[i])
		cmp_flag(r, "retired", list(field(state, "retired"))[i], r.old[i] != nil)
		cmp_flag(r, "policy", list(field(state, "policy"))[i], policy)
		cmp_ledger(r, "doc", list(field(state, "doc"))[i], &doc)
		cmp_ledger(r, "dropped", list(field(state, "dropped"))[i], &r.dropped[i])
		cmp_ledger(r, "gone", list(field(state, "gone"))[i], &r.gone[i])
	}
	cmp_flag(r, "pinned", field(state, "pinned"), pinned)
}

on_signal :: proc(e: ^rig.Editor, signal: rig.Signal) {
	if signal != .Closed do return
	r := (^Replay)(e.owner.user)
	i := index_of(r, e.id)-1
	assert(i >= 0)
	v, ok := ime.view_document(rawptr(e.view))
	assert(ok)
	for b in transmute([]u8)v.text do push(&r.gone[i], token(b))
	if r.old[i] != nil do r.old[i]->release()
	e.view->retain()
	r.old[i] = e.view
}

apply :: proc(r: ^Replay, input: Inputs) {
	g := &r.fixture.group
	i := input.pane-1
	e: ^rig.Editor
	if input.pane > 0 do e = &r.fixture.editors[i]
	policy := panes.Resolve.Commit if input.commit else panes.Resolve.Cancel
	switch input.op {
	case "open":
		opened := rig.open(&r.fixture, i, policy = policy)
		opened.stuck = r.stuck
		opened.on_signal = on_signal
		r.done = opened.id != 0
	case "focus":
		id := e.id if e != nil else panes.Id(0)
		r.done, _ = panes.focus(g, id)
	case "native":
		target := e.view if e != nil else r.fixture.root
		r.done = rig.make_first(&r.fixture, target) && rig.first(&r.fixture) == target
	case "close":
		err: panes.Error
		r.done, err = panes.close(g, e.id, policy)
		if err == .None do r.requests[i] += 1
		else do fail(r, "close", panes.Error.None, err)
	case "insert", "mark":
		assert(r.fresh <= TOKENS)
		payload := [1]u8{u8(r.fresh)+'0'}
		before := e.edits
		rig.send(e.view, string(payload[:]), input.op == "mark")
		r.done = e.edits != before
		if r.done {
			push(&r.owners, input.pane)
			r.fresh += 1
		}
	case "stale":
		before := e.edits
		rig.send(r.old[i], "1")
		r.done = e.edits != before
	case "setStuck":
		r.stuck = input.commit
		for &editor in r.fixture.editors[:PANES] do editor.stuck = input.commit
		r.done = true
	case:
		fail(r, "op", "known action", input.op)
	}
}

run_key :: proc(e: ^rig.Editor) {
	r := (^Replay)(e.owner.user)
	r.done = e.session.in_key_down
	check_row(r)
	for r.ok && r.step+1 < len(r.states) {
		r.step += 1
		input := read_inputs(r)
		// keyEnd is compared after the actual responder message unwinds.
		if input.op == "keyEnd" do return
		apply(r, input)
		check_row(r)
	}
}

replay :: proc(path: string) -> (int, bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	defer pool->drain()
	trace: q.Trace
	derr, oerr := q.read_trace(&trace, path, context.allocator)
	if derr != nil || oerr != nil {
		fmt.eprintfln("%s: could not decode trace: %v %v", path, derr, oerr)
		return 0, false
	}
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 do return 0, false
	r := Replay{path = path, states = trace.states[:], ok = true, fresh = 1}
	rig.init(&r.fixture)
	r.fixture.user = &r // lifetime: borrowed until this replay destroys the rig.
	defer {
		for &e in r.fixture.editors[:PANES] do e.on_signal = nil
		rig.destroy(&r.fixture)
		for view in r.old {
			if view != nil do view->release()
		}
	}
	if read_inputs(&r) != (Inputs{"init", 0, false}) do return 0, false
	check_row(&r)
	for r.ok && r.step+1 < len(r.states) {
		r.step += 1
		input := read_inputs(&r)
		if input.op == "keyBegin" {
			i := index_of(&r, panes.focused(&r.fixture.group))-1
			if i < 0 do return 0, false
			rig.key_down(&r.fixture.editors[i], run_key)
			if r.ok && read_inputs(&r).op == "keyEnd" {
				r.done = true
				check_row(&r)
			}
		} else {
			apply(&r, input)
			check_row(&r)
		}
	}
	return r.step, r.ok
}

main :: proc() {
	if len(os.args) < 2 do os.exit(2)
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)
	total := 0
	for path in os.args[1:] {
		steps, ok := replay(path)
		if !ok do os.exit(1)
		fmt.printfln("TRACE %s steps=%d", path, steps)
		total += steps
	}
	leaks, bad_frees := len(tracking.allocation_map), len(tracking.bad_free_array)
	mem.tracking_allocator_destroy(&tracking)
	if leaks != 0 || bad_frees != 0 {
		fmt.eprintfln("Memory errors: leaks=%d bad_frees=%d", leaks, bad_frees)
		os.exit(3)
	}
	fmt.printfln("REPLAY traces=%d steps=%d", len(os.args)-1, total)
}
