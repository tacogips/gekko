#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.State.

import paint ".."

main :: proc() {
	s: paint.State
	_ = s
}
