// Strict, bounded XML subset for SVG rendered by AppKit. This package owns no storage.
package gekko_svg_markup

import "../../container"
import "core:unicode/utf8"

MAX_BYTES :: 4 << 20

@(private) MAX_DEPTH :: 64
@(private) MAX_ELEMENTS :: 20000
@(private) MAX_ATTRIBUTES :: 256

@(private)
Element :: struct {
	name: string, // lifetime: borrows the encoded input for check.
	inside_id, style: bool,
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
	     "linearGradient", "radialGradient", "stop", "clipPath", "style",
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
safe_value :: proc "contextless" (s: string, css: bool, attribute: bool) -> bool {
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\\' || (css && (c == '@' || starts(s, i, "/*"))) {return false}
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
			if quote != 0 {
				if at == len(s) || s[at] != quote {return false}
				at += 1
			}
			skip_space(s, &at)
			if at == len(s) || s[at] != ')' {return false}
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

check :: proc "contextless" (encoded: []u8) -> container.Error {
	if len(encoded) > MAX_BYTES {return .Too_Large}
	s := string(encoded)
	for at := 0; at < len(s); {
		r, size := utf8.decode_rune_in_string(s[at:])
		if (r == 0xfffd && size == 1) || (r < 32 && !space(s[at])) || r == 0xfffe || r == 0xffff {
			return .Malformed
		}
		at += size
	}

	at := 0
	if starts(s, at, "\xef\xbb\xbf") {at += 3}
	if starts(s, at, "<?xml") {declaration(s, &at) or_return}
	stack: [MAX_DEPTH]Element
	depth, count, uses := 0, 0, 0
	for at < len(s) {
		if s[at] != '<' {
			first := at
			for at < len(s) && s[at] != '<' {
				if depth == 0 && !space(s[at]) {return .Malformed}
				if starts(s, at, "]]>") {return .Malformed}
				at += 1
			}
			if depth > 0 && stack[depth-1].style && !safe_value(s[first:at], true, false) {
				return .Unsupported
			}
			continue
		}
		style := depth > 0 && stack[depth-1].style
		if starts(s, at, "<!--") {
			if style {return .Unsupported}
			comment(s, &at) or_return
			continue
		}
		at += 1
		if at == len(s) {return .Truncated}
		if s[at] == '!' || s[at] == '?' {return .Unsupported}
		if s[at] == '/' {
			at += 1
			full, _ := name(s, &at) or_return
			skip_space(s, &at)
			if at == len(s) {return .Truncated}
			if s[at] != '>' || depth == 0 || full != stack[depth-1].name {return .Malformed}
			at += 1
			depth -= 1
			continue
		}
		if style || (depth == 0 && count > 0) {return .Malformed}
		if depth == MAX_DEPTH || count == MAX_ELEMENTS {return .Too_Large}
		full, _ := name(s, &at) or_return
		if !element_allowed(full) {return .Unsupported}
		if depth == 0 && full != "svg" {return .Unsupported}

		root_namespace := false
		inside_id := depth > 0 && stack[depth-1].inside_id
		names: [MAX_ATTRIBUTES]string // lifetime: names borrow s for duplicate detection in this tag.
		attrs := 0
		empty := false
		for {
			before := at
			skip_space(s, &at)
			if at == len(s) {return .Truncated}
			if s[at] == '>' {break}
			if s[at] == '/' {
				empty = true
				at += 1
				if at == len(s) {return .Truncated}
				if s[at] != '>' {return .Malformed}
				break
			}
			if at == before {return .Malformed}
			if attrs == len(names) {return .Too_Large}
			attr, local, value := attribute(s, &at) or_return
			for previous in names[:attrs] {
				if previous == attr {return .Malformed}
			}
			names[attrs] = attr
			attrs += 1
			if folded_prefix(local, "on") || folded_equal(local, "src") || folded_equal(local, "base") {
				return .Unsupported
			}
			if folded_equal(local, "href") && !fragment(value) {return .Unsupported}
			if folded_equal(local, "id") {inside_id = true}
			if !safe_value(value, folded_equal(local, "style"), true) {return .Unsupported}
			if attr == "xmlns" {root_namespace = value == "http://www.w3.org/2000/svg"}
		}
		at += 1
		if depth == 0 && !root_namespace {return .Unsupported}
		if full == "use" {
			uses += 1
			if uses > 256 || inside_id {return .Unsupported}
		}
		count += 1
		if !empty {
			stack[depth] = {full, inside_id, full == "style"}
			depth += 1
		}
	}
	return .None if count > 0 && depth == 0 else .Truncated
}
