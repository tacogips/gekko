#+build darwin
#+test
package gekko_text

import "core:testing"
import "core:fmt"

@(test)
cluster_run_ownership :: proc(t: ^testing.T) {
	for word in ([]string{"א", "אב", "אבג", "אבגד"}) {
		line: Line
		if !testing.expect(t, line_init(&line, fmt.tprintf("abc %s xyz",word), "Menlo", 13) == .None) {return}
		defer line_destroy(&line)
		_, before, ok := cluster_edges(&line, 3)
		after, _, ok2 := cluster_edges(&line, 4+len(word))
		testing.expect(t, ok && ok2 && before < after)
		prev := after
		for _, offset in word {
			a, b, found := cluster_edges(&line, 4+offset)
			testing.expectf(t, found && a == prev && a > b, "%s at %d expected %v, got %v %v", word, offset, prev, a, b)
			prev = b
		}
		testing.expect_value(t, prev, before)
	}
}

@(test)
cluster_composed_edges :: proc(t: ^testing.T) {
	line: Line
	if !testing.expect(t, line_init(&line, "e\u0301W", "Menlo", 13) == .None) {return}
	defer line_destroy(&line)
	next, _ := caret_at(&line, 3)
	for b in 0..<3 {
		x, y, ok := cluster_edges(&line, b)
		testing.expect(t, ok && x == 0 && y == next.x && y > 0)
	}
	for b in ([]int{-1,4,5}) {
		_, _, ok := cluster_edges(&line, b)
		testing.expect(t, !ok)
	}
}
