#+feature dynamic-literals
#+build darwin
package main

// Replays Quint ITF traces of surface/producer.qnt through the REAL surface operations. Build
// with -define:SURFACE_TEST_HOOKS=true (the package then exposes failure injection and native
// effect counters). Each trace starts with `init`: a fresh renderer, zeroed Compositor, Target
// and Producer storage and zeroed counters. Every other step calls the production operation
// named by `op` with arguments taken from `arg` alone (failure injection is armed from the
// action name), then observes the resulting state INDEPENDENTLY:
//   * compositor liveness from the storage, its generation by mapping real instance ids to the
//     order of successful inits (never the process-wide counter offset);
//   * the target size, owner generation and texture identity from the storage and Metal;
//   * the producer phase from its two handles (empty, painting, prepared);
//   * effects from the counters at the native acquisition and effect sites;
//   * committed command completion and callback counts from a real completion block.
// Nothing restores state from expected columns and there is no second transition engine.
//
// Cleanup order after every trace, including early failure: discard and drain inside the trace
// pool, then let the pool drain so Metal disposes of every abandoned command, then check the
// mailbox (no abandoned handler may have reached it), release the target, destroy the compositor
// and renderer and check the balance. Only then is the mailbox reset.
//
// Usage: replay TRACE...   Exit codes: 0 ok, 1 replay failure, 2 setup, 3 memory error,
// 4 drain failure (resources deliberately not reclaimed). Prints `REPLAY traces=N steps=M`.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import gpu "../../gpu"
import m "../../metal"
import q "../../vendor/raven/quint-odin"
import surface ".."
import NS "core:sys/darwin/Foundation"

CLEAR :: surface.Clear{0.2, 0.4, 0.6, 1}

// The three distinct extents behind the size ids 1..3 (0 is empty or invalid).
SIZES :: [4]surface.Size{{0, 0}, {1, 1}, {3, 5}, {257, 129}}

Mail :: struct {
	done:   u32,
	failed: u32,
	block:  ^NS.Block,
}

mail_done :: proc "c" (user: rawptr, cmd: ^gpu.Command) {
	context = runtime.default_context()
	mb := (^Mail)(user)
	if gpu.completed(cmd) {
		intrinsics.atomic_add_explicit(&mb.done, 1, .Release)
	} else {
		intrinsics.atomic_add_explicit(&mb.failed, 1, .Release)
	}
}

Sut :: struct {
	r:        gpu.Renderer,
	r_live:   bool,
	c:        surface.Compositor,
	tgt:      surface.Target,
	p:         surface.Producer,
	mail:     Mail,
	expected: u32, // committed commands whose callback is owed
	ids:      [64]u64,
	n_ids:    int,
	up:       bool,
	// Report columns.
	op:       string,
	arg:      int,
	res:      int,
	// Observed state columns.
	comp, gen, tsize, tgen, phase: int,
	e:        [9]int, // allocs frees begins ends attaches commits drops creates destroys
	pr:       [4]int, // comp size phase commits before the step
	steps:    int,
	traces:   int,
}

// ---- observation ---------------------------------------------------------------------------

size_id :: proc(sz: surface.Size) -> int {
	sizes := SIZES
	for candidate, i in sizes {
		if candidate == sz {
			return i
		}
	}
	return -1
}

phase_of :: proc(p: ^surface.Producer) -> int {
	switch {
	case p.cmd == nil && p.enc == nil:
		return 0
	case p.cmd != nil && p.enc != nil:
		return 1
	case p.cmd != nil && p.enc == nil:
		return 2
	}
	return -1 // an encoder without a command is never valid
}

gen_of :: proc(s: ^Sut, id: u64) -> int {
	for i in 0 ..< s.n_ids {
		if s.ids[i] == id {
			return i + 1
		}
	}
	return -1
}

observe :: proc(s: ^Sut) {
	s.comp = 1 if s.c.id != 0 else 0
	s.gen = s.n_ids
	s.tsize = size_id(surface.size_of_target(&s.tgt))
	s.tgen = gen_of(s, s.tgt.owner_id) if s.tgt.tex != nil else 0
	s.phase = phase_of(&s.p)
	c := surface.hooks_counts()
	s.e = {
		c[.Texture_New], c[.Texture_Free], c[.Begin], c[.End], c[.Attach], c[.Commit], c[.Drop],
		c[.Pipeline_New], c[.Pipeline_Free],
	}
}

// begin_step records the state before the step and clears the report columns.
begin_step :: proc(s: ^Sut, op: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.up {
		fmt.eprintln("operation before init")
		return false
	}
	v, ok := q.integer(row["arg"])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument arg (want %d..%d)", lo, hi)
		return false
	}
	observe(s)
	s.pr = {s.comp, s.tsize, s.phase, s.e[5]}
	s.op, s.arg, s.res = op, int(v), 0
	return true
}

finish :: proc(s: ^Sut) -> bool {
	observe(s)
	if s.phase < 0 {
		fmt.eprintln("producer holds an encoder without a command")
		return false
	}
	return true
}

armed_consumed :: proc(what: string) -> bool {
	if surface.hooks_armed() != .None {
		fmt.eprintfln("injected failure %s was not consumed", what)
		surface.hooks_arm(.None)
		return false
	}
	return true
}

// ---- drain and teardown ----------------------------------------------------------------------

// A committed command must have called back exactly once; a failed drain is fatal because
// resources and callback storage must then outlive the process.
settle :: proc(s: ^Sut) {
	start := time.tick_now()
	for time.tick_since(start) < 500 * time.Millisecond {
		if intrinsics.atomic_load_explicit(&s.mail.done, .Acquire) >= s.expected {
			break
		}
		time.sleep(time.Millisecond)
	}
	done := intrinsics.atomic_load_explicit(&s.mail.done, .Acquire)
	failed := intrinsics.atomic_load_explicit(&s.mail.failed, .Acquire)
	if done != s.expected || failed != 0 {
		fmt.eprintfln("missing producer callback or duplicate: done=%d expected=%d failed=%d", done, s.expected, failed)
		os.exit(4)
	}
}

// Ends the trace's use of borrowed handles. Call inside the trace pool.
abandon :: proc(s: ^Sut) {
	if !s.up {
		return
	}
	surface.discard(&s.p)
	if s.r_live {
		cmd := s.r.queue->commandBuffer()
		cmd->commit()
		cmd->waitUntilCompleted()
	}
	settle(s)
}

// Call after the trace pool drained: every command it held, submitted or not, is gone.
teardown :: proc(s: ^Sut) -> bool {
	if !s.up {
		return true
	}
	quiet := check_abandoned(s)
	surface.release(&s.tgt)
	surface.destroy(&s.c)
	if s.mail.block != nil {
		s.mail.block->release()
		s.mail.block = nil
	}
	// An uncertain drain is fatal for the same reason as in `settle`: the owner must stay.
	if s.r_live && !m.renderer_destroy_checked(&s.r) {
		fmt.eprintln("renderer drain could not be established; the renderer is retained")
		os.exit(4)
	}
	s.r_live = false
	c := surface.hooks_counts()
	balanced := c[.Texture_New] == c[.Texture_Free] && c[.Pipeline_New] == c[.Pipeline_Free] &&
		c[.Retain] == c[.Release]
	if !balanced {
		fmt.eprintfln("unbalanced resources: textures %d/%d pipelines %d/%d retains %d/%d",
			c[.Texture_New], c[.Texture_Free], c[.Pipeline_New], c[.Pipeline_Free], c[.Retain], c[.Release])
	}
	s.up = false
	s.n_ids = 0
	s.expected = 0
	s.mail = {}
	return balanced && quiet
}

// Every attached and never committed handler must be disposed of by now, and none of them may
// have reached the mailbox. Waiting for the disposals keeps the second check from being vacuous.
check_abandoned :: proc(s: ^Sut) -> bool {
	c := surface.hooks_counts()
	abandoned := c[.Attach] - c[.Commit]
	start := time.tick_now()
	for surface.hooks_disposed() < abandoned && time.tick_since(start) < 500 * time.Millisecond {
		time.sleep(time.Millisecond)
	}
	if surface.hooks_disposed() < abandoned {
		fmt.eprintfln("disposal of abandoned commands never observed: %d of %d", surface.hooks_disposed(), abandoned)
		return false
	}
	done := intrinsics.atomic_load_explicit(&s.mail.done, .Acquire)
	failed := intrinsics.atomic_load_explicit(&s.mail.failed, .Acquire)
	if done != s.expected || failed != 0 {
		fmt.eprintfln("abandoned work reached the caller: done=%d expected=%d failed=%d", done, s.expected, failed)
		return false
	}
	return true
}

// ---- actions ---------------------------------------------------------------------------------

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if v, ok := q.integer(row["arg"]); !ok || v != 0 {
		fmt.eprintln("bad argument arg (want 0..0)")
		return false
	}
	if s.up {
		// Abandoned commands of a previous session can only be observed after the pool drains.
		fmt.eprintln("a trace starts exactly one session")
		return false
	}
	s^ = Sut{steps = s.steps, traces = s.traces}
	if status, reason := m.renderer_init_checked(&s.r); status != .Ready {
		fmt.eprintfln("renderer: %v %s", status, reason)
		delete(reason)
		return false
	}
	s.r_live = true
	s.up = true
	surface.hooks_reset()
	s.mail.block = NS.Block_createLocalWithParam(&s.mail, mail_done)
	if s.mail.block == nil {
		fmt.eprintln("completion block allocation failed")
		return false
	}
	s.op, s.arg, s.res = "init", 0, 0
	observe(s)
	s.pr = {0, 0, 0, 0}
	return true
}

act_create :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "create", row, 0, 0) {
		return false
	}
	s.res = int(surface.init(&s.c, &s.r))
	if s.res == 0 {
		if s.n_ids >= len(s.ids) || s.c.id == 0 || (s.n_ids > 0 && s.c.id <= s.ids[s.n_ids - 1]) {
			fmt.eprintln("instance ids must be nonzero and strictly increasing")
			return false
		}
		s.ids[s.n_ids] = s.c.id
		s.n_ids += 1
	}
	return finish(s)
}

act_create_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "create_fail", row, 0, 3) {
		return false
	}
	saved := surface.hooks_id_mark()
	switch s.arg {
	case 0:
		surface.hooks_arm(.Library)
	case 1:
		surface.hooks_arm(.Function)
	case 2:
		surface.hooks_arm(.Pipeline)
	case 3:
		surface.hooks_set_id_mark(max(u64))
	}
	s.res = int(surface.init(&s.c, &s.r))
	if s.arg == 3 {
		surface.hooks_set_id_mark(saved)
	}
	ok := armed_consumed("create_fail")
	if s.res != 0 && s.c != (surface.Compositor{}) {
		fmt.eprintln("a failed fresh init left nonempty storage")
		ok = false
	}
	return finish(s) && ok
}

act_ensure :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "ensure", row, 0, 3) {
		return false
	}
	sizes := SIZES
	before := s.tgt.tex
	was := surface.size_of_target(&s.tgt)
	s.res = int(surface.ensure(&s.c, &s.tgt, sizes[s.arg]))
	ok := true
	if s.res == 0 && before != nil && was == sizes[s.arg] && s.tgt.tex != before {
		fmt.eprintln("an exact match must reuse the identical texture")
		ok = false
	}
	if s.res == 0 && s.tgt.tex == before && was != sizes[s.arg] {
		fmt.eprintln("a changed extent must allocate a new texture")
		ok = false
	}
	if s.res != 0 && s.tgt.tex != before {
		fmt.eprintln("a failed ensure must preserve the previous texture")
		ok = false
	}
	return finish(s) && ok
}

act_ensure_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "ensure_fail", row, 1, 3) {
		return false
	}
	sizes := SIZES
	before := s.tgt.tex
	surface.hooks_arm(.Texture)
	s.res = int(surface.ensure(&s.c, &s.tgt, sizes[s.arg]))
	ok := armed_consumed("ensure_fail")
	if s.tgt.tex != before {
		fmt.eprintln("failed allocation replaced the previous texture")
		ok = false
	}
	return finish(s) && ok
}

act_begin :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "begin", row, 0, 0) {
		return false
	}
	enc, tex, err := surface.begin(&s.c, &s.tgt, CLEAR, &s.p)
	s.res = int(err)
	ok := true
	if err == .None && (enc == nil || tex != s.tgt.tex) {
		fmt.eprintln("begin must lend a live encoder and the target texture")
		ok = false
	}
	if err != .None && (enc != nil || tex != nil) {
		fmt.eprintln("a failed begin must lend nothing")
		ok = false
	}
	return finish(s) && ok
}

act_begin_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "begin_fail", row, 0, 2) {
		return false
	}
	switch s.arg {
	case 0:
		surface.hooks_arm(.Descriptor)
	case 1:
		surface.hooks_arm(.Command)
	case 2:
		surface.hooks_arm(.Encoder)
	}
	enc, tex, err := surface.begin(&s.c, &s.tgt, CLEAR, &s.p)
	s.res = int(err)
	ok := armed_consumed("begin_fail")
	if enc != nil || tex != nil {
		fmt.eprintln("a failed begin must lend nothing")
		ok = false
	}
	return finish(s) && ok
}

act_end_attach :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "end_attach", row, 0, 0) {
		return false
	}
	held := s.p.cmd
	cmd, err := surface.end_attach(&s.p, s.mail.block)
	s.res = int(err)
	ok := true
	if err == .None && (cmd == nil || cmd != held || s.p.cmd != cmd) {
		fmt.eprintln("end_attach must return the very same borrowed command")
		ok = false
	}
	if err != .None && cmd != nil {
		fmt.eprintln("a failed end_attach must return no command")
		ok = false
	}
	return finish(s) && ok
}

act_end_nil :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "end_nil", row, 0, 0) {
		return false
	}
	cmd, err := surface.end_attach(&s.p, nil)
	s.res = int(err)
	ok := cmd == nil
	if !ok {
		fmt.eprintln("a nil block must return no command")
	}
	return finish(s) && ok
}

act_end_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "end_fail", row, 0, 0) {
		return false
	}
	surface.hooks_arm(.Attach)
	cmd, err := surface.end_attach(&s.p, s.mail.block)
	s.res = int(err)
	ok := armed_consumed("end_fail")
	if cmd != nil {
		fmt.eprintln("a failed attachment must return no command")
		ok = false
	}
	return finish(s) && ok
}

act_discard :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "discard", row, 0, 0) {
		return false
	}
	surface.discard(&s.p)
	return finish(s)
}

act_commit :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "commit", row, 0, 0) {
		return false
	}
	cmd := s.p.cmd
	if cmd == nil || s.p.enc != nil {
		fmt.eprintln("commit requires one prepared producer")
		return false
	}
	surface.commit(&s.p)
	s.expected += 1
	cmd->waitUntilCompleted() // the harness drains a committed command before any dependent step
	settle(s)
	return finish(s)
}

act_release :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "release", row, 0, 0) {
		return false
	}
	surface.release(&s.tgt)
	return finish(s)
}

act_destroy :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "destroy", row, 0, 0) {
		return false
	}
	surface.destroy(&s.c)
	return finish(s)
}

// ---- comparison ------------------------------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: int) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != i64(actual) {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

compare_record :: proc(ok: ^bool, row: q.Row, column: string, names: []string, actual: []int) {
	rec, is_rec := row[column].(q.Row)
	if !is_rec || len(rec) != len(names) {
		fmt.eprintfln("  malformed record %s", column)
		ok^ = false
		return
	}
	for name, i in names {
		expected, decoded := q.integer(rec[name])
		if !decoded {
			fmt.eprintfln("  malformed expectation for %s.%s", column, name)
			ok^ = false
		} else if expected != i64(actual[i]) {
			fmt.eprintfln("  field %s.%s: expected %d, actual %d", column, name, expected, actual[i])
			ok^ = false
		}
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	s.steps += 1
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "res", s.res)
	compare(&ok, row, "comp", s.comp)
	compare(&ok, row, "gen", s.gen)
	compare(&ok, row, "tsize", s.tsize)
	compare(&ok, row, "tgen", s.tgen)
	compare(&ok, row, "phase", s.phase)
	e_names := [?]string{"allocs", "frees", "begins", "ends", "attaches", "commits", "drops", "creates", "destroys"}
	compare_record(&ok, row, "e", e_names[:], s.e[:])
	p_names := [?]string{"comp", "size", "phase", "commits"}
	compare_record(&ok, row, "p", p_names[:], s.pr[:])
	return ok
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
			"create" = act_create,
			"create_fail" = act_create_fail,
			"ensure" = act_ensure,
			"ensure_fail" = act_ensure_fail,
			"begin" = act_begin,
			"begin_fail" = act_begin_fail,
			"end_attach" = act_end_attach,
			"end_nil" = act_end_nil,
			"end_fail" = act_end_fail,
			"discard" = act_discard,
			"commit" = act_commit,
			"release" = act_release,
			"destroy" = act_destroy,
		},
		matches  = matches,
	}
	s: Sut
	code := 0
	traces := 0
	for path in os.args[1:] {
		ok := false
		balanced := false
		{
			NS.scoped_autoreleasepool() // one pool per trace, spanning every step
			ok = q.replay(model, &s, path)
			abandon(&s) // always, even after an early failure
		}
		balanced = teardown(&s)
		free_all(context.temp_allocator)
		if !ok || !balanced {
			fmt.eprintln("FAILED trace", path)
			code = 1
			break
		}
		traces += 1
	}
	delete(model.actions)
	if code == 0 {
		fmt.printfln("REPLAY traces=%d steps=%d", traces, s.steps)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("replay: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
