#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.Observation.

import paint ".."

main :: proc() {
	s: paint.Observation
	_ = s
}
