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
		{
			code := 0
			run_scale(1, &code)
			testing.expectf(t, code == 1, "%v: code %d", setup_fault, code)
		}
		testing.expectf(t, metal.released_references() - before == 4, "%v: released %d", fault, metal.released_references() - before)
		testing.expectf(t, draw_calls == 0, "%v: %d draws", fault, draw_calls)
	}
	// Refused before Ready: the attempt gives its own references back and teardown drops none.
	setup_fault = .None
	metal.init_fault_arm(.Queue)
	defer metal.init_fault_arm(.Not_Run)
	before := metal.released_references()
	{
			code := 0
			run_scale(1, &code)
			testing.expectf(t, code == 1, "%v: code %d", setup_fault, code)
		}
	testing.expect_value(t, metal.released_references() - before, 0)
}

@(test)
complete_setup_releases_the_renderer_once :: proc(t: ^testing.T) {
	draw_calls = 0
	before := metal.released_references()
	code := 0
	run_scale(1, &code)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, metal.released_references() - before, 4)
	testing.expect(t, draw_calls > 0)
}
