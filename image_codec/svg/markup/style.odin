package gekko_svg_markup

import "../../container"

@(private)
STROKE_TYPES :: "path,line,polyline,polygon,rect,circle,ellipse,text,tspan"

@(private)
trim :: proc "contextless" (s: string) -> string {
	first, last := 0, len(s)
	skip_space(s, &first)
	for last > first && space(s[last-1]) {last -= 1}
	return s[first:last]
}

@(private)
contains_folded :: proc "contextless" (s, word: string) -> bool {
	for i in 0..<len(s) {
		if folded_prefix(s[i:], word) {return true}
	}
	return false
}

@(private)
Style_Rule :: struct {
	selectors, declarations: string, // lifetime: borrows the stylesheet from Document.source.
	prefix_end, selectors_end, end: int,
	stroke_only: bool,
}

// Split only at top-level delimiters. The reader already refuses escapes and comments.
@(private)
css_delimiter :: proc "contextless" (s: string, from: int, delimiter: u8) -> int {
	q: u8
	parens := 0
	for at in from..<len(s) {
		c := s[at]
		if q != 0 {
			if c == q {q = 0}
			continue
		}
		switch c {
		case '"', '\'': q = c
		case '(': parens += 1
		case ')':
			if parens == 0 {return -1}
			parens -= 1
		case:
			if c == delimiter && parens == 0 {return at}
			if c == '{' || c == '}' {return -1}
		}
	}
	return -1
}

@(private)
style_property :: proc(s, property: string) -> (string, bool) {
	value: string
	found, winning_important := false, false
	for at := 0; at < len(s); {
		end := css_delimiter(s, at, ';')
		if end < 0 {end = len(s)}
		declaration := s[at:end]
		colon := css_delimiter(declaration, 0, ':')
		if colon >= 0 && folded_equal(trim(declaration[:colon]), property) {
			// An empty declaration does not override another value.
			candidate := trim(declaration[colon+1:])
			important := false
			if bang := css_delimiter(candidate, 0, '!'); bang >= 0 &&
			   folded_equal(trim(candidate[bang+1:]), "important") {
				candidate = trim(candidate[:bang])
				important = true
			}
			if candidate != "" && (!winning_important || important) {
				value, found, winning_important = candidate, true, important
			}
		}
		at = end+1
	}
	return value, found
}

@(private)
stroke_properties :: proc "contextless" (s: string) -> bool {
	found := false
	for at := 0; at < len(s); {
		skip_space(s, &at)
		if at == len(s) {break}
		colon := css_delimiter(s, at, ':')
		if colon < 0 || !folded_prefix(trim(s[at:colon]), "stroke") {return false}
		for c in transmute([]u8)trim(s[at:colon]) {
			if !plain_name(c) {return false}
		}
		found = true
		end := css_delimiter(s, colon+1, ';')
		if end < 0 {break}
		at = end+1
	}
	return found
}

@(private)
style_rule :: proc "contextless" (s: string, at: int) -> (Style_Rule, bool) {
	start := at
	skip_space(s, &start)
	open := css_delimiter(s, start, '{')
	if open < 0 {return {}, false}
	close := css_delimiter(s, open+1, '}')
	if close < 0 {return {}, false}
	decl := s[open+1:close]
	return {s[start:open], decl, start, open, close+1, stroke_properties(decl)}, true
}

@(private)
selector_end :: proc "contextless" (s: string, first: int) -> int {
	at := first
	for at < len(s) && s[at] != ',' {at += 1}
	return at
}

@(private)
stroke_star_count :: proc "contextless" (s: string) -> int {
	count := 0
	for at := 0; at < len(s); {
		skip_space(s, &at)
		if at == len(s) {break}
		rule, ok := style_rule(s, at)
		if !ok {return 0}
		if rule.stroke_only {
			for first := 0; first < len(rule.selectors); {
				end := selector_end(rule.selectors, first)
				if trim(rule.selectors[first:end]) == "*" {count += 1}
				first = end+1
			}
		}
		at = rule.end
	}
	return count
}

@(private)
selector_allowed :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {return false}
	at := 0
	if s[at] == '*' {
		at += 1
	} else if name_start(s[at]) {
		for at < len(s) && plain_name(s[at]) && s[at] != '.' {at += 1}
		tag := s[:at]
		if folded_equal(tag, "g") || folded_equal(tag, "use") ||
		   folded_equal(tag, "svg") || folded_equal(tag, "symbol") {return false}
	}
	for at < len(s) {
		if s[at] != '.' && s[at] != '#' {return false}
		at += 1
		if at == len(s) || !name_start(s[at]) {return false}
		for at < len(s) && plain_name(s[at]) && s[at] != '.' {at += 1}
	}
	return true
}

@(private)
validate_style :: proc(doc: ^Document, node: Node) -> container.Error {
	s := doc.source[node.tag_end:node.close]
	for at := 0; at < len(s); {
		skip_space(s, &at)
		if at == len(s) {break}
		rule, ok := style_rule(s, at)
		if !ok || !safe_value(rule.declarations, true, false, doc, true) {
			return refuse(doc, .Stylesheet, node.first)
		}
		for first := 0; true; {
			end := selector_end(rule.selectors, first)
			if !selector_allowed(trim(rule.selectors[first:end])) {
				return refuse(doc, .Stylesheet, node.first)
			}
			if end == len(rule.selectors) {break}
			first = end+1
		}
		at = rule.end
	}
	return .None
}

@(private)
write_style :: proc(w: ^Writer, s: string, at: int) -> container.Error {
	if stroke_star_count(s) == 0 {return emit(w, s, at)}
	for cursor := 0; cursor < len(s); {
		rule, ok := style_rule(s, cursor)
		if !ok {return emit(w, s[cursor:], at)}
		emit(w, s[cursor:rule.prefix_end], at) or_return
		for first := 0; first < len(rule.selectors); {
			end := selector_end(rule.selectors, first)
			part := rule.selectors[first:end]
			emit(w, STROKE_TYPES if rule.stroke_only && trim(part) == "*" else part, at) or_return
			if end < len(rule.selectors) {emit(w, ",", at) or_return}
			first = end+1
		}
		emit(w, s[rule.selectors_end:rule.end], at) or_return
		cursor = rule.end
	}
	return .None
}
