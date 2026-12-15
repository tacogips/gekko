#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.first_failure.

import paint ".."

main :: proc() {
	x := paint.first_failure
	_ = x
}
