#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.Key.

import paint ".."

main :: proc() {
	s: paint.Key
	_ = s
}
