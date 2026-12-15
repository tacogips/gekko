#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.SCENE_PAINT_TEST_HOOKS.

import paint ".."

main :: proc() {
	x := paint.SCENE_PAINT_TEST_HOOKS
	_ = x
}
