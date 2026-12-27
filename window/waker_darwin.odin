#+build darwin
package window

// A wake of the main thread that any thread may signal. The host owns it, independent of any
// window session, like `Service_Timer`: one version 0 source on the main run loop.

import "base:intrinsics"
import "base:runtime"
import CF "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"

Waker_Error :: enum u8 {
	None,
	Not_Main_Thread,
	Invalid_Argument, // callback
	Invalid_Owner, // nil, or a copy of an owner that holds a source
	Already_Started, // the owner holds a source until `waker_release` succeeds
	Busy, // called from the call: release again after it returned
	Native, // the run-loop source could not be created
}

Waker_Proc :: #type proc(k: ^Waker, user: rawptr)

// Opaque: its fields belong to the `waker_*` procedures. The zero value is an empty owner. A
// started owner must stay at the same address until `waker_release` returns `.None`.
Waker :: struct {
	self:    ^Waker, // set while the owner holds a source, so a copy is recognized
	source:  CF.RunLoopSourceRef, // +1, on the main run loop; fixed from start to release
	call:    Waker_Proc,
	user:    rawptr, // lifetime: borrowed from the host until `waker_release` returns `.None`
	pending: u32, // atomic: 1 from a signal until a delivery takes it
	live:    bool, // false once invalidated: no further delivery
	depth:   int, // calls on the stack
}

// Native steps, replaceable by tests.
@(private)
Waker_Ops :: struct {
	main_thread: proc() -> bool,
	create:      proc(owner: ^Waker) -> CF.RunLoopSourceRef,
	add:         proc(source: CF.RunLoopSourceRef, common: bool),
	signal:      proc(source: CF.RunLoopSourceRef),
	wake:        proc(),
	invalidate:  proc(source: CF.RunLoopSourceRef),
	drop:        proc(source: CF.RunLoopSourceRef),
}

@(private)
native_waker_ops := Waker_Ops {
	main_thread = proc() -> bool {return bool(NS.Thread.isMainThreadStatic())},
	create = proc(owner: ^Waker) -> CF.RunLoopSourceRef {
		// Core Foundation copies the context. lifetime: `info` is the owner, which outlives
		// the source's last perform (`waker_release` invalidates on the performing thread).
		source_context := CF.RunLoopSourceContext{info = owner, perform = waker_perform}
		return CF.RunLoopSourceCreate(nil, 0, &source_context)
	},
	// The default mode; `common` adds the common modes, so it is also delivered while a menu
	// or a resize tracks events. These are the situations of a `Service_Timer` tick.
	add = proc(source: CF.RunLoopSourceRef, common: bool) {
		loop := CF.RunLoopGetMain()
		CF.RunLoopAddSource(loop, source, CF.kRunLoopDefaultMode)
		if common {
			CF.RunLoopAddSource(loop, source, CF.kRunLoopCommonModes)
		}
	},
	signal = proc(source: CF.RunLoopSourceRef) {CF.RunLoopSourceSignal(source)},
	wake = proc() {CF.RunLoopWakeUp(CF.RunLoopGetMain())},
	invalidate = proc(source: CF.RunLoopSourceRef) {CF.RunLoopSourceInvalidate(source)},
	drop = proc(source: CF.RunLoopSourceRef) {CF.Release(rawptr(source))},
}

@(private, thread_local)
waker_ops_seam: ^Waker_Ops

@(private = "file")
waker_ops :: proc "contextless" () -> ^Waker_Ops {
	return waker_ops_seam if waker_ops_seam != nil else &native_waker_ops
}

// Adds one source for `call(k, user)` to the main run loop, in the default mode and, with
// `common_modes`, in the common modes too. Main thread only. On any error `k` is left as it
// was. A live owner never gets a second source.
waker_start :: proc(k: ^Waker, call: Waker_Proc, user: rawptr, common_modes := false) -> Waker_Error {
	ops := waker_ops()
	if !ops.main_thread() {return .Not_Main_Thread}
	if k == nil || (k.self != nil && k.self != k) {return .Invalid_Owner}
	if k.self == k {return .Already_Started}
	if call == nil {return .Invalid_Argument}
	source := ops.create(k)
	if source == nil {return .Native}
	k^ = {self = k, source = source, call = call, user = user, live = true}
	ops.add(source, common_modes)
	return .None
}

// Asks for one call on the main thread. Any thread, between a successful `waker_start` and
// `waker_release`; no allocation, no lock of this package and no Objective-C message, so it is
// safe at any rate. Signals are coalesced: any number before the delivery give one call, and a
// signal during or after a call gives another one. A signal after release is a use after free
// that Gekko cannot detect.
//
// No signal is lost: the exchange to pending comes before the source is signalled, and a
// delivery exchanges to idle before it calls. A signal ordered before that second exchange is
// seen by the call that follows it (the exchanges also order the signaller's writes before the
// call); one ordered after it leaves the word pending with the source signalled again.
waker_signal :: proc(k: ^Waker) {
	if k == nil || k.source == nil {return}
	ops := waker_ops()
	intrinsics.atomic_exchange(&k.pending, 1)
	ops.signal(k.source)
	ops.wake()
}

// Delivers a pending signal now and reports whether it did, for a loop that does not run the
// run loop. Main thread only; false from inside the call.
waker_poll :: proc(k: ^Waker) -> bool {
	if !waker_ops().main_thread() || k == nil || k.self != k {return false}
	return waker_deliver(k)
}

// Invalidates the source, then releases it and empties `k`. From inside the call it returns
// `.Busy` and keeps the source and `user` borrowed; call it again after the call returned. An
// empty owner is `.None`. After `.None` no call follows. The host stops its signalling threads,
// or takes the waker away from them, before it releases.
waker_release :: proc(k: ^Waker) -> Waker_Error {
	ops := waker_ops()
	if !ops.main_thread() {return .Not_Main_Thread}
	if k == nil || (k.self != nil && k.self != k) {return .Invalid_Owner}
	if k.self == nil {return .None}
	if k.live {
		k.live = false
		ops.invalidate(k.source)
	}
	if k.depth > 0 {return .Busy}
	ops.drop(k.source)
	k^ = {}
	return .None
}

@(private = "file")
waker_deliver :: proc(k: ^Waker) -> bool {
	// A call on the stack is not nested: the word stays pending for the one that is running.
	if !k.live || k.depth > 0 {return false}
	if intrinsics.atomic_exchange(&k.pending, 0) == 0 {return false}
	NS.scoped_autoreleasepool()
	k.depth += 1
	k.call(k, k.user)
	k.depth -= 1
	// The source may have performed, to no effect, while the call ran a nested loop.
	if k.live && intrinsics.atomic_load(&k.pending) != 0 {
		ops := waker_ops()
		ops.signal(k.source)
		ops.wake()
	}
	return true
}

// lifetime: `info` is the owner that created the source; see `create` above.
@(private)
waker_perform :: proc "c" (info: rawptr) {
	context = runtime.default_context()
	k := (^Waker)(info)
	if k == nil || k.self != k {
		return
	}
	waker_deliver(k)
}
