#+build darwin
package consumer_test

import "core:testing"
import "core:thread"
import si "../"

Worker_Probe :: struct {
	h: si.Handle,
	accepted: bool,
}

probe_from_worker :: proc(worker: ^thread.Thread) {
	probe := (^Worker_Probe)(worker.data)
	probe.accepted = si.test_perform_action(probe.h, 11)
}

@(test)
installed_action :: proc(t: ^testing.T) {
	if !testing.expect_value(t, si.begin_accessory(), si.Result.Ok) { return }
	a := [2]si.Row{{kind = .Action, id = 11, title = "First", enabled = true}, {kind = .Action, id = 12, title = "Disabled"}}
	b := [1]si.Row{{kind = .Action, id = 22, title = "Second", enabled = true}}
	sections := [2]si.Section{{a[:]}, {b[:]}}
	spec := si.Spec{title = "Test", sections = sections[:]}
	h, result := si.attach(spec)
	if !testing.expect_value(t, result, si.Result.Ok) { return }
	live := true
	defer if live { si.detach(h) }
	// The handle and enabled ID are live and installed while the worker runs.
	probe := Worker_Probe{h = h, accepted = true}
	worker := thread.create(probe_from_worker)
	if !testing.expect(t, worker != nil) { return }
	worker.data = &probe
	thread.start(worker)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, !probe.accepted)
	_, worker_poll := si.poll(h)
	testing.expect_value(t, worker_poll, si.Result.Empty)
	testing.expect(t, !si.test_perform_action(h, 12))
	testing.expect(t, !si.test_perform_action(h, 999))
	testing.expect(t, si.test_perform_action(h, 22))
	testing.expect(t, si.test_perform_action(h, 11))
	e, r := si.poll(h)
	testing.expect_value(t, r, si.Result.Ok)
	testing.expect_value(t, e, si.Event{h, 1, 22})
	e, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Ok)
	testing.expect_value(t, e, si.Event{h, 1, 11})
	_, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Empty)
	// A second installed item must not accept an ID owned only by the first.
	other_rows := [1]si.Row{{kind = .Action, id = 33, title = "Other", enabled = true}}
	other_sections := [1]si.Section{{other_rows[:]}}
	other, other_result := si.attach(si.Spec{title = "Other", sections = other_sections[:]})
	if !testing.expect_value(t, other_result, si.Result.Ok) { return }
	defer si.detach(other)
	testing.expect(t, !si.test_perform_action(other, 11))
	testing.expect(t, !si.test_perform_action(h, 33))
	_, r = si.poll(other)
	testing.expect_value(t, r, si.Result.Empty)
	// Fill the real action queue, reject the newest event, and retain FIFO and overflow.
	for i in 0 ..< 32 {
		id: u64 = 11
		if i % 2 != 0 { id = 22 }
		testing.expect(t, si.test_perform_action(h, id))
	}
	testing.expect(t, !si.test_perform_action(h, 22))
	testing.expect(t, !si.test_perform_action(h, 12))
	testing.expect(t, !si.test_perform_action(h, 999))
	for i in 0 ..< 32 {
		e, r = si.poll(h)
		testing.expect_value(t, r, si.Result.Ok)
		id: u64 = 11
		if i % 2 != 0 { id = 22 }
		testing.expect_value(t, e, si.Event{h, 1, id})
	}
	_, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Empty)
	overflow, overflow_result := si.take_overflow(h)
	testing.expect_value(t, overflow_result, si.Result.Ok)
	testing.expect(t, overflow)
	overflow, overflow_result = si.take_overflow(h)
	testing.expect_value(t, overflow_result, si.Result.Ok)
	testing.expect(t, !overflow)
	sections = { {b[:]}, {a[:]} }
	testing.expect_value(t, si.update(h, spec), si.Result.Ok)
	testing.expect(t, si.test_perform_action(h, 11))
	e, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Ok)
	testing.expect_value(t, e, si.Event{h, 2, 11})
	_, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Empty)
	// Removing an ID on republish must retire its installed action.
	sections = { {b[:]}, {} }
	// Publish a single nonempty section.
	spec.sections = sections[:1]
	testing.expect_value(t, si.update(h, spec), si.Result.Ok)
	testing.expect(t, !si.test_perform_action(h, 11))
	_, r = si.poll(h)
	testing.expect_value(t, r, si.Result.Empty)
	testing.expect_value(t, si.detach(h), si.Result.Ok)
	live = false
	testing.expect(t, !si.test_perform_action(h, 11))
	_, r = si.poll(h)
	testing.expect(t, r != si.Result.Ok && r != si.Result.Empty)
	replacement, rr := si.attach(spec)
	if !testing.expect_value(t, rr, si.Result.Ok) { return }
	defer si.detach(replacement)
	testing.expect_value(t, replacement.slot, h.slot)
	testing.expect(t, !si.test_perform_action(h, 22))
	_, r = si.poll(replacement)
	testing.expect_value(t, r, si.Result.Empty)
}
