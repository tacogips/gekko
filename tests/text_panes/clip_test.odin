#+test
package text_panes_test

import "core:testing"
import ime "../../ime"
import panes "../../text_panes"

inside :: proc(r: ime.Rect, x, y: int) -> bool {
	return f64(x) >= r.x && f64(x) < r.x+r.w && f64(y) >= r.y && f64(y) < r.y+r.h
}

brute :: proc(r: ime.Rect, parts: []ime.Rect) -> ime.Rect {
	area := 0
	best: ime.Rect
	for p in parts {
		count := 0
		min_x, min_y, max_x, max_y := 6, 6, -1, -1
		for y in 0..<6 {
			for x in 0..<6 {
				if inside(r, x, y) && inside(p, x, y) {
					count += 1
					min_x, min_y = min(min_x, x), min(min_y, y)
					max_x, max_y = max(max_x, x), max(max_y, y)
				}
			}
		}
		if count > area {
			area = count
			best = {f64(min_x), f64(min_y), f64(max_x-min_x+1), f64(max_y-min_y+1)}
		}
	}
	if area > 0 do return best

	// Determine the distance between rectangles by enumerating their vertices
	// and all integral points on each boundary.
	part := parts[0]
	distance := max(int)
	for p in parts {
		d := max(int)
		for x in int(p.x)..=int(p.x+p.w) {
			for y in int(p.y)..=int(p.y+p.h) {
				for ox in int(r.x)..=int(r.x+r.w) {
					for oy in int(r.y)..=int(r.y+r.h) {
						dx, dy := ox-x, oy-y
						d = min(d, dx*dx+dy*dy)
					}
				}
			}
		}
		if d < distance do distance, part = d, p
	}
	w, h := max(1, min(r.w, part.w)), min(r.h, part.h)
	best_move := max(int)
	for x in int(part.x)..=int(part.x+part.w-w) {
		for y in int(part.y)..=int(part.y+part.h-h) {
			dx, dy := int(r.x)-x, int(r.y)-y
			d := dx*dx+dy*dy
			if d < best_move {
				best_move = d
				best = {f64(x), f64(y), w, h}
			}
		}
	}
	return best
}

@(test)
clip_matches_brute_force :: proc(t: ^testing.T) {
	rects: [441]ime.Rect
	count := 0
	for y in 0..<6 {
		for x in 0..<6 {
			for w in 1..=6-x {
				for h in 1..=6-y {
					rects[count] = {f64(x), f64(y), f64(w), f64(h)}
					count += 1
				}
			}
		}
	}
	for r, i in rects {
		for p, j in rects {
			single := [1]ime.Rect{p}
			got, ok := panes.clip_rect(r, single[:])
			want := brute(r, single[:])
			if !ok || got != want {
				testing.expectf(t, false, "single %v in %v: %v != %v", r, single, got, want)
				return
			}
			// Cycle a second part through the entire domain, in both index orders.
			pair := [2]ime.Rect{p, rects[(i+j*37)%len(rects)]}
			got, ok = panes.clip_rect(r, pair[:])
			want = brute(r, pair[:])
			if !ok || got != want {
				testing.expectf(t, false, "pair %v in %v: %v != %v", r, pair, got, want)
				return
			}
		}
	}
	_, ok := panes.clip_rect({}, nil)
	testing.expect(t, !ok)
}
