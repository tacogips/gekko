#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.hooks_armed.

import paint ".."

main :: proc() {
	x := paint.hooks_armed
	_ = x
}
