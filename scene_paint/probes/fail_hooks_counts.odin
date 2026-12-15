#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.hooks_counts.

import paint ".."

main :: proc() {
	x := paint.hooks_counts
	_ = x
}
