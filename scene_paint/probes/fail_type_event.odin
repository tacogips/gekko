#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.Event.

import paint ".."

main :: proc() {
	s: paint.Event
	_ = s
}
