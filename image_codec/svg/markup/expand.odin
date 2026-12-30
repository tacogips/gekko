package gekko_svg_markup

import "../../container"

@(private)
Writer :: struct {
	doc: ^Document, // lifetime: the call owns the document through both writer passes.
	out: []u8, // lifetime: the call owns the optional exact-size buffer until publication.
	size, trailing_brackets: int,
}

@(private)
Attribute :: struct {
	key, value, quoted: string, // lifetime: borrows Document.source.
}

@(private)
next_attr :: proc(doc: ^Document, at: ^int) -> (Attribute, bool) {
	s := doc.source
	skip_space(s, at)
	if s[at^] == '>' || s[at^] == '/' {return {}, false}
	key, _, value, err := attribute(s, at)
	if err != .None {return {}, false} // This tag has already passed read.
	return {key, value, s[at^-len(value)-2:at^]}, true
}

@(private)
Use_Attributes :: struct {
	x, y, transform: string, // lifetime: borrows Document.source.
	width, height, clip_rule: Attribute,
}

@(private)
emit :: proc(w: ^Writer, s: string, at: int) -> container.Error {
	if len(s) > MAX_EXPANDED_BYTES-w.size {return refuse(w.doc, .Bytes, at)}
	end := w.size+len(s)
	if starts(s, 0, "<") {w.trailing_brackets = 0}
	if w.out != nil {
		if end > len(w.out) {return refuse(w.doc, .Bytes, at)}
		copy(w.out[w.size:end], s)
	}
	w.size = end
	return .None
}

@(private)
emit_attr :: proc(w: ^Writer, attr: Attribute, at: int) -> container.Error {
	emit(w, " ", at) or_return
	emit(w, attr.key, at) or_return
	emit(w, "=", at) or_return
	return emit(w, attr.quoted, at)
}

@(private)
digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

@(private)
position :: proc(s: string) -> (string, bool) {
	v := trim(s)
	if len(v) >= 2 && v[len(v)-2:] == "px" {v = v[:len(v)-2]}
	if len(v) == 0 || len(v) > 32 {return "", false}
	at := 0
	if v[at] == '+' || v[at] == '-' {at += 1}
	first := at
	for at < len(v) && digit(v[at]) {at += 1}
	count := at-first
	if at < len(v) && v[at] == '.' {
		at += 1
		first = at
		for at < len(v) && digit(v[at]) {at += 1}
		count += at-first
	}
	if count == 0 {return "", false}
	if at < len(v) && (v[at] == 'e' || v[at] == 'E') {
		at += 1
		if at < len(v) && (v[at] == '+' || v[at] == '-') {at += 1}
		first = at
		for at < len(v) && digit(v[at]) {at += 1}
		if at == first {return "", false}
	}
	return v, at == len(v)
}

@(private)
transform_ok :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if !(fold(c) >= 'a' && fold(c) <= 'z') && !digit(c) && !space(c) &&
		   c != '(' && c != ')' && c != '+' && c != '-' && c != '.' && c != ',' {return false}
	}
	return true
}

@(private)
plain_shape :: proc(kind: string) -> bool {
	switch kind {
	case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon": return true
	}
	return false
}

@(private)
discarded :: proc(kind: string) -> bool {
	if kind == "title" || kind == "desc" || kind == "metadata" {return true}
	for c in kind {
		if c == ':' {return true}
	}
	return false
}

@(private)
definition :: proc(kind: string) -> bool {
	return paint_server(kind) || kind == "clipPath" || kind == "style"
}

@(private)
use_attrs :: proc(doc: ^Document, node: Node, in_clip: bool) -> (Use_Attributes, container.Error) {
	result: Use_Attributes
	style: string
	for cursor := node.attrs_at; true; {
		attr, ok := next_attr(doc, &cursor)
		if !ok {break}
		switch attr.key {
		case "x", "y":
			value, valid := position(attr.value)
			if !valid {return {}, refuse(doc, .Length, node.first)}
			if attr.key == "x" {result.x = value} else {result.y = value}
		case "transform":
			if !transform_ok(attr.value) {return {}, refuse(doc, .Length, node.first)}
			result.transform = trim(attr.value)
		case "width": result.width = attr
		case "height": result.height = attr
		case "clip-rule": result.clip_rule = attr
		case "clip-path":
			if in_clip {return {}, refuse(doc, .Clip, node.first)}
		case "style": style = attr.value
		}
	}
	if in_clip && contains_folded(style, "clip") {return {}, refuse(doc, .Clip, node.first)}
	if (result.x != "" || result.y != "") && contains_folded(style, "transform") {
		return {}, refuse(doc, .Length, node.first)
	}
	return result, .None
}

@(private)
Viewport :: struct {
	enabled: bool,
	width, height: Attribute,
}

@(private)
viewport :: proc(doc: ^Document, target: Node, attrs: Use_Attributes, at: int) -> (Viewport, container.Error) {
	if target.kind != "symbol" && target.kind != "svg" {return {}, .None}
	view := Viewport{width = attrs.width, height = attrs.height}
	for cursor := target.attrs_at; true; {
		attr, ok := next_attr(doc, &cursor)
		if !ok {break}
		switch attr.key {
		case "viewBox": view.enabled = true
		case "width": if view.width.key == "" {view.width = attr}
		case "height": if view.height.key == "" {view.height = attr}
		}
	}
	if view.enabled && (trim(view.width.value) == "" || trim(view.height.value) == "") {
		return {}, refuse(doc, .Viewport, at)
	}
	return view, .None
}

@(private)
emit_transform :: proc(w: ^Writer, attrs: Use_Attributes, target: string, at: int) -> container.Error {
	if attrs.transform == "" && attrs.x == "" && attrs.y == "" && target == "" {return .None}
	emit(w, ` transform="`, at) or_return
	emit(w, attrs.transform, at) or_return
	if attrs.x != "" || attrs.y != "" {
		if attrs.transform != "" {emit(w, " ", at) or_return}
		emit(w, "translate(", at) or_return
		emit(w, "0" if attrs.x == "" else attrs.x, at) or_return
		emit(w, " ", at) or_return
		emit(w, "0" if attrs.y == "" else attrs.y, at) or_return
		emit(w, ")", at) or_return
	}
	if target != "" {
		if attrs.transform != "" || attrs.x != "" || attrs.y != "" {emit(w, " ", at) or_return}
		emit(w, target, at) or_return
	}
	return emit(w, `"`, at)
}

@(private)
kept_attr :: proc(key: string, root: bool) -> bool {
	if key == "xmlns" {return root}
	if key == "xml:space" {return true}
	for c in key {
		if c == ':' {return false}
	}
	return true
}

@(private)
write_clip_use :: proc(w: ^Writer, target: Node, attrs: Use_Attributes, at: int) -> container.Error {
	emit(w, "<", at) or_return
	emit(w, target.kind, at) or_return
	transform: string
	has_rule := false
	for cursor := target.attrs_at; true; {
		attr, ok := next_attr(w.doc, &cursor)
		if !ok {break}
		if !kept_attr(attr.key, false) {continue}
		if attr.key == "transform" {
			if !transform_ok(attr.value) {return refuse(w.doc, .Length, at)}
			transform = trim(attr.value)
			continue
		}
		if attr.key == "clip-rule" {has_rule = true}
		emit_attr(w, attr, at) or_return
	}
	if !has_rule && attrs.clip_rule.key != "" {emit_attr(w, attrs.clip_rule, at) or_return}
	emit_transform(w, attrs, transform, at) or_return
	return emit(w, "/>", at)
}

@(private)
skipped_use_target :: proc(kind: string) -> bool {
	return discarded(kind) || definition(kind) || kind == "stop" || kind == "tspan" || kind == "defs"
}

@(private)
write_use :: proc(w: ^Writer, node: Node, in_clip: bool) -> container.Error {
	at := node.first
	attrs := use_attrs(w.doc, node, in_clip) or_return
	target_index := use_target(w.doc, node)
	if target_index < 0 {return .None}
	target := w.doc.nodes[target_index]
	if in_clip {
		if !plain_shape(target.kind) {return refuse(w.doc, .Clip, at)}
		return write_clip_use(w, target, attrs, at)
	}
	if skipped_use_target(target.kind) {return .None}
	view := viewport(w.doc, target, attrs, at) or_return
	emit(w, "<g", at) or_return
	emit_transform(w, attrs, "", at) or_return
	emit(w, "><g", at) or_return
	for cursor := node.attrs_at; true; {
		attr, ok := next_attr(w.doc, &cursor)
		if !ok {break}
		if !kept_attr(attr.key, false) || folded_equal(attr.key, "href") {continue}
		switch attr.key {
		case "transform", "x", "y", "width", "height": continue
		case: emit_attr(w, attr, at) or_return
		}
	}
	emit(w, ">", at) or_return
	write_node(w, target_index, true, false, false, view) or_return
	return emit(w, "</g></g>", at)
}

@(private)
write_definitions :: proc(w: ^Writer, index: int) -> container.Error {
	node := w.doc.nodes[index]
	emit(w, "<defs>", node.first) or_return
	for child := index+1; child < node.next; {
		item := w.doc.nodes[child]
		if definition(item.kind) {
			write_node(w, child, false, false, false, {}) or_return
			child = item.next
		} else if discarded(item.kind) {
			child = item.next
		} else {
			child += 1
		}
	}
	return emit(w, "</defs>", node.first)
}

@(private)
write_text :: proc(w: ^Writer, from, to, at: int) -> container.Error {
	s := w.doc.source
	first := from
	for i := from; i < to; {
		if starts(s, i, "<!--") {
			emit(w, s[first:i], at) or_return
			comment(s, &i) or_return
			first = i
			continue
		}
		// Removing a comment or dropped element can join the forbidden XML token.
		// The removed markup pays for the three extra bytes in the escape.
		if s[i] == '>' && w.trailing_brackets == 2 {
			emit(w, s[first:i], at) or_return
			emit(w, "&gt;", at) or_return
			first = i+1
		}
		w.trailing_brackets = min(w.trailing_brackets+1, 2) if s[i] == ']' else 0
		i += 1
	}
	return emit(w, s[first:to], at)
}

@(private)
write_node :: proc(w: ^Writer, index: int, copying, in_clip, in_text: bool, view: Viewport) -> container.Error {
	node := w.doc.nodes[index]
	if discarded(node.kind) {return .None}
	if node.kind == "use" {
		if in_text || node.in_text {return refuse(w.doc, .Placement, node.first)}
		return write_use(w, node, in_clip)
	}
	if node.kind == "defs" || (node.kind == "symbol" && !copying) {
		if copying {return .None}
		if node.empty {return emit(w, "<defs/>", node.first)}
		return write_definitions(w, index)
	}
	if node.kind == "image" {return write_image(w, node)}
	if node.box_pattern >= 0 {return write_box_shape(w, node, index == 0 && !copying)}
	at := node.first
	kind := node.kind
	if view.enabled {kind = "svg"} else if kind == "symbol" {kind = "g"}
	emit(w, "<", at) or_return
	emit(w, kind, at) or_return
	href: Attribute
	for cursor := node.attrs_at; true; {
		attr, ok := next_attr(w.doc, &cursor)
		if !ok {break}
		if node.kind == "pattern" && (attr.key == "opacity" || attr.key == "clip-path") {continue}
		if paint_server(node.kind) {
			local_at := 0
			_, local, err := name(attr.key, &local_at)
			if err == .None && folded_equal(local, "href") {
				if href.key == "" || attr.key == "href" {href = attr}
				continue
			}
		}
		if !kept_attr(attr.key, index == 0 && !copying) {continue}
		if view.enabled && (attr.key == "width" || attr.key == "height") {continue}
		emit_attr(w, attr, at) or_return
	}
	if href.key != "" {
		href.key = "href"
		emit_attr(w, href, at) or_return
	}
	if view.enabled {
		emit_attr(w, view.width, at) or_return
		emit_attr(w, view.height, at) or_return
	}
	if node.empty {return emit(w, "/>", at)}
	emit(w, ">", at) or_return
	text := in_text || node.kind == "text"
	clip := in_clip || node.kind == "clipPath"
	cursor := node.tag_end
	for child := index+1; child < node.next; child = w.doc.nodes[child].next {
		item := w.doc.nodes[child]
		if text {write_text(w, cursor, item.first, at) or_return}
		if !(copying && (definition(item.kind) || item.kind == "defs" || item.kind == "symbol")) {
			write_node(w, child, copying, clip, text, {}) or_return
		}
		cursor = item.last
	}
	if node.kind == "style" {
		write_style(w, w.doc.source[cursor:node.close], at) or_return
	} else if text {
		write_text(w, cursor, node.close, at) or_return
	}
	emit(w, "</", at) or_return
	emit(w, kind, at) or_return
	return emit(w, ">", at)
}

@(private)
write_image :: proc(w: ^Writer, node: Node) -> container.Error {
	at := node.first
	attrs := image_attributes(w.doc, node) or_return
	if attrs.hidden_size || node.picture < 0 {return .None}
	wrapped := attrs.transform != ""
	if wrapped {
		emit(w, "<g", at) or_return
		emit_transform(w, {transform = attrs.transform}, "", at) or_return
		emit(w, ">", at) or_return
	}
	emit(w, "<image", at) or_return
	for cursor := node.attrs_at; true; {
		attr, ok := next_attr(w.doc, &cursor)
		if !ok {break}
		if !kept_attr(attr.key, false) || folded_equal(attribute_local(attr), "href") ||
		   (wrapped && attr.key == "transform") {continue}
		emit_attr(w, attr, at) or_return
	}
	format, encoded := inline_picture(attrs.href.value)
	emit(w, ` href="`, at) or_return
	emit(w, PNG_DATA if format == .PNG else JPEG_DATA, at) or_return
	start := 0
	for c, i in transmute([]u8)encoded {
		if !space(c) {continue}
		emit(w, encoded[start:i], at) or_return
		start = i+1
	}
	emit(w, encoded[start:], at) or_return
	emit(w, `"/>`, at) or_return
	if wrapped {return emit(w, "</g>", at)}
	return .None
}

@(private)
emit_negative :: proc(w: ^Writer, value: string, at: int) -> container.Error {
	if value[0] == '-' {return emit(w, value[1:], at)}
	emit(w, "-", at) or_return
	return emit(w, value[1:] if value[0] == '+' else value, at)
}

@(private)
write_box_shape :: proc(w: ^Writer, node: Node, root: bool) -> container.Error {
	at := node.first
	box, ok := box_attributes(w.doc, node, true)
	if !ok {return refuse(w.doc, .Length, at)}
	transform := trim(node_attribute(w.doc, node, "transform").value)
	emit(w, `<g transform="`, at) or_return
	if transform != "" {
		emit(w, transform, at) or_return
		emit(w, " ", at) or_return
	}
	emit(w, "translate(", at) or_return
	emit(w, box.x, at) or_return
	emit(w, " ", at) or_return
	emit(w, box.y, at) or_return
	emit(w, ")", at) or_return
	if node.kind != "rect" {
		emit(w, " translate(", at) or_return
		emit_negative(w, box.rx, at) or_return
		emit(w, " ", at) or_return
		emit_negative(w, box.ry, at) or_return
		emit(w, ")", at) or_return
	}
	emit(w, `"><`, at) or_return
	emit(w, node.kind, at) or_return
	for cursor := node.attrs_at; true; {
		attr, present := next_attr(w.doc, &cursor)
		if !present {break}
		if !kept_attr(attr.key, root) || attr.key == "transform" {continue}
		if node.kind == "rect" && (attr.key == "x" || attr.key == "y") {continue}
		if node.kind != "rect" && (attr.key == "cx" || attr.key == "cy") {continue}
		emit_attr(w, attr, at) or_return
	}
	if node.kind != "rect" {
		emit(w, ` cx="`, at) or_return
		emit(w, box.rx, at) or_return
		emit(w, `" cy="`, at) or_return
		emit(w, box.ry, at) or_return
		emit(w, `"`, at) or_return
	}
	return emit(w, "/></g>", at)
}
