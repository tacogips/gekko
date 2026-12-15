#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.Mode_Observed.

import paint ".."

main :: proc() {
	m: paint.Mode_Observed
	_ = m
}
