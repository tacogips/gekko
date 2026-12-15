#+build darwin
package gputest

// Offscreen GPU test fixtures: backend-neutral operations over Gekko GPU handles.
//
// Owners are caller-stable, zero-initialized, noncopyable by contract and used on their
// creating thread. They carry private implementation storage; every operation validates
// identity and generation through the shared lifecycle.transition before touching it.
// No native selector dispatch, raw native pointer escape or duplicate API family is
// exposed: signatures use only gpu.* handles, plain integers and enums.
//
// Only tests and benchmarks import this package. No production package imports it.

import "base:runtime"
import "core:sync"
import "../gpu"
import m "../metal"
import lc "lifecycle"

// The only backend value this package takes from the private metal import. Not exported.
@(private)
PIXEL :: m.PIXEL_FORMAT

Status :: lc.Status
Storage :: lc.Storage // .Shared (CPU visible) or .Private (device only)

Load_Action :: enum u8 {
	Load,
	Clear,
}

Diagnostic_Kind :: enum u8 {
	Missing, // descriptor without any attachment texture
	RGBA, // RGBA8Unorm renderable
	Sample_Only, // BGRA8Unorm shader-read only (not renderable)
	BGRA, // BGRA8Unorm renderable at a caller-selected extent
	MSAA4,
	Resolve,
	Color1,
	Level,
	Slice,
	Depth_Plane,
	Width,
	Height,
	Array_Length,
	Depth,
	Stencil,
	Matching_Size,
	Array_2D, // Two private BGRA8Unorm slices, one sample per pixel.
	// Appended. Both are real BGRA8Unorm render targets for validation only, never opened.
	Memoryless, // single-sample memoryless 2D, attachment actions DontCare / DontCare
}

// Real native effects observed by the adapter, separately from the logical model, so tests
// can check that the lifecycle effects correspond to real acquisition, end and release.
Native_Counts :: struct {
	textures_made:     u64,
	textures_released: u64,
	commands_made:     u64,
	commands_released: u64,
	buffers_made:      u64,
	buffers_released:  u64,
	descriptors_made:  u64,
	descriptors_freed: u64,
	encoders_opened:   u64,
	encoders_ended:    u64,
	blits_opened:      u64,
	blits_ended:       u64,
	submits:           u64,
	waits:             u64,
	copies:            u64,
}

// Private fault seams. A positive counter fails the Nth next acquisition of that kind.
// The type is not nameable outside the package; only in-package tests inject faults.
@(private)
Fault_Plan :: struct {
	texture:       int,
	command:       int,
	descriptor:    int,
	encoder:       int,
	buffer:        int,
	blit:          int,
	output:        int, // pixel output / device-name allocation
	proxy:         int, // observer proxy allocation
	device_mixup:  bool, // force the device compatibility predicate to report unequal devices
	wait_error:    bool, // after a real wait, report a terminal GPU error (once)
	wait_pending:  bool, // after a real wait, report a nonterminal result (once)
	capability:    bool, // force the MSAA4 / Memoryless capability query to report false (does not consume counters)
	late_descriptor: int, // after texture creation, before the pass descriptor is created
	post_retain:   int, // after the pass descriptor is retained and its attachment configured
}

// Failing stage of the most recent diagnostic acquisition. Reporting only: set by
// make_diagnostic_pass, read by in-package tests.
@(private)
Diag_Stage :: enum u8 {
	None,
	Device, // nil device, no dispatch
	Capability, // verified device incapability (.Unsupported)
	Early_Descriptor,
	Texture,
	Late_Descriptor,
	Pass_Descriptor,
	Attachment,
	Post_Retain,
}

Fixture :: struct {
	rec:      lc.Fixture,
	self:     ^Fixture,
	thread:   int,
	renderer: gpu.Renderer,
	native:   Native_Counts,
	fault:    Fault_Plan,
	diag_stage: Diag_Stage,
	diag_capability: u8, // 0 unqueried, 1 reported false, 2 reported true (last MSAA4 / Memoryless attempt)
}

Color :: struct {
	rec:     lc.Color,
	self:    ^Color,
	thread:  int,
	fixture: ^Fixture,
	texture: ^gpu.Target, // owned +1
	size:    [2]int,
	sampled: bool,
}

Diagnostic_Pass :: struct {
	rec:     lc.Diag,
	self:    ^Diagnostic_Pass,
	thread:  int,
	fixture: ^Fixture,
	desc:    ^gpu.Pass, // owned +1
	texture: ^gpu.Target, // owned +1, nil for .Missing
	kind:    Diagnostic_Kind,
	size:    [2]int,
}

Command :: struct {
	rec:        lc.Cmd,
	self:       ^Command,
	thread:     int,
	fixture:    ^Fixture,
	color:      ^Color,
	cmd:        ^gpu.Command, // retained +1 real command
	pass:       ^gpu.Pass, // retained descriptor slot
	enc:        ^gpu.Encoder, // retained +1 while a fixture encoder is active
	staging:    rawptr, // opaque native staging buffer, retained +1 once staged
	plan:       Readback_Plan,
	size:       [2]int,
	gpu_start:  f64,
	gpu_end:    f64,
}

// Per-run additive statistics of one quad emission (caller sums them).
Quad_Stats :: struct {
	draws:   u64,
	visible: u64,
	bytes:   u64,
}

Memory_Sample :: struct {
	device_allocated: u64,
	device_valid:     bool,
	resident:         u64,
	resident_valid:   bool,
	resident_max:     u64,
	resident_max_valid: bool,
}

// ---- shared plumbing -----------------------------------------------------------------

@(private)
thread_id :: proc() -> int {
	return int(sync.current_thread_id())
}

// Reliable internal allocator for upstream diagnostics formatted outside caller control.
@(private)
internal_allocator :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// Tests the owner's identity before any link is followed. A nil `self` is an unbound,
// zero-initialized owner: acceptable only for acquisitions and empty cleanup.
@(private)
owner_bad :: proc(self, want: rawptr, thread: int) -> bool {
	if self == nil {return false}
	return self != want || thread != thread_id()
}

// A scratch evaluation of one operation: eligibility is decided before any effect, then the
// observed native outcome is applied once with the real records.
@(private)
dry_run :: proc(r: lc.Records, inp: lc.Input) -> lc.Status {
	f: lc.Fixture
	c: lc.Color
	d: lc.Diag
	k: lc.Cmd
	s := lc.Records{}
	if r.f != nil {
		f = r.f^
		s.f = &f
	}
	if r.c != nil {
		c = r.c^
		s.c = &c
	}
	if r.d != nil {
		d = r.d^
		s.d = &d
	}
	if r.k != nil {
		k = r.k^
		s.k = &k
	}
	st, _ := lc.transition(s, inp)
	return st
}

// Counted fault seam: returns true when the Nth next acquisition must fail.
@(private)
should_fail :: proc(counter: ^int) -> bool {
	if counter^ > 0 {
		counter^ -= 1
		return counter^ == 0
	}
	return false
}

@(private)
status_from_pass_error :: proc(e: gpu.Pass_Error) -> Status {
	switch e {
	case .None:
		return .Ok
	case .Invalid_Target:
		return .Bad_Input
	case .Unavailable:
		return .Device_Mismatch
	case .Already_Submitted:
		return .Phase
	}
	return .Unavailable
}
