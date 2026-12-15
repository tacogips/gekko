#+build darwin
package main

// Compile probe: must NOT compile. Only non-public reference: paint.plan_storage.

import paint ".."

main :: proc() {
	x := paint.plan_storage
	_ = x
}
