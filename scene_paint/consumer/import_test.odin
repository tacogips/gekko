#+build darwin
#+test
package main

import "core:testing"

// A downstream package must be testable without enabling scene_paint's private hooks.
@(test)
consumer_without_hooks :: proc(t: ^testing.T) {
	testing.expect(t, exercise())
}
