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

@(test)
cluster_native_regressions :: proc(t: ^testing.T) {
	cases := []struct {family, text: string}{
		{"", "abc י\u05B8 xyz"},
		{"Helvetica", "abc יא\u0301 xyz"},
		{"Helvetica", "abc א\u0301 xyz"},
		{"Helvetica", "abc ا\u0301 xyz"},
		{"", "abc שָׁלוֹם xyz"},
		{"Helvetica", "abc مَرْحَبًا xyz"},
		{"", "אבג"}, {"", "אבג abc"}, {"", "abc אבג"},
		{"", "אב 12 גד"}, {"", "abc אב 12 גד xyz"},
		{"", "אבג   "}, {"", "אבג abc   "},
		{"", "日本語 אבג 中文"}, {"", "abc لا xyz"},
		{"", "אבג 👨‍👩‍👧‍👦 xyz"}, {"", "abc 🇯🇵 אבג 🇺🇸 xyz"},
		{"", "abc \U0001E900\U0001E944 xyz"},
	}
	for c in cases {
		line: Line
		if !testing.expectf(t, line_init(&line, c.text, c.family, 13) == .None, "init %q", c.text) {continue}
		sum: f64
		for s, i in line.stops[:len(line.stops)-1] {
			a, b, ok := cluster_edges(&line, s.byte_offset)
			testing.expectf(t, ok, "%q cluster %d", c.text, s.byte_offset)
			sum += abs(b-a)
			for offset in s.byte_offset..<line.stops[i+1].byte_offset {
				x, y, found := cluster_edges(&line, offset)
				testing.expectf(t, found && x == a && y == b, "%q byte %d", c.text, offset)
			}
			for prev in 0..<i {
				x, y, found := cluster_edges(&line, line.stops[prev].byte_offset)
				testing.expectf(t, found && min(max(a,b),max(x,y)) - max(min(a,b),min(x,y)) < 0.001, "%q overlapping clusters %d and %d", c.text, prev, i)
			}
		}
		testing.expectf(t, abs(sum-line.metrics.advance) < 0.01, "%q span sum %v advance %v", c.text, sum, line.metrics.advance)
		line_destroy(&line)
	}
	for c in ([]struct {family, text: string, offset: int}{
		{"", "abc י\u05B8 xyz", 4}, {"Helvetica", "abc יא\u0301 xyz", 6},
		{"Helvetica", "abc א\u0301 xyz", 4}, {"Helvetica", "abc ا\u0301 xyz", 4},
	}) {
		line: Line
		if !testing.expect(t, line_init(&line, c.text, c.family, 13) == .None) {continue}
		a, b, ok := cluster_edges(&line, c.offset)
		testing.expectf(t, ok && a > b, "%q expected RTL, got %v %v", c.text, a, b)
		line_destroy(&line)
	}
}

@(test)
cluster_invalid_states :: proc(t: ^testing.T) {
	_, _, ok := cluster_edges(nil, 0)
	testing.expect(t, !ok)
	line: Line
	_, _, ok = cluster_edges(&line, 0)
	testing.expect(t, !ok)
	if !testing.expect(t, line_init(&line, "", "", 13) == .None) {return}
	_, _, ok = cluster_edges(&line, 0)
	testing.expect(t, !ok)
	line_destroy(&line)
	_, _, ok = cluster_edges(&line, 0)
	testing.expect(t, !ok)
	if !testing.expect(t, line_init(&line, "abc", "", 13) == .None) {return}
	for offset in ([]int{min(int), -1, 3, max(int)}) {
		_, _, valid := cluster_edges(&line, offset)
		testing.expect(t, !valid)
	}
	line_destroy(&line)
}
