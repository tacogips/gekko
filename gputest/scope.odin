#+build darwin
package gputest

// Synchronous exclusive scopes over one recording or completed command. Each scope reserves
// the whole fixture through the shared lifecycle transition (Absent_Enter / Completed_Enter),
// calls the supplied procedure exactly once on the calling thread, then releases the
// reservation through the matching exit transition with independently saved entry bindings.
// Nothing here allocates, retains, stores the callback or its context beyond the return, or
// takes a lock: the callback runs with no lock held and conflicting owner operations are
// refused by the lifecycle (.Busy) before any native work.
//
// Borrowed values (the command handed to a completed callback, the renderer inspected inside
// an absent-pipeline callback) expire when the scope returns. A raw pointer cannot be
// physically revoked: callers must not retain, encode with, register against, submit, wait on
// or use them asynchronously. Callers must quiesce independent raw borrowers and external
// encoders before entry and never mutate through a borrowed renderer.

import "../gpu"
import lc "lifecycle"

// Resolves every owner of a scope boundary before any link is followed. `done` reports that
// the call is already answered. Local addresses and threads are checked first: nil or
// mismatched owners are .Owner, an unbound or empty command is .Phase.
@(private)
scope_gate :: proc(f: ^Fixture, k: ^Command, op: lc.Op) -> (r: lc.Records, inp: lc.Input, st: Status, done: bool) {
	if f == nil || k == nil {return {}, {}, .Owner, true}
	if owner_bad(f.self, f, f.thread) || owner_bad(k.self, k, k.thread) {return {}, {}, .Owner, true}
	if k.self == nil || k.rec.phase == .Empty {return {}, {}, .Phase, true}
	recs, ok := scope_records(f, k)
	if !ok {return {}, {}, .Owner, true}
	return recs, lc.Input{op = op, expected_gen = k.rec.gen, expected_parent_gen = f.rec.gen}, .Ok, false
}

// The live records of a bound nonempty command: its fixture, its pinned color, the command.
// Every link is validated by address, thread and presence of the real native objects.
@(private)
scope_records :: proc(f: ^Fixture, k: ^Command) -> (r: lc.Records, ok: bool) {
	c := k.color
	if k.fixture != f || f.self == nil || c == nil || c.fixture != f || c.self == nil {return {}, false}
	if owner_bad(c.self, c, c.thread) || k.cmd == nil || c.texture == nil {return {}, false}
	return lc.Records{f = &f.rec, c = &c.rec, k = &k.rec}, true
}

// Runs `cb(user)` exactly once, synchronously, while the fixture renderer's quad pipeline is
// absent. Admission checks identity, generations, thread, phase and the color pin before any
// mutation: a nil owner is .Owner, an unbound or empty command and an already absent pipeline
// (not gpu.ready) are .Phase, an active scope or observer is .Busy and a nil callback is
// .Bad_Input. Only the pipeline is saved, removed and restored (the same object, never released
// or replaced) on every return. While the scope is active every conflicting owner operation is
// refused with .Busy. The designated command may enter and exit gputest.observe, which does
// not require gpu.ready. The returned status is the admission result or, after the call, the
// exit result: a failed exit is surfaced and is never reported as a successful cleanup.
with_absent_quad_pipeline :: proc(f: ^Fixture, k: ^Command, cb: proc(user: rawptr), user: rawptr) -> Status {
	r, inp, gs, done := scope_gate(f, k, .Absent_Enter)
	if done {return gs}
	inp.callback_nil = cb == nil
	inp.pipeline_absent = !gpu.ready(&f.renderer)
	if st := dry_run(r, inp); st != .Ok {return st}

	// Independent saved entry bindings for the deferred exit.
	cmd_gen, fixture_gen := k.rec.gen, f.rec.gen
	saved := f.renderer.pipeline
	if st, _ := lc.transition(r, inp); st != .Ok {return st}
	f.renderer.pipeline = nil

	cb(user)

	// Restore before the reservation clears, even if the exit itself fails.
	f.renderer.pipeline = saved
	exit := lc.Input {
		op                  = .Absent_Exit,
		expected_gen        = cmd_gen,
		expected_parent_gen = fixture_gen,
		identity_mismatch   = owner_bad(f.self, f, f.thread) || owner_bad(k.self, k, k.thread),
	}
	er, ok := scope_records(f, k)
	if !ok {return .Owner}
	st, _ := lc.transition(er, exit)
	return st
}

// Lends the real retained command of a successfully waited command (still pinned, before
// close) to `cb(cmd, user)` exactly once, synchronously, for read-only validation, for example
// passing it to a validation call that must reject a completed command. `handle` stays nil
// throughout. Admission checks identity, thread, generations, phase and the reciprocal pin
// before any mutation: nil is .Owner, an unbound, empty or not Completed command is .Phase,
// an active scope or observer is .Busy and a nil callback is .Bad_Input. While the borrow is
// active close, take, discard, observation, nesting and every other owner mutation are refused
// with .Busy. Staging, consumption, timings, pins and the phase are preserved. The borrow
// expires on return: the caller must not retain, encode with, register on, submit, wait on or
// close through it. Never carry a recording handle across commit.
with_completed_command :: proc(k: ^Command, cb: proc(cmd: ^gpu.Command, user: rawptr), user: rawptr) -> Status {
	if k == nil {return .Owner}
	if owner_bad(k.self, k, k.thread) {return .Owner}
	if k.self == nil || k.rec.phase == .Empty {return .Phase}
	f := k.fixture
	if f == nil {return .Owner}
	r, inp, gs, done := scope_gate(f, k, .Completed_Enter)
	if done {return gs}
	inp.callback_nil = cb == nil
	if st := dry_run(r, inp); st != .Ok {return st}

	cmd_gen, fixture_gen := k.rec.gen, f.rec.gen
	cmd := k.cmd
	if st, _ := lc.transition(r, inp); st != .Ok {return st}

	cb(cmd, user)

	exit := lc.Input {
		op                  = .Completed_Exit,
		expected_gen        = cmd_gen,
		expected_parent_gen = fixture_gen,
		identity_mismatch   = owner_bad(f.self, f, f.thread) || owner_bad(k.self, k, k.thread),
	}
	er, ok := scope_records(f, k)
	if !ok {return .Owner}
	st, _ := lc.transition(er, exit)
	return st
}
