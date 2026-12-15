#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.Slot.

import paint ".."

main :: proc() {
	s: paint.Slot
	_ = s
}
