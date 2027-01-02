#+build darwin
package main

import window "../../../window"

Scripted_Key_Check :: struct {
	base: Session,
	calls: int,
}

scripted_key_hook :: proc(w: ^window.Window, user: rawptr, key: window.Key) -> bool {
	// lifetime: scenario_scripted_key owns the fixture until window.run returns.
	check := (^Scripted_Key_Check)(user)
	check.calls += 1
	expect(key.kind == .Down && key.key_code == 0, "scripted key-down")
	expect(key.is_repeat, "scripted key repeat")
	expect(key.event != nil && window.synthetic_event(w) == key.event, "scoped scripted event identity")
	return true
}

scripted_key_service :: proc(w: ^window.Window, user: rawptr) {
	// lifetime: scenario_scripted_key owns the fixture until window.run returns.
	check := (^Scripted_Key_Check)(user)
	inert(&check.base, "before scripted keys")

	sent, handled := window.send_synthetic_key_equivalent(w, 0, "a", repeat = true)
	expect(sent && !handled, "no installed key equivalent")
	expect(check.calls == 0, "key equivalent without fall-through ran %d hooks", check.calls)
	expect(window.synthetic_event(w) == nil, "key equivalent left a scripted event")

	sent, handled = window.send_synthetic_key_equivalent(w, 0, "a", repeat = true, fall_through = true)
	expect(sent && !handled, "fall-through preserves the key-equivalent result")
	expect(check.calls == 1, "key equivalent with fall-through ran %d hooks", check.calls)
	expect(window.synthetic_event(w) == nil, "fall-through left a scripted event")
	inert(&check.base, "after scripted keys")
	window.request_close(w)
}

scenario_scripted_key :: proc() {
	check := Scripted_Key_Check{base = {plan = {label = "scripted key", frames = 1, colors = {GREEN, GREEN}}}}
	h := hooks()
	h.key = scripted_key_hook
	h.unattended_service = scripted_key_service
	res := window.run(config("scripted key"), h, &check)
	expect(res.failure == .None && res.reason == .Requested, "scripted key session: %v/%v", res.failure, res.reason)
	expect(check.calls == 1, "scripted key session ran %d hooks", check.calls)
	inert(nil, "after scripted key return")
}
