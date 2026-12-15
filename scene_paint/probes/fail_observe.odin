#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.observe.

import paint ".."

main :: proc() {
	x := paint.observe
	_ = x
}
