package gekko_svg_markup

import "../../container"
import "core:math"
import "core:strconv"

@(private)
Linear :: [4]f64
@(private)
IDENTITY :: Linear{1, 0, 0, 1}

@(private)
linear_mul :: proc(a, b: Linear) -> Linear {
	return {a[0]*b[0]+a[2]*b[1], a[1]*b[0]+a[3]*b[1],
	        a[0]*b[2]+a[2]*b[3], a[1]*b[2]+a[3]*b[3]}
}

@(private)
determinant :: proc(a: Linear) -> f64 {return a[0]*a[3]-a[1]*a[2]}

@(private)
finite :: proc(x: f64) -> bool {return abs(x) <= max(f64)}

@(private)
number_token :: proc(s: string, at: ^int) -> (f64, bool) {
	start := at^
	if at^ < len(s) && (s[at^] == '-' || s[at^] == '+') {at^ += 1}
	for at^ < len(s) && digit(s[at^]) {at^ += 1}
	if at^ < len(s) && s[at^] == '.' {
		at^ += 1
		for at^ < len(s) && digit(s[at^]) {at^ += 1}
	}
	if at^ < len(s) && (s[at^] == 'e' || s[at^] == 'E') {
		at^ += 1
		if at^ < len(s) && (s[at^] == '-' || s[at^] == '+') {at^ += 1}
		first := at^
		for at^ < len(s) && digit(s[at^]) {at^ += 1}
		if at^ == first {return 0, false}
	}
	if at^ == start {return 0, false}
	n, ok := strconv.parse_f64(s[start:at^])
	return n, ok && finite(n)
}

// Reads comma-wsp separated SVG numbers. A sign can also start the next number.
@(private)
number_list :: proc(s: string, values: []f64) -> (int, bool) {
	at, count := 0, 0
	skip_space(s, &at)
	for at < len(s) {
		if count == len(values) {return 0, false}
		n, ok := number_token(s, &at)
		if !ok {return 0, false}
		values[count] = n
		count += 1
		end := at
		skip_space(s, &at)
		if at == len(s) {break}
		if s[at] == ',' {
			at += 1
			skip_space(s, &at)
			if at == len(s) {return 0, false}
		} else if at == end && s[at] != '+' && s[at] != '-' {
			return 0, false
		}
	}
	return count, true
}

@(private)
linear_parse :: proc(s: string) -> (Linear, bool) {
	result := IDENTITY
	at := 0
	skip_space(s, &at)
	for at < len(s) {
		start := at
		for at < len(s) && name_start(s[at]) {at += 1}
		kind := s[start:at]
		skip_space(s, &at)
		if at == len(s) || s[at] != '(' {return {}, false}
		at += 1
		start = at
		for at < len(s) && s[at] != ')' {at += 1}
		if at == len(s) {return {}, false}
		v: [6]f64
		n, ok := number_list(s[start:at], v[:])
		if !ok {return {}, false}
		m := IDENTITY
		switch kind {
		case "matrix":
			if n != 6 {return {}, false}
			m = {v[0], v[1], v[2], v[3]}
		case "translate":
			if n != 1 && n != 2 {return {}, false}
		case "scale":
			if n != 1 && n != 2 {return {}, false}
			m[0], m[3] = v[0], v[0] if n == 1 else v[1]
		case "rotate":
			if n != 1 && n != 3 {return {}, false}
			angle := math.mod(v[0], 360) * (math.PI/180)
			c, sn := math.cos(angle), math.sin(angle)
			m = {c, sn, -sn, c}
		case "skewX", "skewY":
			if n != 1 {return {}, false}
			m[2 if kind == "skewX" else 1] = math.tan(math.mod(v[0], 180)*(math.PI/180))
		case: return {}, false
		}
		result = linear_mul(result, m)
		at += 1
		skip_space(s, &at)
		if at < len(s) && s[at] == ',' {
			at += 1
			skip_space(s, &at)
			if at == len(s) {return {}, false}
		}
	}
	return result, true
}

@(private)
Pattern_Field :: enum {X, Y, Width, Height, Units, Content_Units, Transform, View_Box, Aspect}
@(private)
PATTERN_KEYS :: [Pattern_Field]string{
	.X = "x", .Y = "y", .Width = "width", .Height = "height",
	.Units = "patternUnits", .Content_Units = "patternContentUnits",
	.Transform = "patternTransform", .View_Box = "viewBox", .Aspect = "preserveAspectRatio",
}

@(private)
Pattern :: struct {
	node, content: int,
	resolved, box, content_box, has_transform, has_view_box, measured: bool,
	fields: [Pattern_Field]Attribute, // lifetime: each value borrows Document.source.
	width, height: f64,
	view_box: [2]f64,
	linear: Linear,
	elements: int,
}

@(private)
view_box_size :: proc(value: string) -> ([2]f64, bool) {
	numbers: [4]f64
	n, ok := number_list(value, numbers[:])
	return {numbers[2], numbers[3]}, ok && n == 4 && numbers[2] > 0 && numbers[3] > 0
}

@(private)
pattern_number :: proc(value: string, box, size: bool) -> (f64, bool) {
	text := trim(value)
	percent := len(text) > 0 && text[len(text)-1] == '%'
	if percent {
		if !box {return 0, false}
		text = text[:len(text)-1]
	}
	n, valid := number_length(text)
	if !valid || (percent && contains_folded(text, "px")) {return 0, false}
	if percent {n /= 100}
	return n, !size || n <= 0 || n >= 1e-6
}

@(private)
node_attribute :: proc(doc: ^Document, node: Node, key: string) -> Attribute {
	for at := node.attrs_at; true; {
		attr, ok := next_attr(doc, &at)
		if !ok {break}
		if attr.key == key {return attr}
	}
	return {}
}

@(private)
resolve_pattern :: proc(doc: ^Document, index: int) -> container.Error {
	// lifetime: doc owns the fixed patterns array during resolution.
	p := &doc.patterns[index]
	if p.resolved {return .None}
	node := doc.nodes[p.node]
	at := node.first
	if !node.plain {return refuse(doc, .Pattern, at)}
	href: Attribute
	for cursor := node.attrs_at; true; {
		attr, ok := next_attr(doc, &cursor)
		if !ok {break}
		local := attribute_local(attr)
		if folded_equal(local, "href") && (href.key == "" || attr.key == "href") {href = attr}
		if folded_equal(local, "id") {
			id := find_id(doc, attr.value)
			if id < 0 || doc.ids[id].end != id+1 {return refuse(doc, .Pattern, at)}
		}
		switch attr.key {
		case "transform", "display", "visibility": return refuse(doc, .Pattern, at)
		case "style":
			for key in ([?]string{"transform", "display", "visibility", "opacity", "clip-path"}) {
				if _, present := style_property(attr.value, key); present {return refuse(doc, .Pattern, at)}
			}
		}
		for key, field in PATTERN_KEYS {
			if attr.key == key {p.fields[field] = attr}
		}
	}
	p.content = p.node if !node.empty && p.node+1 < node.next else -1
	if href.key != "" {
		id := find_id(doc, href.value[1:])
		if id < 0 {return refuse(doc, .Pattern, at)}
		parent := doc.nodes[doc.ids[id].node].pattern
		if parent < 0 {return refuse(doc, .Pattern, at)}
		resolve_pattern(doc, parent) or_return
		base := doc.patterns[parent]
		for field in Pattern_Field {
			if p.fields[field].key == "" {p.fields[field] = base.fields[field]}
		}
		if p.content < 0 {p.content = base.content}
	}
	p.box = true
	if units := p.fields[.Units]; units.key != "" {
		switch trim(units.value) {
		case "objectBoundingBox":
		case "userSpaceOnUse": p.box = false
		case: return refuse(doc, .Pattern, at)
		}
	}
	if units := p.fields[.Content_Units]; units.key != "" {
		switch trim(units.value) {
		case "userSpaceOnUse":
		case "objectBoundingBox":
			if !p.box {return refuse(doc, .Pattern, at)}
			p.content_box = true
		case: return refuse(doc, .Pattern, at)
		}
	}
	for field in ([?]Pattern_Field{.X, .Y, .Width, .Height}) {
		attr := p.fields[field]
		if attr.key == "" {continue}
		n, valid := pattern_number(attr.value, p.box, field == .Width || field == .Height)
		if !valid {return refuse(doc, .Pattern, at)}
		if field == .Width {p.width = n}
		if field == .Height {p.height = n}
	}
	p.linear = IDENTITY
	if transform := p.fields[.Transform]; transform.key != "" {
		linear, ok := linear_parse(transform.value)
		if !ok {return refuse(doc, .Pattern, at)}
		for entry in linear do if !finite(entry) {return refuse(doc, .Pattern, at)}
		det := determinant(linear)
		if !finite(det) || !(abs(det) >= 1e-12) {return refuse(doc, .Pattern, at)}
		p.linear, p.has_transform = linear, true
	}
	if view := p.fields[.View_Box]; view.key != "" {
		size, valid := view_box_size(view.value)
		if !valid {return refuse(doc, .Pattern, at)}
		p.view_box, p.has_view_box = size, true
	}
	if aspect := p.fields[.Aspect]; aspect.key != "" && !aspect_ok(aspect.value) {
		return refuse(doc, .Pattern, at)
	}
	p.resolved = true
	return .None
}

@(private)
box_shape :: proc(kind: string) -> bool {
	return kind == "rect" || kind == "circle" || kind == "ellipse"
}

@(private)
Box_Attributes :: struct {
	x, y, rx, ry: string, // lifetime: borrows Document.source, or static zero.
	width, height: f64,
}

@(private)
box_attributes :: proc(doc: ^Document, node: Node, strict: bool) -> (Box_Attributes, bool) {
	box := Box_Attributes{x = "0", y = "0", rx = "0", ry = "0"}
	keys := [6]string{"x", "y", "width", "height", "", ""}
	if node.kind == "circle" {keys = {"cx", "cy", "r", "r", "r", "r"}}
	if node.kind == "ellipse" {keys = {"cx", "cy", "rx", "ry", "rx", "ry"}}
	values := [6]string{"0", "0", "0", "0", "0", "0"}
	lengths: [6]f64
	style := node_attribute(doc, node, "style").value
	for key, i in keys {
		if key == "" {continue}
		if _, present := style_property(style, key); present {return {}, false}
		attr := node_attribute(doc, node, key)
		if attr.key == "" {
			if strict && node.kind == "ellipse" && i >= 2 {return {}, false}
			continue
		}
		text, text_ok := position(attr.value)
		n, ok := number_length(attr.value)
		if !text_ok || !ok || (i >= 2 && n < 0) {return {}, false}
		values[i], lengths[i] = text, n
	}
	box.x, box.y, box.rx, box.ry = values[0], values[1], values[4], values[5]
	factor: f64 = 1 if node.kind == "rect" else 2
	box.width, box.height = factor*lengths[2], factor*lengths[3]
	return box, true
}

@(private)
resolve_patterns :: proc(doc: ^Document) -> container.Error {
	for node, i in doc.nodes {
		if node.pattern >= 0 {doc.patterns[node.pattern].node = i}
	}
	for i in 0..<len(doc.patterns) {resolve_pattern(doc, i) or_return}
	for node in doc.nodes {
		if node.kind == "style" {pattern_stylesheet(doc, node) or_return}
	}
	for &node in doc.nodes {
		for ref in doc.refs[node.ref_first:node.ref_end] {
			id := find_id(doc, ref.name)
			if id < 0 {continue}
			target := doc.nodes[doc.ids[id].node]
			if target.pattern < 0 || !doc.patterns[target.pattern].box {continue}
			if ref.href && node.kind == "pattern" {continue}
			paint := node_paint(doc, node, "fill") or_return
			if !box_shape(node.kind) || paint != target.pattern || doc.patterns[paint].has_transform {
				return refuse(doc, .Pattern, node.first)
			}
			for other in doc.refs[node.ref_first:node.ref_end] {
				if other.href || other.name != ref.name {return refuse(doc, .Pattern, node.first)}
			}
			stroke := node_paint(doc, node, "stroke") or_return
			if stroke == OTHER_PAINT || stroke >= 0 {return refuse(doc, .Pattern, node.first)}
			if doc.stylesheet_stroke_at > 0 {return refuse(doc, .Stylesheet, doc.stylesheet_stroke_at)}
			if doc.stylesheet_geometry {return refuse(doc, .Stylesheet, doc.stylesheet_geometry_at)}
			if _, valid := box_attributes(doc, node, true); !valid {return refuse(doc, .Length, node.first)}
			node.box_pattern = paint
		}
	}
	return .None
}
