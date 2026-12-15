#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.layout_for.

import paint ".."

main :: proc() {
	x := paint.layout_for
	_ = x
}
