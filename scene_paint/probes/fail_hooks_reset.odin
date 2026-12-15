#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.hooks_reset.

import paint ".."

main :: proc() {
	x := paint.hooks_reset
	_ = x
}
