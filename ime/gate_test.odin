#+build darwin
#+test
package gekko_ime

import "base:intrinsics"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private)
Gate_Log :: struct {
	events: [5]int,
	n: int,
	view: rawptr, // lifetime: owned by the enclosing test.
	session: ^Session, // lifetime: the enclosing test's stack storage.
}

@(private)
gate_log :: proc(p: rawptr, step: int) {
	r := (^Gate_Log)(p)
	if r.n < len(r.events) do r.events[r.n] = step
	r.n += 1
}

@(private)
exercise_gate :: proc(t: ^testing.T, gated: bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	defer pool->drain()
	s: Session
	r := Gate_Log{session = &s}
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"),
		"GekkoIMEGateTestOn" if gated else "GekkoIMEGateTestOff", 0)
	assert(cls != nil)
	assert((install_gated(cls) if gated else install_routed(cls)) == .None)
	ObjC.objc_registerClassPair(cls)
	v := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
	assert(v != nil)
	defer v->release()
	r.view = rawptr(v)
	g := Gate{
		user = &r, // lifetime: the test keeps both r and g until it clears the gate.
		enter = proc(p: rawptr) {gate_log(p, 1)},
		permit = proc(p: rawptr, k: Message_Kind) -> bool {gate_log(p, 2); return k == .Insert},
		leave = proc(p: rawptr) {
			r := (^Gate_Log)(p)
			assert(!r.session.inited)
			gate_log(p, 5)
		},
	}
	testing.expect_value(t, view_set_gate(r.view, &g), gated)
	assert(session_init(&s, "", 0, 0, {}, &r) == .None)
	assert(session_set_route(&s, {
		deliver = proc(p: rawptr, m: Message) -> Delivery {gate_log(p, 3); return .Handled},
		settled = proc(p: rawptr) {
			r := (^Gate_Log)(p)
			gate_log(p, 4)
			assert(detach(r.view) == .None)
			assert(session_destroy(r.session) == .None)
		},
	}) == .None)
	assert(attach(r.view, &s) == .None)
	testing.expect(t, !view_set_gate(r.view, nil))
	intrinsics.objc_send(nil, v, "insertText:replacementRange:", NS.AT("x"), NS._NSRange{NS.UInteger(NOT_FOUND), 0})
	testing.expect(t, !s.inited && bound_session(r.view) == nil)
	if gated do testing.expect(t, r.n == 5 && r.events == [5]int{1,2,3,4,5})
	else do testing.expect(t, r.n == 2 && r.events == [5]int{3,4,0,0,0})
	testing.expect_value(t, view_set_gate(r.view, nil), gated)
}

@(test)
gate_is_inert_when_absent :: proc(t: ^testing.T) {exercise_gate(t, false)}

@(test)
gate_order :: proc(t: ^testing.T) {exercise_gate(t, true)}
