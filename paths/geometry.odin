package gekko_paths

// CPU preparation of path geometry: validation, curve flattening, dashing, stroke piece
// construction, directed edge generation and 8 pixel band indexing. Nothing here touches
// Metal, so every rule can be unit tested. The result (`Geometry`) is compact: one
// 16-byte directed edge per nonhorizontal segment plus two u32 arrays.
//
// All temporary storage is allocated from the caller's allocator and counted against
// `Limits.scratch_bytes` including growth copies. Every failure frees everything.

import "base:runtime"
import "core:math"

// ---------------------------------------------------------------------------------
// Scratch accounting
// ---------------------------------------------------------------------------------

Scratch :: struct {
	allocator: runtime.Allocator,
	limit:     int,
	live:      int, // bytes currently held (capacities)
	peak:      int, // largest live total, including growth copies
}

@(private)
scratch_push :: proc(s: ^Scratch, a: ^[dynamic]$T, v: T) -> Error {
	if len(a^) == cap(a^) {
		new_cap := max(16, cap(a^) * 2)
		new_bytes := new_cap * size_of(T)
		if s.live + new_bytes > s.limit {
			return .Limit
		}
		old_bytes := cap(a^) * size_of(T)
		if s.live + new_bytes > s.peak {
			s.peak = s.live + new_bytes
		}
		if err := reserve(a, new_cap); err != nil {
			return .Allocation
		}
		s.live += new_bytes - old_bytes
	}
	append(a, v)
	return .None
}

@(private)
scratch_free :: proc(s: ^Scratch, a: ^[dynamic]$T) {
	s.live -= cap(a^) * size_of(T)
	delete(a^)
	a^ = nil
}

@(private)
scratch_make_slice :: proc(s: ^Scratch, n: int, $T: typeid) -> (out: []T, e: Error) {
	if n < 0 {return nil, .Limit}
	if n == 0 {return nil, .None}
	bytes := n * size_of(T)
	if bytes / size_of(T) != n || s.live + bytes > s.limit {
		return nil, .Limit
	}
	m, err := make([]T, n, s.allocator)
	if err != nil {
		return nil, .Allocation
	}
	s.live += bytes
	if s.live > s.peak {s.peak = s.live}
	return m, .None
}

// ---------------------------------------------------------------------------------
// Builder state
// ---------------------------------------------------------------------------------

Vertex :: struct {
	p:      Point,
	smooth: bool, // interior subdivision point of a flattened curve
}

Contour :: struct {
	start, count: int,
	closed:       bool,
}

Prep :: struct {
	limits:      Limits,
	s:           Scratch,
	scale:       Point, // physical pixels per logical point
	maxscale:    f64,
	height:      int, // target rows
	// Stroke parameters
	dashed:      bool,
	radius:      f64, // logical half width, zero for fills
	cap:         Cap_Style,
	join:        Join_Style,
	miter_limit: f64,
	// Stage buffers
	verts:       [dynamic]Vertex,
	contours:    [dynamic]Contour,
	dverts:      [dynamic]Vertex,
	dcontours:   [dynamic]Contour,
	poly:        [dynamic]Point,
	poly32:      [dynamic][2]f32,
	edges:       [dynamic][4]f32,
	// Counters
	nodes:       int,
	transitions: int,
	generated:   int,
	// Bounds of kept edges
	bmin, bmax:  [2]f32,
	have_bounds: bool,
}

Build_Stats :: struct {
	nodes:        int,
	transitions:  int,
	generated:    int, // directed edges before horizontal removal
	edges:        int,
	refs:         int,
	scratch_peak: int,
	bytes:        int, // final buffer payload
}

// Owned result of CPU preparation. Free with `geometry_destroy`, which uses the building
// allocator. Move it, never copy it.
Geometry :: struct {
	edges:      [][4]f32, // the filled prefix of `owned_edges`
	owned_edges: [dynamic][4]f32, // holds the capacity and allocator of `edges`
	allocator:  runtime.Allocator, // of `offsets` and `indices`
	offsets:    []u32, // band_count + 1
	indices:    []u32,
	box:        [4]int, // left, top, right, bottom outer pixel box inside the target
	rule:       Fill_Rule,
	band_count: int,
	stats:      Build_Stats,
}

// `allocator` is compatibility-only and ignored: the blocks go back to the allocators `g` carries.
geometry_destroy :: proc(g: ^Geometry, allocator := context.allocator) {
	if g == nil {return}
	delete(g.owned_edges)
	delete(g.offsets, g.allocator)
	delete(g.indices, g.allocator)
	g^ = {}
}

// ---------------------------------------------------------------------------------
// Small vector helpers
// ---------------------------------------------------------------------------------

@(private)
hyp :: proc(x, y: f64) -> f64 {
	ax, ay := abs(x), abs(y)
	m := max(ax, ay)
	if m == 0 {return 0}
	if m < 1e150 && m > 1e-150 {return math.sqrt(x * x + y * y)}
	return m * math.sqrt((ax / m) * (ax / m) + (ay / m) * (ay / m))
}

// Unit direction a -> b. ok=false for a zero or nonfinite vector; never divides by zero.
@(private)
unit_dir :: proc(a, b: Point) -> (d: Point, ok: bool) {
	dx, dy := b.x - a.x, b.y - a.y
	l := hyp(dx, dy)
	if !(l > 0) || !finite(l) {return {}, false}
	return {dx / l, dy / l}, true
}

@(private)
left_of :: proc(d: Point) -> Point {
	return {-d.y, d.x}
}

@(private)
rotate :: proc(v: Point, a: f64) -> Point {
	s, c := math.sincos(a)
	return {v.x * c - v.y * s, v.x * s + v.y * c}
}

// ---------------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------------

// Validates the target, style and the whole command slice (including invisible
// geometry) before anything is allocated. Returns the physical scale.
validate_input :: proc(
	target: Target,
	cmds: []Command,
	style: Style,
	lim: Limits,
) -> (
	scale: Point,
	e: Error,
) {
	for axis in 0 ..< 2 {
		px := target.pixels[axis]
		if px < 1 || px > lim.target_axis {return {}, .Unsupported_Target}
		l := target.logical[axis]
		if !finite(l) || !(l > 0) {return {}, .Unsupported_Target}
		sc := f64(px) / l
		if !finite(sc) || sc < MIN_SCALE || sc > MAX_SCALE {return {}, .Unsupported_Target}
		scale[axis] = sc
	}
	if len(cmds) > lim.commands {return {}, .Limit}

	switch s in style {
	case Fill_Style:
		if u8(s.rule) > u8(Fill_Rule.Nonzero) {return {}, .Bad_Input}
	case Stroke_Style:
		if !finite(s.width) || s.width < 0 {return {}, .Bad_Input}
		if !finite(s.miter_limit) || s.miter_limit < 1 {return {}, .Bad_Input}
		if !finite(s.phase) {return {}, .Bad_Input}
		if u8(s.cap) > u8(Cap_Style.Round) || u8(s.join) > u8(Join_Style.Round) {return {}, .Bad_Input}
		if len(s.dash) > lim.dash_entries {return {}, .Limit}
		sum := 0.0
		for d in s.dash {
			if !finite(d) || !(d > 0) {return {}, .Bad_Input}
			sum += d
		}
		if !finite(sum * 2) {return {}, .Bad_Input}
	case:
		return {}, .Bad_Input
	}

	have_move := false
	for c in cmds {
		if u8(c.verb) > u8(Verb.Close) {return {}, .Bad_Input}
		used: int
		switch c.verb {
		case .Move:
			used = 1
			have_move = true
		case .Line:
			used = 1
		case .Quadratic:
			used = 2
		case .Cubic:
			used = 3
		case .Close:
			used = 0
		}
		if c.verb != .Move && !have_move {return {}, .Bad_Input}
		for i in 0 ..< used {
			p := c.p[i]
			if !finite(p.x) || !finite(p.y) {return {}, .Bad_Input}
			if abs(p.x * scale.x) > lim.coord_abs || abs(p.y * scale.y) > lim.coord_abs {
				return {}, .Limit
			}
		}
	}
	return scale, .None
}

// ---------------------------------------------------------------------------------
// Contours and curve flattening
// ---------------------------------------------------------------------------------

@(private)
phys_dist :: proc(c: ^Prep, a, b: Point) -> f64 {
	return hyp((b.x - a.x) * c.scale.x, (b.y - a.y) * c.scale.y)
}

@(private)
begin_contour :: proc(c: ^Prep, p: Point) -> Error {
	if e := scratch_push(&c.s, &c.contours, Contour{start = len(c.verts), count = 1}); e != .None {return e}
	return scratch_push(&c.s, &c.verts, Vertex{p = p})
}

// Appends to the current contour, dropping duplicates of the previous vertex.
@(private)
add_vertex :: proc(c: ^Prep, p: Point, smooth: bool) -> Error {
	last := c.verts[len(c.verts) - 1]
	if phys_dist(c, last.p, p) < MIN_EDGE_PIXELS {
		// A real corner absorbed into a nearby subdivision vertex must not stay smooth.
		if !smooth {c.verts[len(c.verts) - 1].smooth = false}
		return .None
	}
	if e := scratch_push(&c.s, &c.verts, Vertex{p = p, smooth = smooth}); e != .None {return e}
	c.contours[len(c.contours) - 1].count += 1
	return .None
}

Bez :: struct {
	p:     [4]Point,
	n:     int, // 3 quadratic, 4 cubic
	depth: int,
}

@(private)
mid :: proc(a, b: Point) -> Point {
	return {(a.x + b.x) * 0.5, (a.y + b.y) * 0.5}
}

@(private)
bez_split :: proc(b: Bez) -> (l, r: Bez) {
	l.n, r.n = b.n, b.n
	l.depth, r.depth = b.depth + 1, b.depth + 1
	if b.n == 3 {
		a := mid(b.p[0], b.p[1])
		bb := mid(b.p[1], b.p[2])
		m := mid(a, bb)
		l.p = {b.p[0], a, m, {}}
		r.p = {m, bb, b.p[2], {}}
	} else {
		ab := mid(b.p[0], b.p[1])
		bc := mid(b.p[1], b.p[2])
		cd := mid(b.p[2], b.p[3])
		abc := mid(ab, bc)
		bcd := mid(bc, cd)
		m := mid(abc, bcd)
		l.p = {b.p[0], ab, abc, m}
		r.p = {m, bcd, cd, b.p[3]}
	}
	return
}

// Flat enough in physical pixels: control distance to the finite chord, control polygon
// excess over the chord and (for strokes) tangent variation across nonzero legs.
@(private)
bez_flat :: proc(c: ^Prep, b: ^Bez) -> bool {
	q: [4]Point
	for i in 0 ..< b.n {
		q[i] = {b.p[i].x * c.scale.x, b.p[i].y * c.scale.y}
	}
	chord := q[b.n - 1] - q[0]
	clen := hyp(chord.x, chord.y)
	poly_len := 0.0
	for i in 0 ..< b.n - 1 {
		d := q[i + 1] - q[i]
		poly_len += hyp(d.x, d.y)
	}
	if poly_len <= FLAT_TOLERANCE {return true}
	for i in 1 ..< b.n - 1 {
		d := q[i] - q[0]
		dist: f64
		if clen > 0 {
			dist = abs(chord.x * d.y - chord.y * d.x) / clen
		} else {
			dist = hyp(d.x, d.y)
		}
		if dist > FLAT_TOLERANCE {return false}
	}
	if poly_len - clen > FLAT_TOLERANCE {return false}
	if c.radius > 0 {
		cd, cok := unit_dir(b.p[0], b.p[b.n - 1])
		if !cok {return false}
		worst := 0.0
		for i in 0 ..< b.n - 1 {
			ld, lok := unit_dir(b.p[i], b.p[i + 1])
			if !lok {continue} // zero control legs carry no direction
			worst = max(worst, hyp(ld.x - cd.x, ld.y - cd.y))
		}
		// Dash cuts expose the chord tangent at each cap. Reserve half the
		// pixel-error budget for accumulated arc length error.
		tolerance := FLAT_TOLERANCE * 0.5 if c.dashed else FLAT_TOLERANCE
		if c.radius * c.maxscale * worst > tolerance {return false}
	}
	return true
}

// Iterative midpoint de Casteljau, left before right, bounded depth stack. Leaf end points
// are appended; the final leaf ends exactly at the curve end point.
@(private)
flatten_curve :: proc(c: ^Prep, start: Point, cmd: Command) -> Error {
	stack: [MAX_CURVE_DEPTH + 2]Bez
	root: Bez
	if cmd.verb == .Quadratic {
		root = Bez {
			p = {start, cmd.p[0], cmd.p[1], {}},
			n = 3,
		}
	} else {
		root = Bez {
			p = {start, cmd.p[0], cmd.p[1], cmd.p[2]},
			n = 4,
		}
	}
	max_depth := min(c.limits.curve_depth, MAX_CURVE_DEPTH)
	stack[0] = root
	sp := 1
	for sp > 0 {
		sp -= 1
		b := stack[sp]
		c.nodes += 1
		if c.nodes > c.limits.curve_nodes {return .Limit}
		if bez_flat(c, &b) {
			if e := add_vertex(c, b.p[b.n - 1], sp != 0); e != .None {return e}
			continue
		}
		if b.depth >= max_depth {return .Limit}
		l, r := bez_split(b)
		stack[sp] = r
		stack[sp + 1] = l
		sp += 2
	}
	return .None
}

@(private)
build_contours :: proc(c: ^Prep, cmds: []Command) -> Error {
	cur, start: Point
	active := false
	for cmd in cmds {
		switch cmd.verb {
		case .Move:
			if e := begin_contour(c, cmd.p[0]); e != .None {return e}
			cur = cmd.p[0]
			start = cur
			active = true
		case .Line:
			if !active {
				if e := begin_contour(c, cur); e != .None {return e}
				active = true
			}
			if e := add_vertex(c, cmd.p[0], false); e != .None {return e}
			cur = cmd.p[0]
		case .Quadratic, .Cubic:
			if !active {
				if e := begin_contour(c, cur); e != .None {return e}
				active = true
			}
			if e := flatten_curve(c, cur, cmd); e != .None {return e}
			cur = cmd.p[1] if cmd.verb == .Quadratic else cmd.p[2]
		case .Close:
			if active {
				ci := len(c.contours) - 1
				c.contours[ci].closed = true
				ct := &c.contours[ci]
				if ct.count > 1 {
					first := c.verts[ct.start].p
					last := c.verts[ct.start + ct.count - 1].p
					if phys_dist(c, first, last) < MIN_EDGE_PIXELS {
						pop(&c.verts)
						ct.count -= 1
					}
				}
				active = false
			}
			cur = start
		}
	}
	return .None
}

// ---------------------------------------------------------------------------------
// Dashing
// ---------------------------------------------------------------------------------

@(private)
Dash_State :: struct {
	pat:  []f64,
	eff:  int, // effective entry count after virtual repeat
	idx:  int,
	rem:  f64,
	on:   bool,
}

@(private)
dash_entry :: proc(pat: []f64, i: int) -> f64 {
	return pat[i % len(pat)]
}

@(private)
dash_start :: proc(pat: []f64, phase: f64) -> Dash_State {
	st := Dash_State {
		pat = pat,
		eff = len(pat) * (2 if len(pat) % 2 == 1 else 1),
	}
	cycle := 0.0
	for i in 0 ..< st.eff {cycle += dash_entry(pat, i)}
	ph := math.mod(phase, cycle)
	if ph < 0 {ph += cycle}
	if !(ph < cycle) {ph = 0}
	i := 0
	for i < st.eff && ph >= dash_entry(pat, i) {
		ph -= dash_entry(pat, i)
		i += 1
	}
	if i >= st.eff {
		i = 0
		ph = 0
	}
	st.idx = i
	st.rem = dash_entry(pat, i) - ph
	st.on = i % 2 == 0
	return st
}

// Appends a vertex to the run that starts at `run_start`, dropping duplicates.
@(private)
dpush :: proc(c: ^Prep, run_start: int, v: Vertex) -> Error {
	if len(c.dverts) > run_start {
		if phys_dist(c, c.dverts[len(c.dverts) - 1].p, v.p) < MIN_EDGE_PIXELS {return .None}
	}
	return scratch_push(&c.s, &c.dverts, v)
}

@(private)
dash_one :: proc(c: ^Prep, v: []Vertex, closed: bool, init: Dash_State) -> Error {
	st := init
	n := len(v)
	nseg := n if closed else n - 1
	first_run := len(c.dcontours)
	run_start := len(c.dverts)
	run_open := false
	started_zero := false
	cut_seen := false

	if st.on {
		if e := dpush(c, run_start, v[0]); e != .None {return e}
		run_open = true
		started_zero = true
	}
	for j in 0 ..< nseg {
		a := v[j].p
		bv := v[(j + 1) % n]
		b := bv.p
		seglen := hyp(b.x - a.x, b.y - a.y)
		if !(seglen > 0) {continue}
		pos := 0.0
		for {
			left := seglen - pos
			if st.rem > left {
				st.rem -= left
				if st.on {
					if e := dpush(c, run_start, bv); e != .None {return e}
				}
				break
			}
			npos := pos + st.rem
			if !(npos > pos) {return .Limit} // stalled arithmetic
			npos = min(npos, seglen)
			pt := b if npos >= seglen else Point{a.x + (b.x - a.x) * (npos / seglen), a.y + (b.y - a.y) * (npos / seglen)}
			pos = npos
			if st.on {
				if e := dpush(c, run_start, Vertex{p = pt}); e != .None {return e}
				if closed && j == nseg - 1 && npos >= seglen {
					// ON run ends exactly at the seam: keep it open so the closing
					// block below closes a full loop or merges it with the first run.
				} else {
					cnt := len(c.dverts) - run_start
					if e := scratch_push(&c.s, &c.dcontours, Contour{start = run_start, count = cnt}); e != .None {return e}
					run_open = false
					cut_seen = true
				}
			} else {
				run_start = len(c.dverts)
				if e := dpush(c, run_start, Vertex{p = pt}); e != .None {return e}
				run_open = true
			}
			st.idx = (st.idx + 1) % st.eff
			st.rem = dash_entry(st.pat, st.idx)
			st.on = !st.on
			c.transitions += 1
			if c.transitions > c.limits.dash_transitions {return .Limit}
		}
	}
	if run_open {
		cnt := len(c.dverts) - run_start
		if closed && started_zero && !cut_seen {
			// Fully on closed loop: one closed contour, no caps. Drop the duplicated seam.
			if cnt > 1 {
				pop(&c.dverts)
				cnt -= 1
			}
			return scratch_push(&c.s, &c.dcontours, Contour{start = run_start, count = cnt, closed = true})
		}
		last_idx := len(c.dcontours)
		if e := scratch_push(&c.s, &c.dcontours, Contour{start = run_start, count = cnt}); e != .None {return e}
		if closed && started_zero && cut_seen {
			// Merge the touching first and last runs across the seam: last ++ first[1:].
			fc := c.dcontours[first_run]
			for k in 1 ..< fc.count {
				if e := scratch_push(&c.s, &c.dverts, c.dverts[fc.start + k]); e != .None {return e}
			}
			c.dcontours[last_idx].count += max(fc.count - 1, 0)
			c.dcontours[first_run].count = 0
		}
	}
	return .None
}

@(private)
dash_all :: proc(c: ^Prep, pat: []f64, phase: f64) -> Error {
	init := dash_start(pat, phase)
	for ct in c.contours {
		if ct.count < 2 {continue}
		if e := dash_one(c, c.verts[ct.start:ct.start + ct.count], ct.closed, init); e != .None {return e}
	}
	return .None
}

// ---------------------------------------------------------------------------------
// Edge emission
// ---------------------------------------------------------------------------------

@(private)
charge :: proc(c: ^Prep, k: int) -> Error {
	if k < 0 || k > c.limits.edges - c.generated {return .Limit}
	c.generated += k
	return .None
}

// Emits the directed edges of the physical polygon `pts` (implicitly closed). Each vertex
// is narrowed to f32 exactly once so shared endpoints stay identical.
@(private)
emit_edges :: proc(c: ^Prep, pts: []Point) -> Error {
	k := len(pts)
	if k < 3 {return .None}
	clear(&c.poly32)
	for p in pts {
		if !finite(p.x) || !finite(p.y) || abs(p.x) > c.limits.coord_abs || abs(p.y) > c.limits.coord_abs {
			return .Limit
		}
		if e := scratch_push(&c.s, &c.poly32, [2]f32{f32(p.x), f32(p.y)}); e != .None {return e}
	}
	h := f32(c.height)
	for i in 0 ..< k {
		j := (i + 1) % k
		a, b := c.poly32[i], c.poly32[j]
		if a.y == b.y {
			if pts[i].y != pts[j].y && abs(pts[i].y - pts[j].y) > 1.0 / 1024.0 {
				return .Limit // a required feature vanished on narrowing
			}
			continue
		}
		ymin, ymax := min(a.y, b.y), max(a.y, b.y)
		if ymax <= 0 || ymin >= h {continue}
		if e := scratch_push(&c.s, &c.edges, [4]f32{a.x, a.y, b.x, b.y}); e != .None {return e}
		lo := [2]f32{min(a.x, b.x), ymin}
		hi := [2]f32{max(a.x, b.x), ymax}
		if !c.have_bounds {
			c.bmin, c.bmax = lo, hi
			c.have_bounds = true
		} else {
			c.bmin = {min(c.bmin.x, lo.x), min(c.bmin.y, lo.y)}
			c.bmax = {max(c.bmax.x, hi.x), max(c.bmax.y, hi.y)}
		}
	}
	return .None
}

// Scales the logical polygon in c.poly to physical space, orients it consistently
// (positive signed area) and emits its edges.
@(private)
finish_poly :: proc(c: ^Prep) -> Error {
	n := len(c.poly)
	if n < 3 {return .None}
	for i in 0 ..< n {
		c.poly[i] = {c.poly[i].x * c.scale.x, c.poly[i].y * c.scale.y}
	}
	area := 0.0
	for i in 0 ..< n {
		a, b := c.poly[i], c.poly[(i + 1) % n]
		area += a.x * b.y - b.x * a.y
	}
	if !finite(area) {return .Limit}
	if area == 0 {return .None}
	if area < 0 {
		for i in 0 ..< n / 2 {
			c.poly[i], c.poly[n - 1 - i] = c.poly[n - 1 - i], c.poly[i]
		}
	}
	return emit_edges(c, c.poly[:])
}

@(private)
poly_add :: proc(c: ^Prep, p: Point) -> Error {
	return scratch_push(&c.s, &c.poly, p)
}

// ---------------------------------------------------------------------------------
// Stroke pieces
// ---------------------------------------------------------------------------------

// Steps needed so chord sagitta stays within the pixel tolerance for `angle` radians.
@(private)
arc_steps :: proc(c: ^Prep, angle: f64) -> (n: int, e: Error) {
	rp := c.radius * c.maxscale
	if !finite(rp) {return 0, .Limit}
	dmax := math.PI / 2
	if rp > FLAT_TOLERANCE {
		// asin form avoids the cancellation of acos(1 - tiny).
		dmax = min(dmax, 2 * math.asin(math.sqrt(FLAT_TOLERANCE / (2 * rp))))
	}
	steps := math.ceil(abs(angle) / dmax)
	// Bound in floating point before narrowing to int.
	// A caller may lower the edge budget. Never raise the hard ceiling:
	// the narrowing and n + 2 proof assumes a bounded, representable count.
	if !finite(steps) || steps > f64(min(c.limits.edges, DEFAULT_LIMITS.edges)) {return 0, .Limit}
	return max(int(steps), 1), .None
}

@(private)
piece_rect :: proc(c: ^Prep, a, b, l: Point) -> Error {
	clear(&c.poly)
	if charge(c, 4) != .None {return .Limit}
	poly_add(c, a + l) or_return
	poly_add(c, b + l) or_return
	poly_add(c, b - l) or_return
	poly_add(c, a - l) or_return
	return finish_poly(c)
}

// Fan around `center` from vector `from` rotated through `sweep` radians in n steps.
@(private)
piece_fan :: proc(c: ^Prep, center, from: Point, sweep: f64, include_center: bool) -> Error {
	n := arc_steps(c, sweep) or_return
	if e := charge(c, n + 2); e != .None {return e}
	clear(&c.poly)
	if include_center {poly_add(c, center) or_return}
	for k in 0 ..= n {
		v := rotate(from, sweep * f64(k) / f64(n))
		poly_add(c, center + v) or_return
	}
	return finish_poly(c)
}

@(private)
piece_disc :: proc(c: ^Prep, center: Point) -> Error {
	n := arc_steps(c, 2 * math.PI) or_return
	if e := charge(c, n + 2); e != .None {return e}
	clear(&c.poly)
	for k in 0 ..< n {
		v := rotate(Point{c.radius, 0}, 2 * math.PI * f64(k) / f64(n))
		poly_add(c, center + v) or_return
	}
	return finish_poly(c)
}

@(private)
stroke_join :: proc(c: ^Prep, p: Point, u, w: Point, smooth: bool) -> Error {
	r := c.radius
	cr := u.x * w.y - u.y * w.x
	dt := u.x * w.x + u.y * w.y
	style := c.join
	if smooth && dt >= 0 {style = .Round}
	if abs(cr) < 1e-12 {
		if dt > 0 {return .None} // straight continuation
		if style == .Round {return piece_disc(c, p)}
		return .None // flat ends already cover a reversal for bevel and miter
	}
	sgn := -1.0 if cr > 0 else 1.0
	o_in := left_of(u) * (sgn * r)
	o_out := left_of(w) * (sgn * r)
	switch style {
	case .Round:
		return piece_fan(c, p, o_in, math.atan2(cr, dt), true)
	case .Miter:
		ratio := math.sqrt(2 / (1 + dt))
		if ratio <= c.miter_limit {
			if e := charge(c, 4); e != .None {return e}
			tip := p + (o_in + o_out) * (1 / (1 + dt))
			clear(&c.poly)
			poly_add(c, p) or_return
			poly_add(c, p + o_in) or_return
			poly_add(c, tip) or_return
			poly_add(c, p + o_out) or_return
			return finish_poly(c)
		}
		fallthrough
	case .Bevel:
		if e := charge(c, 3); e != .None {return e}
		clear(&c.poly)
		poly_add(c, p) or_return
		poly_add(c, p + o_in) or_return
		poly_add(c, p + o_out) or_return
		return finish_poly(c)
	}
	return .None
}

// `d` points outward from the stroke end at `p`.
@(private)
stroke_cap :: proc(c: ^Prep, p, d: Point) -> Error {
	r := c.radius
	l := left_of(d) * r
	switch c.cap {
	case .Butt:
		return .None
	case .Square:
		if e := charge(c, 4); e != .None {return e}
		clear(&c.poly)
		poly_add(c, p + l) or_return
		poly_add(c, p + l + d * r) or_return
		poly_add(c, p - l + d * r) or_return
		poly_add(c, p - l) or_return
		return finish_poly(c)
	case .Round:
		return piece_fan(c, p, l, -math.PI, false)
	}
	return .None
}

@(private)
stroke_run :: proc(c: ^Prep, v: []Vertex, closed: bool) -> Error {
	n := len(v)
	if n < 2 {return .None}
	r := c.radius
	m := n if closed else n - 1
	for j in 0 ..< m {
		a, b := v[j].p, v[(j + 1) % n].p
		d, ok := unit_dir(a, b)
		if !ok {continue}
		piece_rect(c, a, b, left_of(d) * r) or_return
	}
	k0, k1 := 0, n
	if !closed {
		k0, k1 = 1, n - 1
	}
	for k in k0 ..< k1 {
		prev := v[(k - 1 + n) % n].p
		next := v[(k + 1) % n].p
		u, uok := unit_dir(prev, v[k].p)
		w, wok := unit_dir(v[k].p, next)
		if !uok || !wok {continue}
		stroke_join(c, v[k].p, u, w, v[k].smooth) or_return
	}
	if !closed {
		d0, ok0 := unit_dir(v[1].p, v[0].p)
		if ok0 {stroke_cap(c, v[0].p, d0) or_return}
		d1, ok1 := unit_dir(v[n - 2].p, v[n - 1].p)
		if ok1 {stroke_cap(c, v[n - 1].p, d1) or_return}
	}
	return .None
}

// ---------------------------------------------------------------------------------
// Build
// ---------------------------------------------------------------------------------

@(private)
prep_destroy :: proc(c: ^Prep) {
	scratch_free(&c.s, &c.verts)
	scratch_free(&c.s, &c.contours)
	scratch_free(&c.s, &c.dverts)
	scratch_free(&c.s, &c.dcontours)
	scratch_free(&c.s, &c.poly)
	scratch_free(&c.s, &c.poly32)
	scratch_free(&c.s, &c.edges)
}

// Pixel rows band range [b0, b1] an edge intersects, half-open in y, or ok=false.
edge_band_range :: proc(e: [4]f32, height: int) -> (b0, b1: int, ok: bool) {
	ymin, ymax := min(e[1], e[3]), max(e[1], e[3])
	if !(ymin < ymax) || ymax <= 0 || ymin >= f32(height) {return 0, 0, false}
	bands := band_count_for(height)
	lo := max(ymin, 0)
	b0 = int(math.floor(lo / BAND_HEIGHT))
	b1 = int(math.ceil(ymax / BAND_HEIGHT)) - 1
	b0 = clamp(b0, 0, bands - 1)
	b1 = clamp(b1, b0, bands - 1)
	return b0, b1, true
}

// Builds compact prepared geometry on the CPU. All inputs are validated first; on any
// error nothing is retained and all scratch is freed.
build_geometry :: proc(
	target: Target,
	cmds: []Command,
	style: Style,
	lim := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (
	geo: Geometry,
	err: Error,
) {
	scale, ve := validate_input(target, cmds, style, lim)
	if ve != .None {return {}, ve}

	c: Prep
	c.limits = lim
	c.s = Scratch {
		allocator = allocator,
		limit     = lim.scratch_bytes,
	}
	c.scale = scale
	c.maxscale = max(scale.x, scale.y)
	c.height = target.pixels.y
	c.verts = make([dynamic]Vertex, 0, 0, allocator)
	c.contours = make([dynamic]Contour, 0, 0, allocator)
	c.dverts = make([dynamic]Vertex, 0, 0, allocator)
	c.dcontours = make([dynamic]Contour, 0, 0, allocator)
	c.poly = make([dynamic]Point, 0, 0, allocator)
	c.poly32 = make([dynamic][2]f32, 0, 0, allocator)
	c.edges = make([dynamic][4]f32, 0, 0, allocator)
	defer prep_destroy(&c)

	rule := Fill_Rule.Nonzero
	// The stroke radius must be known before flattening: it drives the tangent variation
	// criterion that keeps offset curves within tolerance.
	if s, is_stroke := style.(Stroke_Style); is_stroke {
		c.radius = s.width * 0.5
		c.dashed = len(s.dash) > 0
		c.cap = s.cap
		c.join = s.join
		c.miter_limit = s.miter_limit
	}
	if e := build_contours(&c, cmds); e != .None {return {}, e}

	switch s in style {
	case Fill_Style:
		rule = s.rule
		for ct in c.contours {
			if ct.count < 3 {continue}
			clear(&c.poly)
			for i in 0 ..< ct.count {
				p := c.verts[ct.start + i].p
				if e := poly_add(&c, {p.x * scale.x, p.y * scale.y}); e != .None {return {}, e}
			}
			// Fill keeps source orientation, so emit without orientation normalization.
			if e := charge(&c, ct.count); e != .None {return {}, e}
			if e := emit_edges(&c, c.poly[:]); e != .None {return {}, e}
		}
	case Stroke_Style:
		c.cap = s.cap
		c.join = s.join
		c.miter_limit = s.miter_limit
		if c.radius > 0 {
			src_v, src_c := c.verts[:], c.contours[:]
			if len(s.dash) > 0 {
				if e := dash_all(&c, s.dash, s.phase); e != .None {return {}, e}
				src_v, src_c = c.dverts[:], c.dcontours[:]
			}
			for ct in src_c {
				if ct.count < 2 {continue}
				if e := stroke_run(&c, src_v[ct.start:ct.start + ct.count], ct.closed); e != .None {return {}, e}
			}
		}
	}

	// Outer pixel box of kept edges inside the target.
	geo.rule = rule
	geo.band_count = band_count_for(target.pixels.y)
	geo.stats.nodes = c.nodes
	geo.stats.transitions = c.transitions
	geo.stats.generated = c.generated
	if !c.have_bounds || len(c.edges) == 0 {
		geo.box = {}
		geo.stats.scratch_peak = c.s.peak
		return geo, .None
	}
	box := [4]int {
		int(math.floor(c.bmin.x)),
		int(math.floor(c.bmin.y)),
		int(math.ceil(c.bmax.x)),
		int(math.ceil(c.bmax.y)),
	}
	box[0] = clamp(box[0], 0, target.pixels.x)
	box[2] = clamp(box[2], 0, target.pixels.x)
	box[1] = clamp(box[1], 0, target.pixels.y)
	box[3] = clamp(box[3], 0, target.pixels.y)
	if box[0] >= box[2] || box[1] >= box[3] {
		geo.stats.scratch_peak = c.s.peak
		return geo, .None // everything lies outside the visible target
	}
	geo.box = box

	// Band index: count, prefix sum, scatter.
	bands := geo.band_count
	edge_count := len(c.edges)
	// Sum span lengths first (u64) so a hostile input cannot overflow the counts.
	total: u64 = 0
	for e in c.edges {
		b0, b1, vis := edge_band_range(e, target.pixels.y)
		if !vis {continue}
		total += u64(b1 - b0 + 1)
		if total > u64(lim.band_refs) {return {}, .Limit}
	}
	offsets, oe := scratch_make_slice(&c.s, bands + 1, u32)
	if oe != .None {return {}, oe}
	cursor, indices: []u32
	published := false
	defer {
		delete(cursor, allocator)
		if !published {
			delete(offsets, allocator)
			delete(indices, allocator)
		}
	}
	ce: Error
	cursor, ce = scratch_make_slice(&c.s, bands, u32)
	if ce != .None {return {}, ce}
	// Use the final allocator for outputs so ownership transfers without a copy.
	ie: Error
	indices, ie = scratch_make_slice(&c.s, int(total), u32)
	if ie != .None {return {}, ie}
	for e in c.edges {
		b0, b1, vis := edge_band_range(e, target.pixels.y)
		if !vis {continue}
		for b in b0 ..= b1 {offsets[b + 1] += 1}
	}
	for b in 0 ..< bands {
		if int(offsets[b + 1]) > lim.band_refs_each {return {}, .Limit}
		offsets[b + 1] += offsets[b]
		cursor[b] = offsets[b]
	}
	for e, i in c.edges {
		b0, b1, vis := edge_band_range(e, target.pixels.y)
		if !vis {continue}
		for b in b0 ..= b1 {
			indices[cursor[b]] = u32(i)
			cursor[b] += 1
		}
	}

	bytes := edge_count * size_of([4]f32) + len(offsets) * 4 + len(indices) * 4
	if bytes > lim.buffer_bytes {return {}, .Limit}
	if !verify_bands(offsets, indices, edge_count) {return {}, .Limit}

	published = true
	geo.allocator = allocator
	geo.owned_edges = c.edges
	c.edges = nil
	geo.edges = geo.owned_edges[:]
	geo.offsets = offsets
	geo.indices = indices
	geo.stats.edges = edge_count
	geo.stats.refs = len(indices)
	geo.stats.bytes = bytes
	geo.stats.scratch_peak = c.s.peak
	return geo, .None
}

// Band invariants: offsets start at zero, are monotone and end at the reference count;
// every slot names an edge below the edge count exactly once per band (indices are
// strictly increasing within a band).
verify_bands :: proc(offsets, indices: []u32, edge_count: int) -> bool {
	if len(offsets) == 0 || offsets[0] != 0 || int(offsets[len(offsets) - 1]) != len(indices) {
		return false
	}
	for b in 0 ..< len(offsets) - 1 {
		lo, hi := int(offsets[b]), int(offsets[b + 1])
		if lo > hi || hi > len(indices) {return false}
		for s in lo ..< hi {
			if int(indices[s]) >= edge_count {return false}
			if s > lo && indices[s] <= indices[s - 1] {return false}
		}
	}
	return true
}
