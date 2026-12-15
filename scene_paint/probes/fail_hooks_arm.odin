#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.hooks_arm.

import paint ".."

main :: proc() {
	x := paint.hooks_arm
	_ = x
}
