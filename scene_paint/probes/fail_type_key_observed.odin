#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.Key_Observed.

import paint ".."

main :: proc() {
	k: paint.Key_Observed
	_ = k
}
