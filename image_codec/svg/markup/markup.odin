// Strict, bounded XML subset for SVG rendered by AppKit. The reader can count without allocating.
package gekko_svg_markup

import "../../container"
import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"

@(private) MAX_DEPTH :: 64
@(private) MAX_ELEMENTS :: 20000
@(private) MAX_ATTRIBUTES :: 256

@(private)
Element :: struct {
	name: string, // lifetime: borrows the encoded input for read.
	index: int,
	in_text, in_clip, plain: bool,
}

@(private)
space :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n'
}

@(private)
skip_space :: proc "contextless" (s: string, at: ^int) {
	for at^ < len(s) && space(s[at^]) {at^ += 1}
}

@(private)
starts :: proc "contextless" (s: string, at: int, prefix: string) -> bool {
	return len(prefix) <= len(s)-at && s[at:at+len(prefix)] == prefix
}

@(private)
fold :: proc "contextless" (c: u8) -> u8 {
	return c + ('a'-'A') if c >= 'A' && c <= 'Z' else c
}

@(private)
folded_prefix :: proc "contextless" (s, prefix: string) -> bool {
	if len(s) < len(prefix) {return false}
	for c, i in prefix {
		if fold(s[i]) != u8(c) {return false}
	}
	return true
}

@(private)
folded_equal :: proc "contextless" (s, name: string) -> bool {
	return len(s) == len(name) && folded_prefix(s, name)
}

@(private)
name_start :: proc "contextless" (c: u8) -> bool {
	return (fold(c) >= 'a' && fold(c) <= 'z') || c == '_'
}

@(private)
plain_name :: proc "contextless" (c: u8) -> bool {
	return name_start(c) || (c >= '0' && c <= '9') || c == '-' || c == '.'
}

// Both results borrow the source. The local name ignores the prefix and namespace.
@(private)
name :: proc "contextless" (s: string, at: ^int) -> (full, local: string, err: container.Error) {
	first, part := at^, at^
	if at^ >= len(s) {return "", "", .Truncated}
	if !name_start(s[at^]) {return "", "", .Malformed}
	at^ += 1
	for at^ < len(s) {
		c := s[at^]
		if c == ':' {
			if part != first || at^+1 == len(s) || !name_start(s[at^+1]) {
				return "", "", .Malformed
			}
			part = at^+1
		} else if !plain_name(c) {
			break
		}
		at^ += 1
	}
	return s[first:at^], s[part:at^], .None
}

@(private)
element_allowed :: proc "contextless" (full: string) -> bool {
	switch full {
	case "svg", "g", "defs", "symbol", "use", "title", "desc", "metadata", "path",
	     "rect", "circle", "ellipse", "line", "polyline", "polygon", "text", "tspan",
	     "linearGradient", "radialGradient", "stop", "clipPath", "style", "image", "pattern",
	     "sodipodi:namedview", "sodipodi:guide", "inkscape:grid", "inkscape:page",
	     "inkscape:path-effect", "inkscape:perspective", "rdf:RDF", "rdf:Bag", "rdf:Seq",
	     "rdf:Alt", "rdf:li", "rdf:Description", "cc:Work", "cc:License", "cc:license",
	     "cc:Agent", "cc:permits", "cc:requires", "cc:prohibits", "dc:title",
	     "dc:description", "dc:format", "dc:type", "dc:date", "dc:creator", "dc:contributor",
	     "dc:publisher", "dc:rights", "dc:identifier", "dc:source", "dc:relation",
	     "dc:language", "dc:subject", "dc:coverage":
		return true
	}
	return false
}

@(private)
fragment :: proc "contextless" (value: string) -> bool {
	if len(value) < 2 || value[0] != '#' || !name_start(value[1]) {return false}
	for i in 2..<len(value) {
		if !plain_name(value[i]) {return false}
	}
	return true
}

// Reject CSS escapes, imports and entity-obfuscated tokens before the native parser.
// In attributes, only the five predefined XML entities are permitted. Within CSS
// attributes refuse them too so expansion cannot change CSS token boundaries.
@(private)
safe_value :: proc "contextless" (s: string, css: bool, attribute: bool, doc: ^Document = nil, paint := false) -> bool {
	for i := 0; i < len(s); i += 1 {
		if len(s)-i >= 16 {
			block := intrinsics.unaligned_load(cast(^simd.u8x16)raw_data(s[i:]))
			special := simd.lanes_eq(block, simd.u8x16('\\')) | simd.lanes_eq(block, simd.u8x16('&')) |
			           simd.lanes_eq(simd.bit_or(block, simd.u8x16(32)), simd.u8x16('u'))
			if css {
				special |= simd.lanes_eq(block, simd.u8x16('@')) | simd.lanes_eq(block, simd.u8x16('/'))
			}
			if simd.reduce_or(special) == 0 {
				i += 15
				continue
			}
		}
		c := s[i]
		if c == '\\' || (css && (c == '@' || (c == '/' && starts(s, i, "/*")))) {return false}
		if c == '&' {
			if css || !attribute {return false}
			matched := false
			for entity in ([?]string{"&amp;", "&lt;", "&gt;", "&quot;", "&apos;"}) {
				if starts(s, i, entity) {
					i += len(entity)-1
					matched = true
					break
				}
			}
			if !matched {return false}
			continue
		}
		if (c == 'u' || c == 'U') && folded_prefix(s[i:], "url") {
			at := i+3
			skip_space(s, &at)
			if at == len(s) || s[at] != '(' {continue}
			at += 1
			skip_space(s, &at)
			quote: u8
			if at < len(s) && (s[at] == '\'' || s[at] == '"') {
				quote = s[at]
				at += 1
			}
			first := at
			if at == len(s) || s[at] != '#' {return false}
			at += 1
			for at < len(s) && plain_name(s[at]) {at += 1}
			if !fragment(s[first:at]) {return false}
			ref := s[first+1:at]
			if quote != 0 {
				if at == len(s) || s[at] != quote {return false}
				at += 1
			}
			skip_space(s, &at)
			if at == len(s) || s[at] != ')' {return false}
			if paint {
				id := find_id(doc, ref)
				if id >= 0 && !doc.ids[id].paint_only {return false}
			} else if doc != nil {
				record_reference(doc, ref, false)
			}
			i = at
		}
	}
	return true
}

@(private)
quoted :: proc "contextless" (s: string, at: ^int) -> (string, container.Error) {
	if at^ == len(s) {return "", .Truncated}
	quote := s[at^]
	if quote != '\'' && quote != '"' {return "", .Malformed}
	at^ += 1
	start := at^
	for at^ < len(s) && s[at^] != quote {
		if len(s)-at^ >= 16 {
			block := intrinsics.unaligned_load(cast(^simd.u8x16)raw_data(s[at^:]))
			if simd.reduce_or(simd.lanes_eq(block, simd.u8x16(quote)) |
			                  simd.lanes_eq(block, simd.u8x16('<'))) == 0 {
				at^ += 16
				continue
			}
		}
		if s[at^] == '<' {return "", .Malformed}
		at^ += 1
	}
	if at^ == len(s) {return "", .Truncated}
	value := s[start:at^]
	at^ += 1
	return value, .None
}

@(private)
attribute :: proc "contextless" (s: string, at: ^int) -> (full, local, value: string, err: container.Error) {
	full, local = name(s, at) or_return
	skip_space(s, at)
	if at^ == len(s) {return "", "", "", .Truncated}
	if s[at^] != '=' {return "", "", "", .Malformed}
	at^ += 1
	skip_space(s, at)
	value = quoted(s, at) or_return
	return
}

// Accept only the XML 1.0 declaration, optionally naming UTF-8 and standalone.
@(private)
declaration :: proc "contextless" (s: string, at: ^int) -> container.Error {
	at^ += len("<?xml")
	if at^ == len(s) {return .Truncated}
	if !space(s[at^]) {return .Unsupported}
	skip_space(s, at)
	full, _, value := attribute(s, at) or_return
	if full != "version" || value != "1.0" {return .Unsupported}
	last := 0
	for {
		before := at^
		skip_space(s, at)
		if starts(s, at^, "?>") {
			at^ += 2
			return .None
		}
		if at^ == len(s) {return .Truncated}
		if at^ == before {return .Malformed}
		full, _, value = attribute(s, at) or_return
		switch full {
		case "encoding":
			if last != 0 || !folded_equal(value, "utf-8") {return .Unsupported}
			last = 1
		case "standalone":
			if last > 1 || (value != "yes" && value != "no") {return .Unsupported}
			last = 2
		case: return .Unsupported
		}
	}
}

@(private)
comment :: proc "contextless" (s: string, at: ^int) -> container.Error {
	at^ += 4
	for at^ < len(s) {
		if starts(s, at^, "-->") {
			at^ += 3
			return .None
		}
		if starts(s, at^, "--") {return .Malformed}
		at^ += 1
	}
	return .Truncated
}

@(private)
record_reference :: proc "contextless" (doc: ^Document, id: string, href: bool) {
	if doc.refs != nil {doc.refs[doc.references] = {id, href}}
	doc.references += 1
}

@(private)
doctype_space :: proc "contextless" (s: string, at: ^int) -> container.Error {
	if at^ == len(s) {return .Truncated}
	if !space(s[at^]) {return .Unsupported}
	skip_space(s, at)
	return .None
}

@(private)
doctype_word :: proc "contextless" (s: string, at: ^int, word: string) -> container.Error {
	remaining := s[at^:]
	if len(remaining) < len(word) && word[:len(remaining)] == remaining {return .Truncated}
	if !starts(s, at^, word) {return .Unsupported}
	at^ += len(word)
	return .None
}

@(private)
doctype_literal :: proc "contextless" (s: string, at: ^int) -> (string, container.Error) {
	if at^ == len(s) {return "", .Truncated}
	q := s[at^]
	if q != '"' && q != '\'' {return "", .Unsupported}
	at^ += 1
	first := at^
	for at^ < len(s) {
		c := s[at^]
		if c == q {
			value := s[first:at^]
			at^ += 1
			return value, .None
		}
		if c == '<' || c == '>' || c == '&' || c == '[' {return "", .Unsupported}
		at^ += 1
	}
	return "", .Truncated
}

@(private)
doctype :: proc "contextless" (s: string, at: ^int) -> container.Error {
	doctype_word(s, at, "<!DOCTYPE") or_return
	doctype_space(s, at) or_return
	doctype_word(s, at, "svg") or_return
	doctype_space(s, at) or_return
	doctype_word(s, at, "PUBLIC") or_return
	doctype_space(s, at) or_return
	public_id := doctype_literal(s, at) or_return
	doctype_space(s, at) or_return
	system_id := doctype_literal(s, at) or_return
	skip_space(s, at)
	if at^ == len(s) {return .Truncated}
	if s[at^] != '>' || !starts(public_id, 0, "-//W3C//DTD SVG ") ||
	   !starts(system_id, 0, "http://www.w3.org/") {return .Unsupported}
	at^ += 1
	return .None
}

@(private)
read :: proc "contextless" (doc: ^Document, expanded := false) -> container.Error {
	s := doc.source
	max_bytes := MAX_EXPANDED_BYTES if expanded else MAX_BYTES
	max_depth := MAX_EXPANDED_DEPTH if expanded else MAX_DEPTH
	max_elements := MAX_EXPANDED_ELEMENTS if expanded else MAX_ELEMENTS
	// A rewritten viewport or clip shape can acquire two attributes from its use.
	max_attributes := MAX_ATTRIBUTES+2 if expanded else MAX_ATTRIBUTES
	if len(s) > max_bytes {return .Too_Large}
	for at := 0; at < len(s); {
		// Printable ASCII needs no decoding. Inspect controls and non-ASCII
		// with the same scalar rules, including UTF-8 boundaries.
		if len(s)-at >= 16 {
			block := intrinsics.unaligned_load(cast(^simd.u8x16)raw_data(s[at:]))
			if simd.reduce_or(simd.lanes_lt(block, simd.u8x16(32)) |
			                  simd.lanes_ge(block, simd.u8x16(128))) == 0 {
				at += 16
				continue
			}
		}
		if c := s[at]; c < 128 {
			if c < 32 && !space(c) {return .Malformed}
			at += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(s[at:])
		if (r == 0xfffd && size == 1) || (r < 32 && !space(s[at])) || r == 0xfffe || r == 0xffff {
			return .Malformed
		}
		at += size
	}

	at := 0
	if starts(s, at, "\xef\xbb\xbf") {at += 3}
	if starts(s, at, "<?xml") {declaration(s, &at) or_return}
	stack: [MAX_EXPANDED_DEPTH]Element
	depth := 0
	for at < len(s) {
		if s[at] != '<' {
			first := at
			for at < len(s) && s[at] != '<' {
				if depth == 0 && !space(s[at]) {return .Malformed}
				if starts(s, at, "]]>") {return .Malformed}
				at += 1
			}
			if depth > 0 && stack[depth-1].name == "style" {
				body := s[first:at]
				if !safe_value(body, true, false) {return .Unsupported}
				doc.stars += stroke_star_count(body)
			}
			continue
		}
		parent: Element
		if depth > 0 {parent = stack[depth-1]}
		style := parent.name == "style"
		if starts(s, at, "<!--") {
			if style {return .Unsupported}
			comment(s, &at) or_return
			continue
		}
		if doc.elements == 0 && !doc.has_doctype && starts("<!DOCTYPE", 0, s[at:min(at+9, len(s))]) {
			doctype(s, &at) or_return
			doc.has_doctype = true
			continue
		}
		first := at
		at += 1
		if at == len(s) {return .Truncated}
		if s[at] == '!' || s[at] == '?' {return .Unsupported}
		if s[at] == '/' {
			at += 1
			full, _ := name(s, &at) or_return
			skip_space(s, &at)
			if at == len(s) {return .Truncated}
			if s[at] != '>' || depth == 0 || full != parent.name {return .Malformed}
			at += 1
			if doc.nodes != nil {
				doc.nodes[parent.index].last = at
				doc.nodes[parent.index].close = first
				doc.nodes[parent.index].next = doc.elements
			}
			depth -= 1
			continue
		}
		if style || (depth == 0 && doc.elements > 0) {return .Malformed}
		if depth == max_depth || doc.elements == max_elements {return .Too_Large}
		full, _ := name(s, &at) or_return
		if !element_allowed(full) {return .Unsupported}
		if depth == 0 {
			if full != "svg" {return .Unsupported}
			doc.first = first
		}

		index := doc.elements
		node := Node{kind = full, first = first, attrs_at = at, ref_first = doc.references, use_ref = -1,
		             picture = -1, pattern = -1, box_pattern = -1, plain = parent.plain,
		             in_text = parent.in_text || parent.name == "text", in_clip = parent.in_clip || parent.name == "clipPath"}
		plain := (depth == 0 || parent.plain) && (full == "svg" || full == "defs" || full == "g")
		root_namespace := false
		has_inline := false
		names: [MAX_ATTRIBUTES+2]string // lifetime: names borrow s for duplicate detection in this tag.
		attrs := 0
		for {
			before := at
			skip_space(s, &at)
			if at == len(s) {return .Truncated}
			if s[at] == '>' {break}
			if s[at] == '/' {
				node.empty = true
				at += 1
				if at == len(s) {return .Truncated}
				if s[at] != '>' {return .Malformed}
				break
			}
			if at == before {return .Malformed}
			if attrs == max_attributes {return .Too_Large}
			attr, local, value := attribute(s, &at) or_return
			for previous in names[:attrs] {
				if previous == attr {return .Malformed}
			}
			names[attrs] = attr
			attrs += 1
			if folded_prefix(local, "on") || folded_equal(local, "src") || folded_equal(local, "base") {
				return .Unsupported
			}
			inline: bool
			if full == "image" && folded_equal(local, "href") {
				format, encoded := inline_picture(value)
				inline = format != .Unknown
				if inline {
					has_inline = true
					doc.raster_capacity += len(encoded)/4*3
				}
			}
			if folded_equal(local, "href") && !fragment(value) && !inline {return .Unsupported}
			if folded_equal(local, "href") && fragment(value) {
				if full == "use" && (node.use_ref < 0 || attr == "href") {node.use_ref = doc.references}
				record_reference(doc, value[1:], true)
			}
			if folded_equal(local, "id") {
				if doc.ids != nil {doc.ids[doc.identifiers] = {name = value, node = index}}
				doc.identifiers += 1
			}
			if !inline && !safe_value(value, folded_equal(local, "style"), true, doc) {return .Unsupported}
			if (full == "g" || full == "defs") && attr != "id" {plain = false}
			if full == "svg" && (attr == "fill" || attr == "stroke" || attr == "style") &&
			   contains_folded(value, "url") {plain = false}
			if attr == "xmlns" {root_namespace = value == "http://www.w3.org/2000/svg"}
		}
		at += 1
		if depth == 0 && !root_namespace {return .Unsupported}
		if full == "use" {doc.uses += 1}
		if full == "image" {doc.images += 1}
		if has_inline {doc.inline_images += 1}
		if full == "pattern" {
			node.pattern = doc.pattern_count
			doc.pattern_count += 1
		}
		doc.elements += 1
		doc.depth = max(doc.depth, depth+1)
		node.ref_end = doc.references
		if node.ref_first <= MAX_REFERENCES && node.ref_end > MAX_REFERENCES {
			doc.reference_limit_at = first
		}
		node.tag_end, node.close, node.last, node.next = at, at, at, doc.elements
		if doc.nodes != nil {doc.nodes[index] = node}
		if !node.empty {
			stack[depth] = {full, index, node.in_text, node.in_clip, plain}
			depth += 1
		}
	}
	return .None if doc.elements > 0 && depth == 0 else .Truncated
}
