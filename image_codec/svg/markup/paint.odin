package gekko_svg_markup

import "../../container"

@(private)
NO_PAINT :: -1
@(private)
OTHER_PAINT :: -2
@(private)
INHERIT_PAINT :: -3
@(private)
CONFLICTING_PAINT :: -4

// The reader has already checked every url token. Keep all candidate patterns
// when styles and presentation attributes disagree about the winning paint.
@(private)
paint_value :: proc(doc: ^Document, text: string) -> int {
	keyword := trim(text)
	if folded_equal(keyword, "inherit") || folded_equal(keyword, "unset") || folded_equal(keyword, "revert") {
		return INHERIT_PAINT
	}
	result := NO_PAINT
	for i := 0; i < len(text); i += 1 {
		if !folded_prefix(text[i:], "url") {continue}
		at := i+3
		skip_space(text, &at)
		if at == len(text) || text[at] != '(' {continue}
		at += 1
		skip_space(text, &at)
		if at < len(text) && (text[at] == '"' || text[at] == '\'') {at += 1}
		if at == len(text) || text[at] != '#' {continue}
		at += 1
		start := at
		for at < len(text) && plain_name(text[at]) {at += 1}
		id := find_id(doc, text[start:at])
		if id < 0 {continue}
		pattern := doc.nodes[doc.ids[id].node].pattern
		if pattern >= 0 {
			if result >= 0 && pattern != result {return CONFLICTING_PAINT}
			result = pattern
		} else if result == NO_PAINT {
			result = OTHER_PAINT
		}
		i = at-1
	}
	return result
}

@(private)
merge_paint :: proc(a, b: int) -> int {
	if a == CONFLICTING_PAINT || b == CONFLICTING_PAINT || (a >= 0 && b >= 0 && a != b) {
		return CONFLICTING_PAINT
	}
	if a >= 0 || b >= 0 {return max(a, b)}
	if a == OTHER_PAINT || b == OTHER_PAINT {return OTHER_PAINT}
	return b
}

@(private)
node_paint :: proc(doc: ^Document, node: Node, property: string) -> (int, container.Error) {
	attr := node_attribute(doc, node, property)
	paint := INHERIT_PAINT
	if attr.key != "" {paint = paint_value(doc, attr.value)}
	style := node_attribute(doc, node, "style").value
	for at := 0; at < len(style); {
		end := css_delimiter(style, at, ';')
		if end < 0 {end = len(style)}
		if value, present := style_property(style[at:end], property); present {
			paint = merge_paint(paint, paint_value(doc, value))
		}
		at = end+1
	}
	if paint == CONFLICTING_PAINT {return NO_PAINT, refuse(doc, .Pattern, node.first)}
	return paint, .None
}

@(private)
pattern_stylesheet :: proc(doc: ^Document, node: Node) -> container.Error {
	body := doc.source[node.tag_end:node.close]
	paint := paint_value(doc, body)
	if contains_folded(body, "transform") || paint >= 0 || paint == CONFLICTING_PAINT {
		return refuse(doc, .Stylesheet, node.first)
	}
	for at := 0; at < len(body); {
		rule, ok := style_rule(body, at)
		if !ok {break}
		for key in ([?]string{"x", "y", "width", "height", "r", "rx", "ry", "cx", "cy"}) {
			if _, present := style_property(rule.declarations, key); present {
				doc.stylesheet_geometry, doc.stylesheet_geometry_at = true, node.first
			}
		}
		if value, present := style_property(rule.declarations, "stroke"); present && paint_value(doc, value) == OTHER_PAINT {
			doc.stylesheet_stroke_at = node.first
		}
		at = rule.end
	}
	return .None
}

@(private)
Paint_State :: struct {
	linear: Linear,
	fill, stroke: int,
}

@(private)
Paint_Walk :: struct {
	doc: ^Document, // lifetime: owned by process for this traversal.
	canvas: [2]f64,
	pattern, work, elements: int,
}

@(private)
mul_within :: proc(a, b, cap: int) -> (int, bool) {
	if a == 0 || b == 0 {return 0, true}
	if a > cap/b {return 0, false}
	return a*b, true
}

@(private)
tiles_along :: proc(length, tile: f64, cap: int) -> int {
	q := length/tile
	if !(q <= f64(cap)) || q < 0 {return cap+1}
	return int(q)+2
}

@(private)
tiles_work :: proc(x, y, tw, th: f64, elements: int) -> (int, bool) {
	cap :: MAX_PATTERN_WORK
	count, ok := mul_within(tiles_along(x, tw, cap), tiles_along(y, th, cap), cap)
	if !ok {return 0, false}
	return mul_within(count, elements, cap)
}

@(private)
inverse_extent :: proc(linear: Linear, det: f64, width, height: f64) -> (f64, f64) {
	return abs(linear[3]/det)*width + abs(linear[2]/det)*height,
	       abs(linear[1]/det)*width + abs(linear[0]/det)*height
}

@(private)
axis_aligned :: proc(m: Linear) -> bool {
	epsilon := 1e-9*max(abs(m[0]), abs(m[1]), abs(m[2]), abs(m[3]))
	return (abs(m[1]) <= epsilon && abs(m[2]) <= epsilon) ||
	       (abs(m[0]) <= epsilon && abs(m[3]) <= epsilon)
}

@(private)
viewport_length :: proc(value: string) -> (f64, string, bool) {
	text := trim(value)
	at := 0
	n, ok := number_token(text, &at)
	unit := text[at:]
	switch unit {
	case "", "px": unit = "px"
	case "pt", "pc", "mm", "cm", "in", "%", "em", "ex":
	case: return 0, "", false
	}
	return n, unit, ok && n > 0
}

@(private)
root_canvas :: proc(doc: ^Document) -> [2]f64 {
	root := doc.nodes[0]
	view := node_attribute(doc, root, "viewBox")
	width, wu, wok := viewport_length(node_attribute(doc, root, "width").value)
	height, hu, hok := viewport_length(node_attribute(doc, root, "height").value)
	if view.key == "" {
		if !wok || !hok || wu != hu || wu == "%" || wu == "em" || wu == "ex" {return {}}
		// SVG user units are CSS pixels in the absence of a viewBox.
		factor: f64 = 1
		switch wu {
		case "pt": factor = 96.0/72
		case "pc": factor = 16
		case "in": factor = 96
		case "cm": factor = 96.0/2.54
		case "mm": factor = 96.0/25.4
		}
		return {width*factor, height*factor}
	}
	size, valid := view_box_size(view.value)
	if !valid {return {}}
	if wok && hok && wu == hu {
		size = {max(size.x, size.y*(width/height)), max(size.y, size.x*(height/width))}
	}
	return size
}

@(private)
paint_state :: proc(doc: ^Document, node: Node, inherited: Paint_State) -> (out: Paint_State, err: container.Error) {
	state := inherited
	transform := node_attribute(doc, node, "transform")
	style := node_attribute(doc, node, "style")
	if _, present := style_property(style.value, "transform"); present {
		return {}, refuse(doc, .Length, node.first)
	}
	if transform.key != "" {
		linear, ok := linear_parse(transform.value)
		if !ok {return {}, refuse(doc, .Length, node.first)}
		state.linear = linear_mul(state.linear, linear)
	}
	fill := node_paint(doc, node, "fill") or_return
	stroke := node_paint(doc, node, "stroke") or_return
	if fill != INHERIT_PAINT {state.fill = fill}
	if stroke != INHERIT_PAINT {state.stroke = stroke}
	return state, .None
}

@(private)
viewport_linear :: proc(doc: ^Document, node: Node, view: Viewport) -> (Linear, container.Error) {
	if !view.enabled {return IDENTITY, .None}
	box, ok := view_box_size(node_attribute(doc, node, "viewBox").value)
	width, wok := number_length(view.width.value)
	height, hok := number_length(view.height.value)
	if !ok || !wok || !hok || width < 0 || height < 0 {
		return {}, refuse(doc, .Viewport, node.first)
	}
	x, y := width/box.x, height/box.y
	aspect := trim(node_attribute(doc, node, "preserveAspectRatio").value)
	if aspect != "none" {
		scale := max(x, y) if contains_folded(aspect, "slice") else min(x, y)
		x, y = scale, scale
	}
	return {x, 0, 0, y}, .None
}

@(private)
pattern_charge :: proc(walk: ^Paint_Walk, node: Node, state: Paint_State, index: int, stroke: bool) -> (out: int, err: container.Error) {
	doc := walk.doc
	if index < 0 {return 0, .None}
	// lifetime: the document owns its fixed pattern table through the walk.
	p := &doc.patterns[index]
	if walk.pattern >= 0 && doc.patterns[walk.pattern].box {
		return 0, refuse(doc, .Pattern, node.first)
	}
	box: Box_Attributes
	own_box: bool
	if box_shape(node.kind) {box, own_box = box_attributes(doc, node, false)}
	tw, th := p.width, p.height
	if p.box {
		if stroke || node.box_pattern != index || !own_box || state.stroke != NO_PAINT {
			return 0, refuse(doc, .Pattern, node.first)
		}
		tw, th = p.width*box.width, p.height*box.height
	}
	if p.content < 0 || tw <= 0 || th <= 0 {return 0, .None}

	n := linear_mul(state.linear, p.linear)
	for entry in n do if !finite(entry) {return 0, refuse(doc, .Length, node.first)}
	aligned := axis_aligned(n) && walk.pattern < 0
	det := determinant(n)
	if !aligned && (!finite(det) || !(abs(det) >= 1e-12)) {return 0, refuse(doc, .Length, node.first)}
	measure_pattern(doc, index) or_return
	if aligned {return p.elements, .None}

	best := MAX_PATTERN_WORK+1
	if walk.canvas.x > 0 && walk.canvas.y > 0 {
		x, y := inverse_extent(n, det, walk.canvas.x, walk.canvas.y)
		if work, ok := tiles_work(x, y, tw, th, p.elements); ok {best = work}
	} else {
		return 0, refuse(doc, .Viewport, node.first)
	}
	if own_box && !stroke && !doc.stylesheet_geometry {
		x, y := inverse_extent(p.linear, determinant(p.linear), box.width, box.height)
		if p.box {x, y, tw, th = 1, 1, p.width, p.height}
		if work, ok := tiles_work(x, y, tw, th, p.elements); ok {best = min(best, work)}
	}
	if best > MAX_PATTERN_WORK {return 0, refuse(doc, .Tiles, node.first)}
	return best, .None
}

@(private)
paint_walk :: proc(walk: ^Paint_Walk, index: int, copying: bool, inherited: Paint_State, view: Viewport) -> container.Error {
	doc := walk.doc
	node := doc.nodes[index]
	if discarded(node.kind) || definition(node.kind) || node.kind == "defs" ||
	   (node.kind == "symbol" && !copying) {return .None}

	state := paint_state(doc, node, inherited) or_return
	if node.kind == "use" {
		target := use_target(doc, node)
		if target < 0 || skipped_use_target(doc.nodes[target].kind) {return .None}
		attrs := use_attrs(doc, node, false) or_return
		target_view := viewport(doc, doc.nodes[target], attrs, node.first) or_return
		return paint_walk(walk, target, true, state, target_view)
	}
	if node.kind == "svg" && index != 0 && !view.enabled {
		nested_view := viewport(doc, node, {}, node.first) or_return
		linear := viewport_linear(doc, node, nested_view) or_return
		state.linear = linear_mul(state.linear, linear)
	} else if view.enabled {
		linear := viewport_linear(doc, node, view) or_return
		state.linear = linear_mul(state.linear, linear)
	}

	if plain_shape(node.kind) || node.kind == "text" || node.kind == "tspan" {
		fill := pattern_charge(walk, node, state, state.fill, false) or_return
		stroke := pattern_charge(walk, node, state, state.stroke, true) or_return
		for charge in ([2]int{fill, stroke}) {
			total, ok := sum_within(walk.work, charge, MAX_PATTERN_WORK)
			if !ok {return refuse(doc, .Tiles, node.first)}
			walk.work = total
		}
		walk.elements += 1
	}
	if node.kind == "image" {
		walk.elements += 1
		return .None
	}
	for child := index+1; child < node.next; child = doc.nodes[child].next {
		paint_walk(walk, child, copying, state, {}) or_return
	}
	return .None
}

@(private)
measure_pattern :: proc(doc: ^Document, index: int) -> container.Error {
	// lifetime: doc owns the fixed patterns array during traversal.
	p := &doc.patterns[index]
	if p.measured {return .None}
	p.measured = true
	if p.content < 0 || (!p.box && (p.width <= 0 || p.height <= 0)) {return .None}
	walk := Paint_Walk{doc = doc, canvas = {p.width, p.height}, pattern = index}
	if p.has_view_box {walk.canvas = p.view_box}
	content := doc.nodes[p.content]
	state := Paint_State{linear = IDENTITY, fill = NO_PAINT, stroke = NO_PAINT}
	state = paint_state(doc, doc.nodes[p.node], state) or_return
	for child := p.content+1; child < content.next; child = doc.nodes[child].next {
		paint_walk(&walk, child, false, state, {}) or_return
	}
	total, ok := sum_within(max(1, walk.elements), walk.work, MAX_PATTERN_WORK)
	if !ok {return refuse(doc, .Tiles, content.first)}
	p.elements = total
	return .None
}

@(private)
check_pattern_work :: proc(doc: ^Document) -> container.Error {
	// Validate transforms even in definitions: a use or a pattern href can bring them into view.
	for node in doc.nodes {
		paint_state(doc, node, {linear = IDENTITY, fill = NO_PAINT, stroke = NO_PAINT}) or_return
	}
	for pattern, index in doc.patterns {
		if pattern.box {measure_pattern(doc, index) or_return}
	}
	walk := Paint_Walk{doc = doc, canvas = root_canvas(doc), pattern = -1}
	paint_walk(&walk, 0, false, {linear = IDENTITY, fill = NO_PAINT, stroke = NO_PAINT}, {}) or_return
	doc.report.pattern_work = walk.work
	return .None
}
