#+build darwin
#+feature dynamic-literals
package main

// Replays Quint ITF traces of quad_store/lifecycle.qnt through the REAL quad_store operations.
// Build with -define:QUAD_STORE_TEST_HOOKS=true (the package then exposes failure injection, the
// device limit override, the acquisition counters and the capture of native encoder calls). Each
// trace starts with `init`: a zeroed Store, fresh counters, the device limit forced to 8192 bytes
// and no pending reader. Every other step calls the production operation named by `op` with
// arguments taken from `arg` alone (candidate faults are armed from the action name), then
// observes the resulting state INDEPENDENTLY:
//   * the store from its fields, the renderer from gpu.ready and its device pointer, the pending
//     reader from the harness command buffer;
//   * acquisition and release balances from counters incremented at the native call sites;
//   * encoder setters and draws from the capture recorded at the actual calls.
// Nothing restores state from expected columns and there is no second transition engine.
//
// Device drift of the renderer is real: the renderer's device pointer is replaced by a value that
// is only ever compared. The encoder on another device is the comparison-only identity of the
// hooks. Physical two-device coverage is reported separately by check.py when available.
//
// Pending readers. The first successful encode opens a command buffer and an encoder on a real
// target; later encodes reuse them. `complete` ends the encoder, commits and waits. `abandon`
// ends the encoder and drops the command unsubmitted. `timeout` does nothing, so the reader stays
// pinned and the model withholds every mutation. Cleanup after every trace, including early
// failure: retire the reader, restore the renderer, destroy the store twice, require
// acquired == released, detach the hooks and release the target.
//
// Usage: replay TRACE...   Exit codes: 0 ok, 1 replay failure, 2 setup, 3 memory error.
// Prints `REPLAY traces=N steps=M`.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import gpu "../../gpu"
import m "../../metal"
import q "../../vendor/raven/quint-odin"
import qs ".."
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

LIMIT :: 8192
TARGET :: 16

Obs :: struct {
	ini, dead, rdev, edev, buf, cap, live, acq, rel, open, draws: int,
}

Sut :: struct {
	r:       m.Renderer,
	r_live:  bool,
	real:    ^MTL.Device,
	up:      bool,
	h:       qs.Test_Hooks,
	events:  []qs.Trace_Event,
	store:   qs.Store,
	records: [512]qs.Record,
	target:  ^MTL.Texture,
	cmd:     ^gpu.Command,
	enc:     ^gpu.Encoder,
	n0:      int,
	op:      string,
	arg:     int,
	res:     int,
	eff:     int,
	doff:    int,
	dcnt:    int,
	dc:      int,
	du:      int,
	db:      int,
	bad:     bool,
	steps:   int,
}

observe :: proc(s: ^Sut) -> Obs {
	o: Obs
	o.ini = 1 if s.store.initialized else 0
	o.dead = 0 if gpu.ready(&s.r) else 1
	o.rdev = 1 if s.r.device == s.real else 2
	o.edev = 2 if s.h.enc_foreign else 1
	o.buf = 1 if s.store.buffer != nil else 0
	o.cap, o.live = s.store.capacity, s.store.live
	o.acq, o.rel = s.h.acquired, s.h.released
	o.open = 1 if s.cmd != nil else 0
	for i in 0 ..< s.h.n {
		if qs.Test_Event_Kind(s.events[i].kind) == .Draw {
			o.draws += 1
		}
	}
	return o
}

// Derive the step's effect columns from the capture of THIS step and check its exact shape.
scan_effects :: proc(s: ^Sut) {
	seen: [3]int
	for i in s.n0 ..< s.h.n {
		e := s.events[i]
		switch qs.Test_Event_Kind(e.kind) {
		case .Bind_Pipeline:
			s.eff += 1
			seen[0] += 1
			if e.ptr != rawptr(s.store.pipeline) || seen[1] != 0 || seen[2] != 0 {
				fmt.eprintln("  pipeline bind order or identity")
				s.bad = true
			}
		case .Bind_Buffer:
			s.eff += 1
			seen[1] += 1
			s.doff = int(e.v[0])
			if e.ptr != rawptr(s.store.buffer) || e.v[1] != 0 || seen[0] != 1 || seen[2] != 0 {
				fmt.eprintln("  buffer bind order, identity or slot")
				s.bad = true
			}
		case .Draw:
			s.eff += 1
			seen[2] += 1
			s.dcnt = int(e.v[3])
			if e.v[0] != i64(MTL.PrimitiveType.TriangleStrip) || e.v[1] != 0 || e.v[2] != 4 || e.v[4] != 0 ||
			   seen[0] != 1 || seen[1] != 1 {
				fmt.eprintln("  draw arguments or order")
				s.bad = true
			}
		case .Copy, .Create, .Release:
			if s.op == "validate" || s.op == "encode" {
				fmt.eprintln("  a read allocated, copied or released")
				s.bad = true
			}
		}
	}
}

// ---- fixture ---------------------------------------------------------------------------------------

make_target :: proc(s: ^Sut) -> bool {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, TARGET, TARGET, false)
	if td == nil {
		return false
	}
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Private)
	s.target = s.r.device->newTextureWithDescriptor(td)
	return s.target != nil
}

// Open a command buffer and an encoder on the real target. Nothing is submitted yet.
open_command :: proc(s: ^Sut) -> bool {
	s.cmd = s.r.queue->commandBuffer()
	if s.cmd == nil {
		fmt.eprintln("command buffer allocation failed")
		return false
	}
	pass := gpu.overlay_pass(s.target)
	s.enc = gpu.begin_overlay(s.cmd, pass) if pass != nil else nil
	if s.enc == nil {
		fmt.eprintln("encoder allocation failed")
		s.cmd = nil
		return false
	}
	return true
}

// End the encoder and drop the command unsubmitted. Safe without a pending command.
abandon_command :: proc(s: ^Sut) {
	if s.enc != nil {
		gpu.end_overlay(s.enc)
	}
	s.enc, s.cmd = nil, nil
}

complete_command :: proc(s: ^Sut) -> bool {
	if s.cmd == nil {
		return true
	}
	cmd := s.cmd
	gpu.end_overlay(s.enc)
	s.enc, s.cmd = nil, nil
	cmd->commit()
	cmd->waitUntilCompleted()
	if !gpu.completed(cmd) {
		fmt.eprintln("command did not complete")
		return false
	}
	return true
}

teardown :: proc(s: ^Sut) -> bool {
	if !s.up {
		return true
	}
	abandon_command(s) // retire the reader first
	if s.r_live {
		s.r.device = s.real
		s.r.state = .Ready // a trace may end with the renderer drifted or marked dead
	}
	qs.destroy(&s.store)
	qs.destroy(&s.store) // idempotent
	ok := s.h.acquired == s.h.released && !s.h.overflow && s.store == (qs.Store{})
	if !ok {
		fmt.eprintfln(
			"unbalanced acquisitions: acquired %d released %d overflow %v",
			s.h.acquired, s.h.released, s.h.overflow,
		)
	}
	qs.test_detach()
	if s.target != nil {
		s.target->release()
		s.target = nil
	}
	s.up = false
	return ok
}

// ---- actions ---------------------------------------------------------------------------------------

argument :: proc(s: ^Sut, name: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.up {
		fmt.eprintln("operation before init")
		return false
	}
	v, ok := q.integer(row["arg"])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", name, lo, hi)
		return false
	}
	s.op, s.arg, s.res = name, int(v), 0
	s.eff, s.doff, s.dcnt, s.dc, s.du, s.db = 0, 0, 0, 0, 0, 0
	s.n0 = s.h.n
	return true
}

consumed :: proc(what: string) -> bool {
	if qs.test_armed() {
		fmt.eprintfln("injected failure %s was not consumed", what)
		return false
	}
	return true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if v, ok := q.integer(row["arg"]); !ok || v != 0 {
		fmt.eprintln("bad argument arg (want 0..0)")
		return false
	}
	if !teardown(s) {
		return false
	}
	s.h = {}
	s.h.events = s.events
	s.store = {}
	s.r.device, s.r.state = s.real, .Ready
	qs.test_attach(&s.h)
	qs.test_set_limit(LIMIT)
	if !make_target(s) {
		fmt.eprintln("fixture target allocation failed")
		return false
	}
	s.up = true
	s.op, s.arg, s.res = "init", 0, 0
	s.eff, s.doff, s.dcnt, s.dc, s.du, s.db, s.n0 = 0, 0, 0, 0, 0, 0, 0
	return true
}

act_init_s :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "init_s", row, 0, 0) {
		return false
	}
	before := s.store
	s.res = int(qs.init(&s.store, &s.r))
	if s.res != 0 && s.store != before {
		fmt.eprintln("a failed init must leave the storage untouched")
		return false
	}
	return true
}

do_upload :: proc(s: ^Sut, row: q.Row, name: string, fault: qs.Test_Fault, nildata: bool) -> bool {
	if !argument(s, name, row, 0, 300) {
		return false
	}
	if fault != .None {
		qs.test_arm(fault)
	}
	d: qs.Delta
	e: qs.Error
	if nildata {
		raw := runtime.Raw_Slice{nil, s.arg}
		d, e = qs.upload(&s.store, transmute([]qs.Record)raw)
	} else {
		d, e = qs.upload(&s.store, s.records[:s.arg])
	}
	s.res = int(e)
	s.dc, s.du, s.db = int(d.buffer_creations), int(d.buffer_uploads), int(d.uploaded_bytes)
	ok := consumed(name)
	if e != .None && d != (qs.Delta{}) {
		fmt.eprintln("a failed upload must report a zero Delta")
		ok = false
	}
	return ok
}

act_upload :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload", .None, false)
}

act_upload_nildata :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_nildata", .None, true)
}

act_upload_nilbuf :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_nilbuf", .Nil_Buffer, false)
}

act_upload_foreign :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_foreign", .Cand_Foreign, false)
}

act_upload_mode :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_mode", .Cand_Mode, false)
}

act_upload_short :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_short", .Cand_Short, false)
}

act_upload_nilc :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_upload(s, row, "upload_nilc", .Cand_Nil_Contents, false)
}

act_validate :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "validate", row, 0, 999999) {
		return false
	}
	before := s.store
	s.res = int(qs.validate_range(&s.store, s.arg / 1000, s.arg % 1000))
	return before == s.store
}

act_encode :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "encode", row, 0, 999999) {
		return false
	}
	fresh := s.cmd == nil
	if fresh && !open_command(s) {
		return false
	}
	before := s.store
	s.res = int(qs.encode(&s.store, s.enc, s.arg / 1000, s.arg % 1000))
	if s.res != 0 && fresh {
		abandon_command(s) // no draw was issued, so no reader exists
	}
	return before == s.store
}

act_complete :: proc(s: ^Sut, row: q.Row) -> bool {
	return argument(s, "complete", row, 0, 0) && complete_command(s)
}

act_abandon :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "abandon", row, 0, 0) {
		return false
	}
	abandon_command(s)
	return true
}

act_timeout :: proc(s: ^Sut, row: q.Row) -> bool {
	// A failed drain: nothing is retired and the command stays pinned.
	return argument(s, "timeout", row, 0, 0) && s.cmd != nil
}

act_destroy :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "destroy", row, 0, 0) {
		return false
	}
	if s.cmd != nil {
		fmt.eprintln("destroy while a reader is pending")
		return false
	}
	qs.destroy(&s.store)
	return true
}

act_set_rdev :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_rdev", row, 1, 2) {
		return false
	}
	s.r.device = s.real if s.arg == 1 else (^MTL.Device)(rawptr(uintptr(0xBAD000)))
	return true
}

act_set_rdead :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_rdead", row, 0, 1) {
		return false
	}
	s.r.state = .Draining if s.arg == 1 else .Ready
	return true
}

act_set_edev :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_edev", row, 1, 2) {
		return false
	}
	qs.test_set_encoder_foreign(s.arg == 2)
	return true
}

// ---- comparison ------------------------------------------------------------------------------------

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

compare_in :: proc(ok: ^bool, rec: q.Row, name: string, actual: int) {
	expected, decoded := q.integer(rec[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for st.%s", name)
		ok^ = false
	} else if expected != i64(actual) {
		fmt.eprintfln("  field st.%s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	s.steps += 1
	scan_effects(s)
	ok := !s.bad
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "res", s.res)
	compare(&ok, row, "eff", s.eff)
	compare(&ok, row, "doff", s.doff)
	compare(&ok, row, "dcnt", s.dcnt)
	compare(&ok, row, "dc", s.dc)
	compare(&ok, row, "du", s.du)
	compare(&ok, row, "db", s.db)
	st, is_rec := row["st"].(q.Row)
	if !is_rec {
		fmt.eprintln("  malformed record st")
		return false
	}
	o := observe(s)
	compare_in(&ok, st, "ini", o.ini)
	compare_in(&ok, st, "dead", o.dead)
	compare_in(&ok, st, "rdev", o.rdev)
	compare_in(&ok, st, "edev", o.edev)
	compare_in(&ok, st, "buf", o.buf)
	compare_in(&ok, st, "cap", o.cap)
	compare_in(&ok, st, "live", o.live)
	compare_in(&ok, st, "acq", o.acq)
	compare_in(&ok, st, "rel", o.rel)
	compare_in(&ok, st, "open", o.open)
	compare_in(&ok, st, "draws", o.draws)
	if s.h.overflow {
		fmt.eprintln("  capture overflow")
		ok = false
	}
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

	s: Sut
	if status, reason := m.renderer_init_checked(&s.r); status != .Ready {
		fmt.eprintfln("renderer: %s", reason)
		delete(reason)
		os.exit(2)
	}
	s.r_live = true
	s.real = s.r.device
	s.events = make([]qs.Trace_Event, 4096)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"init_s" = act_init_s,
			"upload" = act_upload,
			"upload_nildata" = act_upload_nildata,
			"upload_nilbuf" = act_upload_nilbuf,
			"upload_foreign" = act_upload_foreign,
			"upload_mode" = act_upload_mode,
			"upload_short" = act_upload_short,
			"upload_nilc" = act_upload_nilc,
			"validate" = act_validate,
			"encode" = act_encode,
			"complete" = act_complete,
			"abandon" = act_abandon,
			"timeout" = act_timeout,
			"destroy" = act_destroy,
			"set_rdev" = act_set_rdev,
			"set_rdead" = act_set_rdead,
			"set_edev" = act_set_edev,
		},
		matches  = matches,
	}
	code := 0
	traces := 0
	for path in os.args[1:] {
		ok := false
		balanced := false
		{
			NS.scoped_autoreleasepool() // one pool per trace, spanning every step
			s.bad = false
			ok = q.replay(model, &s, path)
			balanced = teardown(&s) // always, even after an early failure
		}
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
	delete(s.events)
	m.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	// Exiting here keeps the only handles until the process ends; returning would drop them.
	if !m.renderer_destroy_checked(&s.r) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("replay: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
