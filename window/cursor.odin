package window

Cursor :: enum u8 {
	Arrow,
	Text,
	Pointing_Hand,
	Resize_Horizontal,
	Resize_Vertical,
	Open_Hand,
	Closed_Hand,
}

// Top-left logical points. The right and bottom edges are excluded.
Cursor_Region :: struct {
	x, y, width, height: f64,
	shape: Cursor,
}

MAX_CURSOR_REGIONS :: 64

@(private)
Cursor_State :: struct {
	inside:  bool,
	x, y:    f64,
	request: Maybe(Cursor),
	regions: [MAX_CURSOR_REGIONS]Cursor_Region,
	count:   int,
	shown:   Cursor,
	native:  Cursor,
}

// Main thread, while Live. A non-nil shape takes precedence over regions.
set_cursor :: proc(w: ^Window, shape: Maybe(Cursor)) -> bool {
	if w == nil || !deliverable(w) {return false}
	if value, ok := shape.?; ok && value > .Closed_Hand {return false}
	w.cursor.request = shape
	window_cursor_sync(w)
	return true
}

// Main thread, while Live. Copies the regions after validating the whole slice.
// At a point covered by multiple regions the last match wins.
set_cursor_regions :: proc(w: ^Window, regions: []Cursor_Region) -> bool {
	if w == nil || !deliverable(w) || len(regions) > MAX_CURSOR_REGIONS {return false}
	for r in regions {
		if !finite(r.x) || !finite(r.y) || !finite(r.width) || !finite(r.height) ||
		   !finite(r.x + r.width) || !finite(r.y + r.height) ||
		   r.width <= 0 || r.height <= 0 || r.shape > .Closed_Hand {
			return false
		}
	}
	copy(w.cursor.regions[:], regions)
	w.cursor.count = len(regions)
	window_cursor_sync(w)
	return true
}

// Main-thread decision for this window, including when it has no cursor backend.
current_cursor :: proc(w: ^Window) -> Cursor {
	return w.cursor.shown if w != nil else .Arrow
}

// lifetime: s is borrowed from the caller for this decision.
@(private)
cursor_resolve :: proc(s: ^Cursor_State) -> Cursor {
	if !s.inside {return .Arrow}
	if shape, ok := s.request.?; ok {return shape}
	for i := s.count; i > 0; i -= 1 {
		r := s.regions[i - 1]
		if s.x >= r.x && s.x < r.x + r.width && s.y >= r.y && s.y < r.y + r.height {
			return r.shape
		}
	}
	return .Arrow
}

@(private)
window_cursor_track :: proc(w: ^Window, kind: Pointer_Kind, x, y: f64) {
	// lifetime: the session owns its cursor state across dispatch.
	s := &w.cursor
	s.x, s.y = x, y
	switch kind {
	case .Enter: s.inside = true
	case .Leave: s.inside = false
	case .Drag: // The drag may extend outside the view.
	case .Move, .Down, .Up:
		s.inside = !w.metrics_valid ||
		           (x >= 0 && y >= 0 && x < w.metrics.width && y < w.metrics.height)
	}
	s.shown = cursor_resolve(s)
}

@(private)
window_cursor_sync :: proc(w: ^Window, force := false) {
	if !deliverable(w) {return}
	// lifetime: the session owns its cursor state across dispatch.
	s := &w.cursor
	shape := cursor_resolve(s)
	s.shown = shape
	if w.b != nil && w.b.cursor != nil && (force || shape != s.native) {
		if w.b.cursor(w.b, w, shape) {
			s.native = shape
		}
	}
}

@(private)
window_cursor_poll :: proc(w: ^Window) {
	if !deliverable(w) || w.cursor.native == .Arrow || w.b == nil || w.b.visibility == nil {
		return
	}
	if w.b.visibility(w.b, w) == .Hidden {
		w.cursor.inside = false
		window_cursor_sync(w)
	}
}

@(private)
window_cursor_end :: proc(w: ^Window) {
	previous := w.cursor.native
	w.cursor = {}
	if previous != .Arrow && w.b != nil && w.b.cursor != nil {
		w.b.cursor(w.b, w, .Arrow)
	}
}
