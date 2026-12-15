#+build darwin
package main

// Compile probe: must NOT compile without hooks. Only reference: paint.Site.

import paint ".."

main :: proc() {
	s: paint.Site
	_ = s
}
