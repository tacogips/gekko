package layout

// Headless layout for Gekko: measurement and placement of an ordered tree of rows, columns
// and leaves into half-open border boxes. See design.md for the accepted invariants.
//
// Ownership. The package allocates nothing and keeps no state. The caller owns and frees every
// backing array (nodes, Work, Result). Update borrows the nodes read-only, uses the Work slice
// as scratch and, only on success, copies one Result per node into the publication and sets its
// used count last. A failed update leaves the publication (length and bytes) untouched.
//
// Numbers. Inputs are finite f64 points. Every length is rounded once to a signed i64 tick of
// 1/256 point (ties toward +infinity) after validation. Fit, measurement and growth use ticks.
// Only the final absolute edges snap to device pixels of 1/scale point.
//
// Cost. Update is O(n) for the 65,535 node limit with O(1) call stack and no recursion. A
// growing line adds at most 49 binary search probes and one breakpoint probe, each scanning only
// that line. Caller storage is n * size_of(Node) + n * size_of(Work) + n * size_of(Result).
//
// Not CSS. Directional flow only: no shrinking, baseline alignment, text shaping, width
// dependent leaf callbacks, absolute positioning, scrolling or hiding.

Node_Limit :: 65535

@(private)
LIMIT_POINTS :: f64(1 << 24)
@(private)
LIMIT_TICKS :: i64(1) << 32
@(private)
PIXEL_LIMIT :: i64(1) << 24
@(private)
GRID :: i64(1) << 16
MAX_GROW :: 255

// Compile-time counters for the bounded-work evidence. Absent (no global state) by default.
LAYOUT_COUNTERS :: #config(LAYOUT_COUNTERS, false)

when LAYOUT_COUNTERS {
	Counters :: struct {
		visits:      int, // node and child visits outside growth probes
		grow_lines:  int, // lines that ran the water-filling search
		probes:      int, // probe evaluations (binary search and the single breakpoint probe)
		probe_steps: int, // child visits inside probes
	}
	@(thread_local)
	counters: Counters
}

@(private)
bump_visit :: #force_inline proc "contextless" () {
	when LAYOUT_COUNTERS {
		counters.visits += 1
	}
}

@(private)
bump_probe :: #force_inline proc "contextless" (steps: int) {
	when LAYOUT_COUNTERS {
		counters.probes += 1
		counters.probe_steps += steps
	} else {
		_ = steps
	}
}

@(private)
bump_grow_line :: #force_inline proc "contextless" () {
	when LAYOUT_COUNTERS {
		counters.grow_lines += 1
	}
}

// ---- public types ---------------------------------------------------------------------------

Kind :: enum u8 {
	Leaf,
	Row, // main axis X
	Column, // main axis Y
}

Mode :: enum u8 {
	Auto,
	Explicit,
}

Align :: enum u8 {
	Start,
	Center,
	End,
	Stretch,
}

// Primary axis of a request: X flows width first (default); Y is the transposed flow.
Axis :: enum u8 {
	X,
	Y,
}

Diag_Axis :: enum u8 {
	None,
	X,
	Y,
}

// One axis of a node. `intrinsic` is the host measured natural extent of a leaf. `explicit_size`
// is a border size used only when mode is Explicit. `max` is meaningful only with has_max, so a
// zero maximum is a real cap.
Axis_Rule :: struct {
	mode:          Mode,
	intrinsic:     f64,
	explicit_size: f64,
	min:           f64,
	max:           f64,
	has_max:       bool,
}

Insets :: struct {
	left, top, right, bottom: f64,
}

// `parent` is the index of an earlier container (-1 for the root). `grow` is the node's weight
// along its parent's main axis. `align` places the children of a container across its cross axis.
Node :: struct {
	kind:   Kind,
	parent: int,
	x, y:   Axis_Rule,
	insets: Insets,
	gap:    f64,
	wrap:   bool,
	align:  Align,
	grow:   int,
}

Viewport :: struct {
	left, top, width, height: f64,
}

Tick_Rect :: struct {
	left, top, width, height: i64,
}

// Same field order as ui.Rect. Points, exact halves or wholes.
Rect :: struct {
	left, top, width, height: f32,
}

Result :: struct {
	measured: [2]i64, // preferred width and height in ticks
	logical:  Tick_Rect, // placed border box in ticks
	snapped:  Rect, // placed border box in points on the pixel grid
	line:     int, // line index within a wrapping parent, otherwise 0
}

Request :: struct {
	nodes:    []Node,
	viewport: Viewport,
	scale:    int, // 1 or 2
	primary:  Axis,
}

Code :: enum u8 {
	None,
	Invalid_Publication,
	Invalid_Primary_Axis,
	Invalid_Scale,
	Nonfinite,
	Negative_Extent,
	Numeric_Range,
	Invalid_Viewport,
	Empty_Tree,
	Node_Limit,
	Work_Capacity,
	Output_Capacity,
	Builder_Capacity,
	Invalid_Tag,
	Invalid_Root,
	Invalid_Parent,
	Leaf_Parent,
	Reversed_Limits,
	Incompatible_Option,
	Precision_Range,
}

Field :: enum u8 {
	None,
	Publication,
	Primary,
	Scale,
	Viewport_Left,
	Viewport_Top,
	Viewport_Width,
	Viewport_Height,
	Viewport,
	Nodes,
	Work,
	Output,
	Builder,
	Kind,
	Parent,
	Mode,
	Align,
	Intrinsic,
	Explicit_Size,
	Min,
	Max,
	Inset_Left,
	Inset_Top,
	Inset_Right,
	Inset_Bottom,
	Gap,
	Grow,
	Wrap,
	Preferred,
	Logical_Start,
	Logical_End,
	Snapped_Start,
	Snapped_End,
	Snapped_Span,
}

// index is -1 for global faults, the candidate index for append and the offending node for local
// faults. required and available are filled for capacity and limit codes.
Diagnostic :: struct {
	code:      Code,
	index:     int,
	field:     Field,
	axis:      Diag_Axis,
	required:  int,
	available: int,
}

// Scratch for one node. Callers can declare `[N]layout.Work` and slice it. Contents are never
// read before being written by the same update.
Work :: struct {
	first, last, next: i32,
	count:             i32,
	line:              i32,
	pref, pos, size:   [2]i64,
	agg:               i64,
	base, cap:         i64,
	share, weight:     i64,
	cand:              Result,
}

// Caller backing for the results. `used` is zero after publication_make.
Publication :: struct {
	backing: []Result,
	used:    int,
}

publication_make :: proc(backing: []Result) -> Publication {
	return Publication{backing = backing}
}

// The published prefix. Valid until the next successful update or release of the backing.
view :: proc(p: Publication) -> []Result {
	if p.used <= 0 || p.used > len(p.backing) {
		return nil
	}
	return p.backing[:p.used]
}

@(private)
fail :: proc "contextless" (
	code: Code,
	index: int,
	field: Field,
	axis: Diag_Axis = .None,
	required: int = 0,
	available: int = 0,
) -> Diagnostic {
	return Diagnostic{code, index, field, axis, required, available}
}

@(private)
axis_tag :: proc "contextless" (a: int) -> Diag_Axis {
	return .X if a == 0 else .Y
}

// ---- builder --------------------------------------------------------------------------------

Builder :: struct {
	nodes: []Node,
	used:  int,
}

builder_make :: proc(backing: []Node) -> Builder {
	return Builder{nodes = backing}
}

builder_reset :: proc(b: ^Builder) {
	b.used = 0
}

// Appends one complete node and returns its index. Only the structural checks run here: the
// node limit, the backing capacity, the kind tag, the root and the parent. A failure consumes no
// slot and changes nothing. Everything else is validated by update.
builder_append :: proc(b: ^Builder, n: Node) -> (index: int, diag: Diagnostic) {
	i := b.used
	if i + 1 > Node_Limit {
		return i, fail(.Node_Limit, i, .Nodes, .None, i + 1, Node_Limit)
	}
	if i + 1 > len(b.nodes) {
		return i, fail(.Builder_Capacity, i, .Builder, .None, i + 1, len(b.nodes))
	}
	if u8(n.kind) > u8(Kind.Column) {
		return i, fail(.Invalid_Tag, i, .Kind)
	}
	if i == 0 {
		if n.parent != -1 {
			return i, fail(.Invalid_Root, i, .Parent)
		}
		if n.kind == .Leaf {
			return i, fail(.Invalid_Root, i, .Kind)
		}
	} else {
		if n.parent < 0 || n.parent >= i {
			return i, fail(.Invalid_Parent, i, .Parent)
		}
		if b.nodes[n.parent].kind == .Leaf {
			return i, fail(.Leaf_Parent, i, .Parent)
		}
	}
	b.nodes[i] = n
	b.used = i + 1
	return i, Diagnostic{}
}

// Borrows the used prefix. No validation.
builder_finish :: proc(b: Builder) -> []Node {
	return b.nodes[:b.used]
}

// ---- numbers --------------------------------------------------------------------------------

// Nearest tick, ties toward +infinity, for a validated |v| <= 2^24.
@(private)
ticks :: proc "contextless" (v: f64) -> i64 {
	x := v * 256.0 // exact: a power of two
	t := i64(x)
	if f64(t) > x {
		t -= 1
	}
	if x - f64(t) >= 0.5 {
		t += 1
	}
	return t
}

// Snap a signed tick edge to pixels: floor((scale * t + 128) / 256) with mathematical floor.
@(private)
snap_edge :: proc "contextless" (scale: int, t: i64) -> i64 {
	n := i64(scale) * t + 128
	q := n / 256
	if n % 256 < 0 {
		q -= 1
	}
	return q
}

@(private)
scalar_code :: proc "contextless" (v: f64, signed: bool) -> Code {
	if v - v != 0 {
		return .Nonfinite
	}
	if !signed && v < 0 {
		return .Negative_Extent
	}
	if v > LIMIT_POINTS || v < -LIMIT_POINTS {
		return .Numeric_Range
	}
	return .None
}

@(private)
Rule_T :: struct {
	intrinsic, explicit, min, max: i64,
	has_max, is_auto:              bool,
}

@(private)
rule_t :: proc "contextless" (r: Axis_Rule) -> Rule_T {
	return Rule_T {
		intrinsic = ticks(r.intrinsic),
		explicit = ticks(r.explicit_size),
		min = ticks(r.min),
		max = ticks(r.max),
		has_max = r.has_max,
		is_auto = r.mode == .Auto,
	}
}

@(private)
clamp_t :: proc "contextless" (v: i64, r: Rule_T) -> i64 {
	out := v
	if r.has_max && out > r.max {
		out = r.max
	}
	if out < r.min {
		out = r.min
	}
	return out
}

@(private)
rule_of :: proc "contextless" (n: ^Node, a: int) -> Axis_Rule {
	if a == 0 {
		return n.x
	}
	return n.y
}

@(private)
lead_trail :: proc "contextless" (n: ^Node, a: int) -> (lead, trail: i64) {
	if a == 0 {
		return ticks(n.insets.left), ticks(n.insets.right)
	}
	return ticks(n.insets.top), ticks(n.insets.bottom)
}

@(private)
main_axis :: proc "contextless" (k: Kind) -> int {
	return 0 if k == .Row else 1
}

// ---- update ---------------------------------------------------------------------------------

@(private)
Ctx :: struct {
	nodes: []Node,
	w:     []Work,
	p:     int, // primary axis index, 0 for X and 1 for Y
}

// Validates the request from scratch, measures and places every node in logical ticks, snaps
// the edges and publishes one Result per node. Returns a zero Diagnostic on success.
update :: proc(req: Request, work: []Work, pub: ^Publication) -> Diagnostic {
	if d := validate_request(req, work, pub); d.code != .None {
		return d
	}
	n := len(req.nodes)
	c := Ctx {
		nodes = req.nodes,
		w     = work[:n],
		p     = 0 if req.primary == .X else 1,
	}
	if d := validate_nodes(&c, req.primary); d.code != .None {
		return d
	}
	q := 1 - c.p
	vp := req.viewport
	root := &c.w[0]
	root.pos = {ticks(vp.left), ticks(vp.top)}
	root.size = {ticks(vp.width), ticks(vp.height)}

	if d := measure_axis(&c, c.p); d.code != .None {
		return d
	}
	if d := place_axis(&c, c.p); d.code != .None {
		return d
	}
	if d := measure_axis(&c, q); d.code != .None {
		return d
	}
	if d := place_axis(&c, q); d.code != .None {
		return d
	}
	if d := snap_all(&c, req.scale); d.code != .None {
		return d
	}
	// Publication cannot fail: copy in index order and set the used count last.
	for i in 0 ..< n {
		pub.backing[i] = c.w[i].cand
	}
	pub.used = n
	return Diagnostic{}
}

@(private)
validate_request :: proc(req: Request, work: []Work, pub: ^Publication) -> Diagnostic {
	if pub == nil {
		return fail(.Invalid_Publication, -1, .Publication)
	}
	if pub.used < 0 || pub.used > len(pub.backing) {
		return fail(.Invalid_Publication, -1, .Publication, .None, pub.used, len(pub.backing))
	}
	if u8(req.primary) > u8(Axis.Y) {
		return fail(.Invalid_Primary_Axis, -1, .Primary)
	}
	if req.scale != 1 && req.scale != 2 {
		return fail(.Invalid_Scale, -1, .Scale, .None, req.scale, 2)
	}
	vp := req.viewport
	vals := [4]f64{vp.left, vp.top, vp.width, vp.height}
	fields := [4]Field{.Viewport_Left, .Viewport_Top, .Viewport_Width, .Viewport_Height}
	axes := [4]Diag_Axis{.X, .Y, .X, .Y}
	for v, k in vals {
		if code := scalar_code(v, k < 2); code != .None {
			return fail(code, -1, fields[k], axes[k])
		}
	}
	if abs(ticks(vp.left) + ticks(vp.width)) > LIMIT_TICKS {
		return fail(.Invalid_Viewport, -1, .Viewport, .X)
	}
	if abs(ticks(vp.top) + ticks(vp.height)) > LIMIT_TICKS {
		return fail(.Invalid_Viewport, -1, .Viewport, .Y)
	}
	n := len(req.nodes)
	if n == 0 {
		return fail(.Empty_Tree, -1, .Nodes)
	}
	if n > Node_Limit {
		return fail(.Node_Limit, -1, .Nodes, .None, n, Node_Limit)
	}
	if len(work) < n {
		return fail(.Work_Capacity, -1, .Work, .None, n, len(work))
	}
	if len(pub.backing) < n {
		return fail(.Output_Capacity, -1, .Output, .None, n, len(pub.backing))
	}
	return Diagnostic{}
}

@(private)
validate_rule_scalars :: proc "contextless" (i: int, r: Axis_Rule, a: int) -> Diagnostic {
	vals := [4]f64{r.intrinsic, r.explicit_size, r.min, r.max}
	fields := [4]Field{.Intrinsic, .Explicit_Size, .Min, .Max}
	for v, k in vals {
		if code := scalar_code(v, false); code != .None {
			return fail(code, i, fields[k], axis_tag(a))
		}
	}
	return Diagnostic{}
}

@(private)
validate_nodes :: proc(c: ^Ctx, primary: Axis) -> Diagnostic {
	for i in 0 ..< len(c.nodes) {
		bump_visit()
		nd := &c.nodes[i]
		c.w[i] = Work {
			first = -1,
			last  = -1,
			next  = -1,
		}
		// Step 3: tag, root and parent.
		if u8(nd.kind) > u8(Kind.Column) {
			return fail(.Invalid_Tag, i, .Kind)
		}
		if i == 0 {
			if nd.parent != -1 {
				return fail(.Invalid_Root, i, .Parent)
			}
			if nd.kind == .Leaf {
				return fail(.Invalid_Root, i, .Kind)
			}
		} else {
			if nd.parent < 0 || nd.parent >= i {
				return fail(.Invalid_Parent, i, .Parent)
			}
			if c.nodes[nd.parent].kind == .Leaf {
				return fail(.Leaf_Parent, i, .Parent)
			}
		}
		// Step 4: tags, scalars, limits, insets, gap and grow.
		if u8(nd.x.mode) > u8(Mode.Explicit) {
			return fail(.Invalid_Tag, i, .Mode, .X)
		}
		if u8(nd.y.mode) > u8(Mode.Explicit) {
			return fail(.Invalid_Tag, i, .Mode, .Y)
		}
		if u8(nd.align) > u8(Align.Stretch) {
			return fail(.Invalid_Tag, i, .Align)
		}
		if d := validate_rule_scalars(i, nd.x, 0); d.code != .None {
			return d
		}
		if d := validate_rule_scalars(i, nd.y, 1); d.code != .None {
			return d
		}
		if nd.x.has_max && nd.x.min > nd.x.max {
			return fail(.Reversed_Limits, i, .Min, .X)
		}
		if nd.y.has_max && nd.y.min > nd.y.max {
			return fail(.Reversed_Limits, i, .Min, .Y)
		}
		ins := [5]f64{nd.insets.left, nd.insets.top, nd.insets.right, nd.insets.bottom, nd.gap}
		ins_fields := [5]Field{.Inset_Left, .Inset_Top, .Inset_Right, .Inset_Bottom, .Gap}
		for v, k in ins {
			if code := scalar_code(v, false); code != .None {
				return fail(code, i, ins_fields[k])
			}
		}
		if nd.grow < 0 || nd.grow > MAX_GROW {
			return fail(.Numeric_Range, i, .Grow, .None, nd.grow, MAX_GROW)
		}
		// Step 5: option compatibility.
		for a in 0 ..< 2 {
			r := rule_of(nd, a)
			if r.mode == .Auto && r.explicit_size != 0 {
				return fail(.Incompatible_Option, i, .Explicit_Size, axis_tag(a))
			}
			if !r.has_max && r.max != 0 {
				return fail(.Incompatible_Option, i, .Max, axis_tag(a))
			}
		}
		if i == 0 {
			for a in 0 ..< 2 {
				r := rule_of(nd, a)
				if r.mode != .Auto {
					return fail(.Invalid_Root, i, .Mode, axis_tag(a))
				}
				if r.min != 0 {
					return fail(.Invalid_Root, i, .Min, axis_tag(a))
				}
				if r.has_max {
					return fail(.Invalid_Root, i, .Max, axis_tag(a))
				}
			}
			if nd.grow != 0 {
				return fail(.Invalid_Root, i, .Grow)
			}
		}
		if nd.kind == .Leaf {
			for v, k in ins {
				if v != 0 {
					return fail(.Incompatible_Option, i, ins_fields[k])
				}
			}
			if nd.wrap {
				return fail(.Incompatible_Option, i, .Wrap)
			}
			if nd.align != .Start {
				return fail(.Incompatible_Option, i, .Align)
			}
		} else {
			if nd.x.intrinsic != 0 {
				return fail(.Incompatible_Option, i, .Intrinsic, .X)
			}
			if nd.y.intrinsic != 0 {
				return fail(.Incompatible_Option, i, .Intrinsic, .Y)
			}
			primary_idx := 0 if primary == .X else 1
			if nd.wrap && main_axis(nd.kind) != primary_idx {
				return fail(.Incompatible_Option, i, .Wrap, axis_tag(main_axis(nd.kind)))
			}
		}
		if nd.grow > 0 && i > 0 {
			m := main_axis(c.nodes[nd.parent].kind)
			if rule_of(nd, m).mode != .Auto {
				return fail(.Incompatible_Option, i, .Grow, axis_tag(m))
			}
		}
		// Reconstruct the sibling links for this build.
		if i > 0 {
			pw := &c.w[nd.parent]
			if pw.last < 0 {
				pw.first = i32(i)
			} else {
				c.w[pw.last].next = i32(i)
			}
			pw.last = i32(i)
			pw.count += 1
		}
	}
	return Diagnostic{}
}

// ---- measurement ----------------------------------------------------------------------------

// Preferred sizes along axis a in reverse index order. For the secondary axis the line maxima
// stored at line heads by the primary placement pass are used.
@(private)
measure_axis :: proc(c: ^Ctx, a: int) -> Diagnostic {
	for i := len(c.nodes) - 1; i >= 0; i -= 1 {
		bump_visit()
		nd := &c.nodes[i]
		wk := &c.w[i]
		r := rule_t(rule_of(nd, a))
		if nd.kind == .Leaf {
			wk.pref[a] = clamp_t(r.explicit if !r.is_auto else r.intrinsic, r)
			continue
		}
		m := main_axis(nd.kind)
		gap := ticks(nd.gap)
		content := i64(0)
		if m == a {
			// Unbroken line, or the stacked column: sum of preferences and gaps.
			for ch := wk.first; ch >= 0; ch = c.w[ch].next {
				bump_visit()
				content += c.w[ch].pref[a]
			}
			if wk.count > 1 {
				content += gap * i64(wk.count - 1)
			}
		} else if a == c.p {
			for ch := wk.first; ch >= 0; ch = c.w[ch].next {
				bump_visit()
				content = max(content, c.w[ch].pref[a])
			}
		} else {
			// Cross axis of a row on the secondary axis: sum of line maxima.
			cur := i32(-1)
			head := i32(-1)
			lines := i64(0)
			for ch := wk.first; ch >= 0; ch = c.w[ch].next {
				bump_visit()
				cw := &c.w[ch]
				if cw.line != cur {
					cur = cw.line
					head = ch
					cw.agg = 0
					lines += 1
				}
				c.w[head].agg = max(c.w[head].agg, cw.pref[a])
			}
			cur = -1
			for ch := wk.first; ch >= 0; ch = c.w[ch].next {
				bump_visit()
				cw := &c.w[ch]
				if cw.line != cur {
					cur = cw.line
					content += cw.agg
				}
			}
			if lines > 1 {
				content += gap * (lines - 1)
			}
		}
		if r.is_auto {
			lead, trail := lead_trail(nd, a)
			total := content + lead + trail
			if total > LIMIT_TICKS {
				return fail(.Numeric_Range, i, .Preferred, axis_tag(a))
			}
			wk.pref[a] = clamp_t(total, r)
		} else {
			wk.pref[a] = clamp_t(r.explicit, r)
		}
	}
	return Diagnostic{}
}

// ---- placement ------------------------------------------------------------------------------

@(private)
check_edges :: proc "contextless" (i: int, a: int, start, size: i64) -> Diagnostic {
	if abs(start) > LIMIT_TICKS {
		return fail(.Numeric_Range, i, .Logical_Start, axis_tag(a))
	}
	if abs(start + size) > LIMIT_TICKS {
		return fail(.Numeric_Range, i, .Logical_End, axis_tag(a))
	}
	return Diagnostic{}
}

// Places the children of every container along axis a in index order.
@(private)
place_axis :: proc(c: ^Ctx, a: int) -> Diagnostic {
	for i in 0 ..< len(c.nodes) {
		bump_visit()
		nd := &c.nodes[i]
		wk := &c.w[i]
		if nd.kind == .Leaf || wk.first < 0 {
			continue
		}
		lead, trail := lead_trail(nd, a)
		inner_start := wk.pos[a] + lead
		inner := max(0, wk.size[a] - lead - trail)
		m := main_axis(nd.kind)
		d: Diagnostic
		if m == a {
			d = place_main(c, i, a, inner_start, inner, nd.wrap && a == c.p)
		} else if a == c.p {
			d = place_cross(c, i, a, inner_start, inner, false)
		} else {
			d = place_cross(c, i, a, inner_start, inner, nd.wrap)
		}
		if d.code != .None {
			return d
		}
	}
	return Diagnostic{}
}

// Lines along the main axis: fit, growth and sequential placement.
@(private)
place_main :: proc(c: ^Ctx, i: int, a: int, inner_start, inner: i64, wrap: bool) -> Diagnostic {
	nd := &c.nodes[i]
	gap := ticks(nd.gap)
	line_no := i32(0)
	j := c.w[i].first
	for j >= 0 {
		head := j
		used := i64(0)
		count := 0
		sumcap := i64(0)
		for j >= 0 {
			bump_visit()
			jw := &c.w[j]
			base := jw.pref[a]
			if wrap && count > 0 && used + gap + base > inner {
				break
			}
			if count > 0 {
				used += gap
			}
			used += base
			count += 1
			if a == c.p {
				jw.line = line_no
			}
			jw.base = base
			jw.share = 0
			jw.weight = i64(c.nodes[j].grow)
			jw.cap = 0
			if jw.weight > 0 {
				r := rule_t(rule_of(&c.nodes[j], a))
				limit := r.max if r.has_max else LIMIT_TICKS
				jw.cap = max(0, limit - base)
			}
			sumcap += jw.cap
			j = jw.next
		}
		end := j
		spend := min(max(0, inner - used), sumcap)
		if spend > 0 {
			distribute(c.w, head, end, spend, sumcap)
		}
		x := inner_start
		first := true
		for k := head; k != end; k = c.w[k].next {
			bump_visit()
			kw := &c.w[k]
			if !first {
				x += gap
			}
			first = false
			kw.pos[a] = x
			kw.size[a] = kw.base + kw.share
			if d := check_edges(int(k), a, kw.pos[a], kw.size[a]); d.code != .None {
				return d
			}
			x += kw.size[a]
		}
		line_no += 1
	}
	return Diagnostic{}
}

// Cross-axis placement. With `lines` the children sit in the packed lines of a wrapping
// container, each line as tall as its natural maximum. Otherwise the whole inner span aligns.
@(private)
place_cross :: proc(c: ^Ctx, i: int, a: int, inner_start, inner: i64, lines: bool) -> Diagnostic {
	nd := &c.nodes[i]
	gap := ticks(nd.gap)
	line_top := inner_start
	line_h := i64(0)
	cur := i32(-1)
	for ch := c.w[i].first; ch >= 0; ch = c.w[ch].next {
		bump_visit()
		cw := &c.w[ch]
		start := inner_start
		avail := inner
		if lines {
			if cw.line != cur {
				if cur >= 0 {
					line_top += line_h + gap
				}
				cur = cw.line
				line_h = cw.agg
			}
			start = line_top
			avail = line_h
		}
		r := rule_t(rule_of(&c.nodes[ch], a))
		s := cw.pref[a]
		if nd.align == .Stretch && r.is_auto {
			s = clamp_t(avail, r)
		}
		slack := max(0, avail - s)
		off := i64(0)
		#partial switch nd.align {
		case .Center:
			off = slack / 2
		case .End:
			off = slack
		}
		cw.pos[a] = start + off
		cw.size[a] = s
		if d := check_edges(int(ch), a, cw.pos[a], cw.size[a]); d.code != .None {
			return d
		}
	}
	return Diagnostic{}
}

// ---- growth by exact rational water-filling -------------------------------------------------

// True when the sum over active children of min(q * cap, p * weight) is at most q * t.
// Stops as soon as the running total exceeds q * t.
@(private)
level_fits :: proc "contextless" (w: []Work, head, end: i32, p, q, t: i64) -> bool {
	limit := q * t
	total := i64(0)
	steps := 0
	ok := true
	for k := head; k != end; k = w[k].next {
		steps += 1
		if w[k].weight <= 0 || w[k].cap <= 0 {
			continue
		}
		total += min(q * w[k].cap, p * w[k].weight)
		if total > limit {
			ok = false
			break
		}
	}
	bump_probe(steps)
	return ok
}

// Distributes `spend` (0 < spend <= sumcap, the total capacity) over the growing children of
// the line [head, end) so that shares follow the water level t with sum min(cap, t * weight)
// equal to spend, then rounds by prefix differences in source order. Stores w[k].share.
@(private)
distribute :: proc "contextless" (w: []Work, head, end: i32, spend, sumcap: i64) {
	bump_grow_line()
	if spend == sumcap {
		for k := head; k != end; k = w[k].next {
			w[k].share = w[k].cap if w[k].weight > 0 else 0
		}
		return
	}
	// Greatest u in [0, GRID * spend] with S(u / GRID) <= spend.
	lo := i64(0)
	hi := GRID * spend
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		if level_fits(w, head, end, mid, GRID, spend) {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	lim_p, lim_q := lo, GRID
	if lo != GRID * spend {
		// At most one distinct breakpoint lies strictly inside (u / GRID, (u + 1) / GRID).
		for k := head; k != end; k = w[k].next {
			wk := &w[k]
			if wk.weight <= 0 || wk.cap <= 0 {
				continue
			}
			if lo * wk.weight < wk.cap * GRID && wk.cap * GRID < (lo + 1) * wk.weight {
				if level_fits(w, head, end, wk.cap, wk.weight, spend) {
					lim_p, lim_q = wk.cap, wk.weight
				}
				break
			}
		}
	}
	// Saturated children take their capacity. The rest share the residual at level R / W.
	residual := spend
	rest_weight := i64(0)
	for k := head; k != end; k = w[k].next {
		wk := &w[k]
		wk.share = 0
		if wk.weight <= 0 || wk.cap <= 0 {
			continue
		}
		if wk.cap * lim_q <= lim_p * wk.weight {
			wk.share = wk.cap
			residual -= wk.cap
		} else {
			rest_weight += wk.weight
		}
	}
	if rest_weight <= 0 {
		return
	}
	before := i64(0)
	for k := head; k != end; k = w[k].next {
		wk := &w[k]
		if wk.weight <= 0 || wk.cap <= 0 || wk.cap * lim_q <= lim_p * wk.weight {
			continue
		}
		after := before + wk.weight
		wk.share = residual * after / rest_weight - residual * before / rest_weight
		before = after
	}
}

// ---- snapping -------------------------------------------------------------------------------

@(private)
snap_all :: proc(c: ^Ctx, scale: int) -> Diagnostic {
	s := f32(scale)
	for i in 0 ..< len(c.nodes) {
		bump_visit()
		wk := &c.w[i]
		p0, span: [2]i64
		for a in 0 ..< 2 {
			s0 := snap_edge(scale, wk.pos[a])
			s1 := snap_edge(scale, wk.pos[a] + wk.size[a])
			sp := s1 - s0
			if abs(s0) > PIXEL_LIMIT {
				return fail(.Precision_Range, i, .Snapped_Start, axis_tag(a))
			}
			if abs(s1) > PIXEL_LIMIT {
				return fail(.Precision_Range, i, .Snapped_End, axis_tag(a))
			}
			if sp > PIXEL_LIMIT {
				return fail(.Precision_Range, i, .Snapped_Span, axis_tag(a))
			}
			p0[a] = s0
			span[a] = sp
		}
		wk.cand = Result {
			measured = wk.pref,
			logical = Tick_Rect{wk.pos[0], wk.pos[1], wk.size[0], wk.size[1]},
			snapped = Rect{f32(p0[0]) / s, f32(p0[1]) / s, f32(span[0]) / s, f32(span[1]) / s},
			line = int(wk.line),
		}
	}
	return Diagnostic{}
}
