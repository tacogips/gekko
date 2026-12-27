#+build darwin
#+test
package main

// Partial setup of the offscreen fixture. A renderer that reached Ready is torn down exactly once,
// releasing its four references, and nothing is drawn; a renderer that never did releases none.

import "core:testing"
import metal "../../metal"

@(test)
partial_setup_releases_the_renderer_once :: proc(t: ^testing.T) {
	defer setup_fault = .None
	for fault in ([2]Setup_Fault{.Descriptor, .Target}) {
		setup_fault = fault
		draw_calls = 0
		before := metal.released_references()
		testing.expectf(t, !run_scale(1, 1, 0, {"Changing"}), "%v: setup succeeded", setup_fault)
		testing.expectf(t, metal.released_references() - before == 4, "%v: released %d", fault, metal.released_references() - before)
		testing.expectf(t, draw_calls == 0, "%v: %d draws", fault, draw_calls)
	}
	// Refused before Ready: the attempt gives its own references back and teardown drops none.
	setup_fault = .None
	metal.init_fault_arm(.Queue)
	defer metal.init_fault_arm(.Not_Run)
	before := metal.released_references()
	testing.expectf(t, !run_scale(1, 1, 0, {"Changing"}), "%v: setup succeeded", setup_fault)
	testing.expect_value(t, metal.released_references() - before, 0)
}

@(test)
complete_setup_releases_the_renderer_once :: proc(t: ^testing.T) {
	draw_calls = 0
	before := metal.released_references()
	testing.expect(t, run_scale(1, 1, 0, {"Changing"}))
	// The fixture renderer and the capture painter's own renderer, four references each.
	testing.expect_value(t, metal.released_references() - before, 8)
	testing.expect(t, draw_calls > 0)
}

@(test)
each_fixture_keeps_its_own_device_identity :: proc(t: ^testing.T) {
	a, b: Fixture
	record_device(&a, "synthetic A", false)
	record_device(&b, "synthetic B", true)
	name, unified := device_identity(&a)
	testing.expect_value(t, name, "synthetic A")
	testing.expect(t, !unified, "A reports B's memory architecture")
	name, unified = device_identity(&b)
	testing.expect_value(t, name, "synthetic B")
	testing.expect(t, unified)
}
