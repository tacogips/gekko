#+build darwin
package gputest

// Scoped forwarding observer. Extracted from the benchmark observer: two versioned,
// Gekko-specific NSObject subclasses registered once, instance-per-scope proxies that
// forward every unhandled GPU selector (device, status, bindings, viewport, scissor) to
// the exact real receiver through forwardingTargetForSelector:, and interception of exactly
// the events the current emitters produce. The real command's class and methods are never
// mutated, no system class is swizzled and no queue is replaced.
//
// Ownership: a per-scope control block lives on the thread-safe process-lifetime C heap
// with an atomic reference count and an atomic live-block counter. It never touches caller
// allocators or fixture state in dealloc. The scope retains the real command and the active
// real encoder (+1 each, independently of proxy retention) and never retains an encoder
// proxy, so there are no cycles. No lock is held across a native forward or a user callback.
//
// The default (unobserved) route never reaches this file: no class registration, proxy
// allocation, interception or per-event branch exists outside `observe`.

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import MTL "vendor:darwin/Metal"
import "../gpu"
import lc "lifecycle"

foreign import objc_runtime "system:objc"

@(default_calling_convention = "c", private = "file")
foreign objc_runtime {
	objc_disposeClassPair :: proc(cls: ObjC.Class) ---
}

Event_Kind :: enum u8 {
	Open,
	End,
	Vertex,
	Fragment,
	Draw,
	Draw_Instanced,
}

// Encoder ordinals start at 1. Unused numeric fields are zero.
Event :: struct {
	kind:      Event_Kind,
	encoder:   u64,
	length:    u64,
	index:     u64,
	start:     u64,
	vertices:  u64,
	instances: u64,
}

Counts :: struct {
	opens:          u64,
	ends:           u64,
	vertex_calls:   u64,
	vertex_bytes:   u64,
	fragment_calls: u64,
	fragment_bytes: u64,
	draws:          u64,
	instances:      u64,
}

Observe_Callback :: proc(cmd: ^gpu.Command, user: rawptr) -> bool

@(private)
Scope :: struct {
	refs:           u32, // atomic
	mu:             sync.Mutex,
	owner_thread:   int,
	open:           bool, // admission open
	opening:        bool,
	ending:         bool,
	active_calls:   int,
	real_cmd:       ^MTL.CommandBuffer, // +1
	active_enc:     ^MTL.RenderCommandEncoder, // +1 while a real encoder is open
	active_ordinal: u64,
	next_ordinal:   u64,
	counts:         Counts,
	events:         [^]Event,
	capacity:       int,
	written:        int,
	fault:          bool, // any in-scope instrumentation fault
	imbalance:      bool, // a real encoder was still open at unwind
	proxy_fail:     ^int, // private allocation fault seam
}

@(private)
Proxy :: struct {
	scope:   ^Scope, // +1 reference
	real:    rawptr, // +1 retained real receiver
	ordinal: u64,
	ended:   bool, // guarded by the scope lock
}

@(private)
live_blocks: u64

// Number of control blocks still alive. Zero after every scope's proxies are released.
observer_live_blocks :: proc() -> u64 {
	return intrinsics.atomic_load(&live_blocks)
}

// ---- control block ------------------------------------------------------------------------

@(private)
scope_new :: proc(real: ^MTL.CommandBuffer, events: []Event, proxy_fail: ^int) -> ^Scope {
	s := (^Scope)(libc.calloc(1, size_of(Scope)))
	if s == nil {return nil}
	intrinsics.atomic_add(&live_blocks, 1)
	intrinsics.atomic_store_explicit(&s.refs, 1, .Relaxed)
	s.owner_thread = thread_id()
	s.open = true
	real->retain()
	s.real_cmd = real
	if len(events) > 0 {
		s.events = raw_data(events)
		s.capacity = len(events)
	}
	s.proxy_fail = proxy_fail
	return s
}

@(private)
scope_retain :: proc "contextless" (s: ^Scope) {
	intrinsics.atomic_add(&s.refs, 1)
}

@(private)
scope_release :: proc "contextless" (s: ^Scope) {
	if intrinsics.atomic_sub(&s.refs, 1) == 1 {
		libc.free(s)
		intrinsics.atomic_sub(&live_blocks, 1)
	}
}

@(private)
sat_add :: proc "contextless" (s: ^Scope, a: ^u64, b: u64) {
	r := a^ + b
	if r < a^ {
		a^ = max(u64)
		s.fault = true
	} else {
		a^ = r
	}
}

// Appends one event in actual message order. Called with the scope lock held.
@(private)
record :: proc "contextless" (s: ^Scope, e: Event) {
	if s.events == nil {return}
	if s.written >= s.capacity {
		s.fault = true // overflow: totals and forwarding continue, nothing is written
		return
	}
	s.events[s.written] = e
	s.written += 1
}

// Admission of an intercepted encoder message. Lock held. Misuse latches a fault only while
// the scope is still admitting, so a retired scope's frozen results stay untouched.
@(private)
admit_encoder :: proc(s: ^Scope, p: ^Proxy) -> (real: ^MTL.RenderCommandEncoder, ok: bool) {
	if !s.open {return nil, false}
	if s.owner_thread != thread_id() || s.opening || s.ending || p.ended || s.active_enc == nil || p.ordinal != s.active_ordinal {
		s.fault = true
		return nil, false
	}
	return s.active_enc, true
}

// ---- proxies --------------------------------------------------------------------------------

@(private)
proxy_of :: proc "contextless" (self: ObjC.id) -> ^Proxy {
	return (^Proxy)(ObjC.object_getIndexedIvars(self))
}

@(private = "file")
nsobject_class: ObjC.Class
@(private = "file")
cmd_class: ObjC.Class
@(private = "file")
enc_class: ObjC.Class
@(private = "file")
dealloc_sel: ObjC.SEL
@(private = "file")
classes_once: sync.Once
@(private = "file")
classes_ok: bool
@(private = "file")
classes_attempted: u32 // atomic: set the first time any scope reaches class registration

// True once any observation reached class registration. A process that never calls `observe`
// (the timed, unobserved route) must report false: nothing else in this file ever runs.
observer_classes_registered :: proc() -> bool {
	return intrinsics.atomic_load(&classes_attempted) != 0
}

// Releases the real receiver and the scope reference, then the superclass.
@(private)
proxy_dealloc :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL) {
	context = runtime.default_context()
	p := proxy_of(self)
	real, scope := p.real, p.scope
	p.real = nil
	p.scope = nil
	if real != nil {(^NS.Object)(real)->release()}
	if scope != nil {scope_release(scope)}
	sup := ObjC.objc_super {
		receiver    = self,
		super_class = nsobject_class,
	}
	send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, dealloc_sel)
}

// Returns the real command only while the scope is open on its owner thread.
@(private)
cmd_forward :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, sel: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil || p.real == nil {return nil}
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.open || s.owner_thread != thread_id() {return nil}
	return ObjC.id(p.real)
}

@(private)
enc_forward :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, sel: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil || p.real == nil {return nil}
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.open || s.owner_thread != thread_id() || p.ended {return nil}
	return ObjC.id(p.real)
}

@(private)
new_proxy :: proc(cls: ObjC.Class, scope: ^Scope, real: rawptr, ordinal: u64) -> ObjC.id {
	if scope.proxy_fail != nil && should_fail(scope.proxy_fail) {return nil}
	obj := ObjC.class_createInstance(cls, size_of(Proxy))
	if obj == nil {return nil}
	p := proxy_of(obj)
	scope_retain(scope)
	(^NS.Object)(real)->retain()
	p.scope = scope
	p.real = real
	p.ordinal = ordinal
	return obj
}

// Ends the scope's active real encoder exactly once. Used by the proxy end, by proxy
// allocation failure and by unwind. Returns whether this call performed the real end.
@(private)
end_active :: proc(s: ^Scope, ordinal: u64, forced: bool) -> bool {
	sync.mutex_lock(&s.mu)
	real, end_ordinal, ok := end_reserve(s, ordinal, forced)
	sync.mutex_unlock(&s.mu)
	if !ok {return false}
	end_finish(s, real, end_ordinal)
	return true
}

// Reserves the one real end of the active encoder. The scope lock MUST be held, so a
// caller that also marks its proxy ended does both in the same critical section.
@(private)
end_reserve :: proc(s: ^Scope, ordinal: u64, forced: bool) -> (real: ^MTL.RenderCommandEncoder, end_ordinal: u64, ok: bool) {
	if s.ending || s.active_enc == nil || (ordinal != 0 && ordinal != s.active_ordinal) {
		return nil, 0, false
	}
	s.ending = true
	s.active_calls += 1
	if forced {s.imbalance = true}
	return s.active_enc, s.active_ordinal, true
}

// Performs a reserved end: native endEncoding with no lock held, then the bookkeeping.
@(private)
end_finish :: proc(s: ^Scope, real: ^MTL.RenderCommandEncoder, end_ordinal: u64) {
	real->endEncoding()

	sync.mutex_lock(&s.mu)
	sat_add(s, &s.counts.ends, 1)
	record(s, Event{kind = .End, encoder = end_ordinal})
	s.active_enc = nil
	s.ending = false
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
	// Drop the block's +1 only after the real end and outside the lock.
	(^NS.Object)(real)->release()
}

@(private)
cmd_render_enc :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, rpd: ^MTL.RenderPassDescriptor) -> ^MTL.RenderCommandEncoder {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil || p.real == nil {return nil}

	sync.mutex_lock(&s.mu)
	if !s.open {
		sync.mutex_unlock(&s.mu)
		return nil
	}
	if s.owner_thread != thread_id() || s.opening || s.ending || s.active_enc != nil {
		s.fault = true
		sync.mutex_unlock(&s.mu)
		return nil
	}
	s.opening = true
	s.active_calls += 1
	sync.mutex_unlock(&s.mu)

	real_enc := (^MTL.CommandBuffer)(p.real)->renderCommandEncoderWithDescriptor(rpd)

	sync.mutex_lock(&s.mu)
	if real_enc == nil {
		s.opening = false
		s.fault = true // a failed real encoder request is a fault
		s.active_calls -= 1
		sync.mutex_unlock(&s.mu)
		return nil
	}
	real_enc->retain() // the control block's own +1, independent of any proxy
	s.next_ordinal += 1
	ordinal := s.next_ordinal
	sat_add(s, &s.counts.opens, 1)
	record(s, Event{kind = .Open, encoder = ordinal})
	s.active_enc = real_enc
	s.active_ordinal = ordinal
	s.opening = false
	sync.mutex_unlock(&s.mu)

	proxy := new_proxy(enc_class, s, real_enc, ordinal)
	if proxy == nil {
		// Wrapping failed after a real open: end it immediately and fail the scope.
		end_active(s, ordinal, false)
		sync.mutex_lock(&s.mu)
		s.fault = true
		s.active_calls -= 1
		sync.mutex_unlock(&s.mu)
		return nil
	}
	(^NS.Object)(proxy)->autorelease()
	sync.mutex_lock(&s.mu)
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
	return (^MTL.RenderCommandEncoder)(proxy)
}

@(private)
enc_end :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL) {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil {return}
	sync.mutex_lock(&s.mu)
	if _, ok := admit_encoder(s, p); !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	// Mark the proxy ended and reserve the one real end in the same critical section, so no
	// other thread can observe the proxy ended while the scope is still unreserved.
	real, end_ordinal, ok := end_reserve(s, p.ordinal, false)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	p.ended = true
	sync.mutex_unlock(&s.mu)
	end_finish(s, real, end_ordinal)
}

@(private)
enc_vbytes :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, bytes: rawptr, length: NS.UInteger, index: NS.UInteger) {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil {return}
	sync.mutex_lock(&s.mu)
	real, ok := admit_encoder(s, p)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	sat_add(s, &s.counts.vertex_calls, 1)
	sat_add(s, &s.counts.vertex_bytes, u64(length))
	record(s, Event{kind = .Vertex, encoder = p.ordinal, length = u64(length), index = u64(index)})
	s.active_calls += 1
	sync.mutex_unlock(&s.mu)
	real->setVertexBytes_length_atIndex(bytes, length, index)
	sync.mutex_lock(&s.mu)
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
}

@(private)
enc_fbytes :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, bytes: rawptr, length: NS.UInteger, index: NS.UInteger) {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil {return}
	sync.mutex_lock(&s.mu)
	real, ok := admit_encoder(s, p)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	sat_add(s, &s.counts.fragment_calls, 1)
	sat_add(s, &s.counts.fragment_bytes, u64(length))
	record(s, Event{kind = .Fragment, encoder = p.ordinal, length = u64(length), index = u64(index)})
	s.active_calls += 1
	sync.mutex_unlock(&s.mu)
	real->setFragmentBytes_(bytes, length, index)
	sync.mutex_lock(&s.mu)
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
}

@(private)
enc_draw :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, prim: MTL.PrimitiveType, vstart: NS.UInteger, vcount: NS.UInteger) {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil {return}
	sync.mutex_lock(&s.mu)
	real, ok := admit_encoder(s, p)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	sat_add(s, &s.counts.draws, 1)
	sat_add(s, &s.counts.instances, 1)
	record(s, Event{kind = .Draw, encoder = p.ordinal, start = u64(vstart), vertices = u64(vcount), instances = 1})
	s.active_calls += 1
	sync.mutex_unlock(&s.mu)
	real->drawPrimitives_vertexStart_vertexCount(prim, vstart, vcount)
	sync.mutex_lock(&s.mu)
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
}

@(private)
enc_draw_inst :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, prim: MTL.PrimitiveType, vstart: NS.UInteger, vcount: NS.UInteger, icount: NS.UInteger) {
	context = runtime.default_context()
	p := proxy_of(self)
	s := p.scope
	if s == nil {return}
	sync.mutex_lock(&s.mu)
	real, ok := admit_encoder(s, p)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return
	}
	sat_add(s, &s.counts.draws, 1)
	sat_add(s, &s.counts.instances, u64(icount))
	record(s, Event{kind = .Draw_Instanced, encoder = p.ordinal, start = u64(vstart), vertices = u64(vcount), instances = u64(icount)})
	s.active_calls += 1
	sync.mutex_unlock(&s.mu)
	real->drawPrimitives_vertexStart_vertexCount_instanceCount(prim, vstart, vcount, icount)
	sync.mutex_lock(&s.mu)
	s.active_calls -= 1
	sync.mutex_unlock(&s.mu)
}

// ---- class registration -------------------------------------------------------------------

@(private)
CMD_CLASS_NAME :: "GekkoGputestCommandObserverV1"
@(private)
ENC_CLASS_NAME :: "GekkoGputestEncoderObserverV1"

@(private = "file")
add_method :: proc(cls: ObjC.Class, selector: cstring, imp: rawptr, types: cstring) -> bool {
	return bool(ObjC.class_addMethod(cls, ObjC.sel_registerName(selector), auto_cast imp, types))
}

// Registers both classes exactly once. A preexisting foreign class, failed allocation,
// failed method installation or incomplete pair is rejected and the unregistered pair is
// disposed. Registered classes have process lifetime.
@(private)
register_classes :: proc() {
	intrinsics.atomic_store(&classes_attempted, 1)
	nsobject_class = intrinsics.objc_find_class("NSObject")
	dealloc_sel = intrinsics.objc_find_selector("dealloc")
	if nsobject_class == nil || dealloc_sel == nil {return}
	if ObjC.objc_lookUpClass(CMD_CLASS_NAME) != nil || ObjC.objc_lookUpClass(ENC_CLASS_NAME) != nil {return}

	cc := ObjC.objc_allocateClassPair(nsobject_class, CMD_CLASS_NAME, 0)
	ec := ObjC.objc_allocateClassPair(nsobject_class, ENC_CLASS_NAME, 0)
	ok := cc != nil && ec != nil
	if ok {
		ok = add_method(cc, "forwardingTargetForSelector:", rawptr(cmd_forward), "@@::") &&
		     add_method(cc, "renderCommandEncoderWithDescriptor:", rawptr(cmd_render_enc), "@@:@") &&
		     add_method(cc, "dealloc", rawptr(proxy_dealloc), "v@:") &&
		     add_method(ec, "forwardingTargetForSelector:", rawptr(enc_forward), "@@::") &&
		     add_method(ec, "endEncoding", rawptr(enc_end), "v@:") &&
		     add_method(ec, "setVertexBytes:length:atIndex:", rawptr(enc_vbytes), "v@:^vQQ") &&
		     add_method(ec, "setFragmentBytes:length:atIndex:", rawptr(enc_fbytes), "v@:^vQQ") &&
		     add_method(ec, "drawPrimitives:vertexStart:vertexCount:", rawptr(enc_draw), "v@:QQQ") &&
		     add_method(ec, "drawPrimitives:vertexStart:vertexCount:instanceCount:", rawptr(enc_draw_inst), "v@:QQQQ") &&
		     add_method(ec, "dealloc", rawptr(proxy_dealloc), "v@:")
	}
	if !ok {
		if cc != nil {objc_disposeClassPair(cc)}
		if ec != nil {objc_disposeClassPair(ec)}
		return
	}
	ObjC.objc_registerClassPair(cc)
	ObjC.objc_registerClassPair(ec)
	cmd_class = cc
	enc_class = ec
	classes_ok = true
}

@(private)
ensure_classes :: proc() -> bool {
	sync.once_do(&classes_once, register_classes)
	return classes_ok
}

// ---- observe ------------------------------------------------------------------------------------

// Synchronous diagnostic encoding borrow. The callback receives a scoped ^gpu.Command that
// forwards to the real command while counting the intercepted events. The returned counts are
// measured, never derived from run lists or emitter stats. Instrumentation status is returned
// independently of callback success: invoked and callback_ok are false on setup failure.
// `events` may be nil (recording disabled); otherwise event_count is the written prefix and
// overflow latches .Observation while totals and forwarding continue.
observe :: proc(
	k: ^Command,
	callback: Observe_Callback,
	user: rawptr,
	events: []Event = nil,
) -> (
	counts: Counts,
	event_count: int,
	invoked: bool,
	callback_ok: bool,
	status: Status,
) {
	// Precedence: owner and phase, then arguments, then setup. A rejected request must never
	// register classes or allocate anything.
	r, inp, gs, done := cmd_gate(k, .Observe_Enter)
	if done {return {}, 0, false, false, gs}
	if callback == nil {inp.outcome = .Bad_Input}
	if st := dry_run(r, inp); st != .Ok {return {}, 0, false, false, st}
	if !ensure_classes() {inp.outcome = .Observation}

	scope: ^Scope
	proxy: ObjC.id
	if inp.outcome == .Success {
		scope = scope_new(k.cmd, events, &k.fixture.fault.proxy)
		if scope == nil {
			inp.outcome = .Observation
		} else {
			proxy = new_proxy(cmd_class, scope, k.cmd, 0)
			if proxy == nil {inp.outcome = .Observation}
		}
	}
	st, _ := lc.transition(r, inp)
	if st != .Ok {
		if proxy != nil {(^NS.Object)(proxy)->release()}
		if scope != nil {
			if scope.real_cmd != nil {
				scope.real_cmd->release()
				scope.real_cmd = nil
			}
			scope_release(scope)
		}
		return {}, 0, false, false, st
	}
	// The scope retains the real command; the owner keeps its own reference throughout.
	// A nested pool around the borrow drains caller-visible autoreleased proxies before unwind.
	{
		NS.scoped_autoreleasepool()
		invoked = true
		callback_ok = callback((^gpu.Command)(proxy), user)
	}

	// Stop admission, end any still-open real encoder once, freeze and invalidate the borrow.
	sync.mutex_lock(&scope.mu)
	scope.open = false
	sync.mutex_unlock(&scope.mu)
	for {
		sync.mutex_lock(&scope.mu)
		calls := scope.active_calls
		sync.mutex_unlock(&scope.mu)
		if calls == 0 {break}
		intrinsics.cpu_relax()
	}
	end_active(scope, 0, true)
	sync.mutex_lock(&scope.mu)
	counts = scope.counts
	event_count = scope.written
	fault := scope.fault
	imbalance := scope.imbalance
	scope.events = nil
	scope.capacity = 0
	real := scope.real_cmd
	scope.real_cmd = nil
	sync.mutex_unlock(&scope.mu)
	if real != nil {real->release()}

	exit := cmd_input(k, .Observe_Exit)
	exit.opens = counts.opens
	exit.callback_ok = callback_ok
	exit.fault = fault
	exit.imbalance = imbalance
	status, _ = lc.transition(r, exit)
	f := k.fixture
	f.native.encoders_opened += counts.opens
	f.native.encoders_ended += counts.ends

	(^NS.Object)(proxy)->release()
	scope_release(scope)
	return
}
