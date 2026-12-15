#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.observe_key.

import paint ".."

main :: proc() {
	x := paint.observe_key
	_ = x
}
