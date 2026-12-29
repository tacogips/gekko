#+test
package gekko_svg_markup

import "../../container"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
END :: "</svg>"

@(private)
bytes_of :: proc(s: string) -> []u8 {return transmute([]u8)s}

@(private)
svg_body :: proc(body: string) -> string {return fmt.tprintf("%s%s%s", ROOT, body, END)}

@(private)
doubling :: proc(buf: []u8, n: int) -> string {
	at := copy(buf, ROOT+`<defs><path id="n0"/>`)
	for i in 1..=n {
		at += len(fmt.bprintf(buf[at:], `<g id="n%d"><use href="#n%d"/><use href="#n%d"/></g>`, i, i-1, i-1))
	}
	at += len(fmt.bprintf(buf[at:], `</defs><use href="#n%d"/>%s`, n, END))
	return string(buf[:at])
}

@(test)
budget_matches_lean :: proc(t: ^testing.T) {
	path := os.get_env("SVG_EXPANSION_ORACLE", context.temp_allocator)
	if !testing.expect(t, path != "", "missing Lean row file; run mise run verify:nested-svg") {return}
	text, err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, err == nil, "cannot read Lean rows") {return}
	defer delete(text)
	rows := string(text)
	variants: [16]string // lifetime: text owns the row values.
	for line in strings.split_lines_iterator(&rows) {
		key, separator, value := strings.partition(line, " | elements=")
		found := false
		for i in 0..<len(variants) {
			if key != fmt.tprintf("ROW doubling n=%d", i) {continue}
			testing.expect(t, len(variants[i]) == 0 && separator != "" && value != "", "invalid or duplicate Lean row")
			variants[i] = value
			found = true
			break
		}
		testing.expectf(t, found, "unexpected Lean row %q", line)
	}
	buf: [4096]u8
	for value, n in variants {
		if !testing.expectf(t, value != "", "missing Lean row %d", n) {continue}
		report, got := inspect(bytes_of(doubling(buf[:], n)))
		ok := got == .Too_Large && report.reason == .Elements if value == "none" else
		      got == .None && fmt.tprintf("%d", report.expanded_elements) == value
		testing.expectf(t, ok, "the element budget must match Lean at %d: %v %v, want %s", n, got, report, value)
	}
}

@(test)
cycles_are_refused :: proc(t: ^testing.T) {
	for cycle in ([?]struct{open, link, tail: string}{
		{`<use id="a"`, ` href="#a"`, `/>`},
		{`<g id="a"><use`, ` href="#a"`, `/></g>`},
		{`<g id="a"><use href="#b"/></g><g id="b"><use`, ` href="#a"`, `/></g>`},
		{`<g id="a"><use href="#b"/></g><g id="b"><use href="#c"/></g><g id="c"><use`, ` href="#a"`, `/></g>`},
		{`<clipPath id="a"><use href="#b"/></clipPath><rect id="b"`, ` clip-path="url(#a)"`, `/>`},
		{`<clipPath id="a"`, ` clip-path="url(#a)"`, `/>`},
		{`<linearGradient id="a" href="#b"/><linearGradient id="b"`, ` href="#a"`, `/>`},
		{`<g id="a"/><rect id="a"`, ` fill="url(#a)"`, `/>`},
		{`<rect id="a"`, ` style="fill:url(#a)"`, `/>`},
	}) {
		drawing := fmt.tprintf("%s%s%s%s%s", ROOT, cycle.open, cycle.link, cycle.tail, END)
		report, err := inspect(bytes_of(drawing))
		testing.expectf(t, err == .Unsupported && report.reason == .Cycle && report.at > 0 && drawing[report.at] == '<',
		                "a cycle must be refused as a cycle: %v %v", err, report)
		open := fmt.tprintf("%s%s%s%s", ROOT, cycle.open, cycle.tail, END)
		testing.expect_value(t, check(bytes_of(open)), container.Error.None)
	}
	buffer: [16384]u8
	at := copy(buffer[:], ROOT)
	for i in 0..<200 {
		at += len(fmt.bprintf(buffer[at:], `<g id="q%d"><use href="#q%d"/></g>`, i, (i+1)%200))
	}
	at += copy(buffer[at:], END)
	report, err := inspect(buffer[:at])
	testing.expect(t, err == .Too_Large && report.reason == .Depth, "long cycles stop at the depth limit")
	before :: ROOT+`<use href="#b"/><g id="a">`
	report, err = inspect(bytes_of(before+`<use id="b" href="#a"/></g>`+END))
	testing.expect(t, err == .Unsupported && report.reason == .Cycle && report.at == len(before),
	               "a cycle must be refused as a cycle at the referring element")
}

@(private)
chain :: proc(buf: []u8, n: int, wrap, ascending: bool) -> []u8 {
	at := copy(buf, ROOT+"<defs>")
	if wrap {at += copy(buf[at:], "<g>")}
	for i in 0..<n {
		level := i+1 if ascending else n-i
		at += len(fmt.bprintf(buf[at:], `<use id="q%d" href="#q%d"/>`, level, level-1))
	}
	if wrap {at += copy(buf[at:], "</g>")}
	at += copy(buf[at:], "</defs>"+END)
	return buf[:at]
}

@(test)
budget_limits :: proc(t: ^testing.T) {
	small: [4096]u8
	for ascending in ([2]bool{false, true}) {
		report, err := inspect(chain(small[:], 79, false, ascending))
		testing.expect(t, err == .None && report.depth == 160, "expanded depth 160 must be accepted")
		report, err = inspect(chain(small[:], 79, true, ascending))
		testing.expect(t, err == .Too_Large && report.reason == .Depth, "expanded depth must be bounded")
	}
	buffer, err := make([]u8, 780_000, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(buffer)
	at := copy(buffer, ROOT+`<defs><path id="p" d="M 0 0`)
	for i in at..<at+65536 {buffer[i] = ' '}
	at += 65536
	at += copy(buffer[at:], `"/></defs>`)
	for i in 1..=255 {
		at += copy(buffer[at:], `<use href="#p"/>`)
		if i < 254 {continue}
		close := copy(buffer[at:], END)
		report, got := inspect(buffer[:at+close])
		if i == 254 {
			testing.expect(t, got == .None && report.expanded_bytes < MAX_EXPANDED_BYTES, "the lower byte step must fit")
		} else {
			testing.expect(t, got == .Too_Large && report.reason == .Bytes, "expanded byte budget must refuse the next copy")
		}
	}
	at = copy(buffer, ROOT+`<path fill="`)
	for _ in 0..=MAX_REFERENCES {at += copy(buffer[at:], "url(#p)")}
	at += copy(buffer[at:], `"/>`+END)
	report, got := inspect(buffer[:at])
	testing.expect(t, got == .Too_Large && report.reason == .References && report.references == 100001 &&
	               report.at == len(ROOT), "reference budget must count each URL")
	at = copy(buffer, ROOT)
	for _ in 0..<19_000 {at += copy(buffer[at:], `<use href="#missing"/>`)}
	at += copy(buffer[at:], END)
	report, got = inspect(buffer[:at])
	testing.expect(t, got == .None && report.references == 19000, "19,000 uses fit")
	alias := ROOT+`<clipPath xmlns:q="urn:q" id="c" q:id="c"><rect/></clipPath><rect clip-path="url(#c)"/>`+END
	report, got = inspect(bytes_of(alias))
	testing.expect(t, got == .None && report.expanded_elements == 6, "reference budgets count each target element once per edge")
}

@(private)
DRAWING_CASES :: [?]struct{source, output: string}{
		{`<defs><rect id="r"/><g id="g"><use href="#r"/><use href="#r"/></g></defs><use href="#g"/>`,
		 `<defs></defs><g><g><g id="g"><g><g><rect id="r"/></g></g><g><g><rect id="r"/></g></g></g></g></g>`},
		{`<defs><use id="u" href="#r"/><rect id="r"/></defs><use href="#u" x="2px" y=" -.5e+1 " transform="scale(2)"/>`,
		 `<defs></defs><g transform="scale(2) translate(2 -.5e+1)"><g><g><g id="u"><rect id="r"/></g></g></g></g>`},
		{`<symbol id="s" viewBox="0 0 2 2" width="3" height="4"><rect/></symbol><use href="#s" width='6'/>`,
		 `<defs></defs><g><g><svg id="s" viewBox="0 0 2 2" width='6' height="4"><rect/></svg></g></g>`},
		{`<defs><rect id="r" transform="scale(2)"/><clipPath id="c"><use href="#r" x="5" clip-rule="evenodd"/></clipPath></defs><g clip-path="url(#c)"/>`,
		 `<defs><clipPath id="c"><rect id="r" clip-rule="evenodd" transform="translate(5 0) scale(2)"/></clipPath></defs><g clip-path="url(#c)"/>`},
		{`<use href="#missing"/>`, ""},
		{`<defs><rect id="r" width="1"/><rect id="r" width="2"/></defs><use xmlns:x="urn:x" x:href="#missing" href="#r" x:paint="none" xml:space='preserve'/>`,
		 `<defs></defs><g><g xml:space='preserve'><rect id="r" width="1"/></g></g>`},
		{`<defs><linearGradient id="a"/><linearGradient xmlns:x="http://www.w3.org/1999/xlink" id="b" x:href="#a"/></defs><use href="#missing"/>`,
		 `<defs><linearGradient id="a"/><linearGradient id="b" href="#a"/></defs>`},
		{`<style> * {stroke-linecap:round;} </style><line/>`,
		 `<style> path,line,polyline,polygon,rect,circle,ellipse,text,tspan{stroke-linecap:round;} </style><line/>`},
		{`<use/><text>]]<!-- removed -->><desc/>]]<title/>></text>`,
		 `<text>]]&gt;]]&gt;</text>`},
		{`<defs><linearGradient id="z"/><clipPath id="a"/></defs><use/><style>path{fill:url(#z)}</style>`,
		 `<defs><linearGradient id="z"/><clipPath id="a"/></defs><style>path{fill:url(#z)}</style>`},
}

@(test)
rewritten_text :: proc(t: ^testing.T) {
	for pair in DRAWING_CASES {
		source := svg_body(pair.source)
		expected := svg_body(pair.output)
		prepared, report, err := prepare(bytes_of(source))
		defer prepared_destroy(&prepared)
		testing.expectf(t, err == .None && string(prepared.bytes) == expected,
		                "rewrite differs: %v %v, got %s, want %s", err, report, string(prepared.bytes), expected)
	}
	source := "  "+ROOT+"<!-- kept --><rect/>"+END
	prepared, report, err := prepare(bytes_of(source), mem.nil_allocator())
	testing.expect(t, err == .None && report.expanded_bytes == len(source) &&
	               prepared.owned == nil && raw_data(prepared.bytes) == raw_data(bytes_of(source)), "plain input must be borrowed")
	prepared_destroy(&prepared)
	prepared_destroy(&prepared)
	prepared_destroy(nil)
}

@(test)
refused_forms :: proc(t: ^testing.T) {
	for row in ([?]struct{before, failed, after: string, reason: Reason}{
		{"", `<use x="5%"/>`, "", .Length},
		{"", `<use y="2e+"/>`, "", .Length},
		{"", `<use x="0" style="transform:scale(2)"/>`, "", .Length},
		{"", `<use transform="a&amp;b"/>`, "", .Length},
		{`<symbol id="s" viewBox="0 0 2 2"/>`, `<use href="#s"/>`, "", .Viewport},
		{`<g id="g"/><clipPath>`, `<use href="#g"/>`, `</clipPath>`, .Clip},
		{`<clipPath>`, `<use clip-path="url(#c)"/>`, `</clipPath>`, .Clip},
		{`<clipPath>`, `<use style="clip-rule:evenodd"/>`, `</clipPath>`, .Clip},
		{`<text><tspan>`, `<use/>`, `</tspan></text>`, .Placement},
		{`<use/>`, `<style>rect + path{fill:red}</style>`, "", .Stylesheet},
		{`<use/>`, `<style>path:hover{fill:red}</style>`, "", .Stylesheet},
		{`<use/>`, `<style>g.foo{fill:red}</style>`, "", .Stylesheet},
		{`<clipPath id="c"/><linearGradient id="a"/><use/>`, `<style>.a{clip-path:url(#c)}</style>`, "", .Stylesheet},
	}) {
		source := fmt.tprintf("%s%s%s%s%s", ROOT, row.before, row.failed, row.after, END)
		report, err := inspect(bytes_of(source))
		prepared, second, second_err := prepare(bytes_of(source))
		defer prepared_destroy(&prepared)
		testing.expectf(t, err == .Unsupported && report.reason == row.reason && report.at == len(ROOT)+len(row.before) &&
		                second == report && second_err == err && prepared.bytes == nil, "%s: %v %v", row.failed, err, report)
	}
}

@(test)
doctype_rules :: proc(t: ^testing.T) {
	for version in ([2]string{"1.0", "1.1"}) {
		s := fmt.tprintf(`<?xml version="1.0"?><!-- early --><!DOCTYPE svg PUBLIC "-//W3C//DTD SVG %s//EN" 'http://www.w3.org/Graphics/SVG/%s/DTD/svg%s.dtd'> <!-- late -->%s%s`,
		                 version, version, version, ROOT, END)
		prepared, report, err := prepare(bytes_of(s), mem.nil_allocator())
		defer prepared_destroy(&prepared)
		testing.expectf(t, err == .None && string(prepared.bytes) == ROOT+END && prepared.owned == nil, "%v %v", err, report)
	}
	good :: `<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>`
	for prefix in ([?]string{
		`<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" 'http://www.w3.org/a' []>`,
		`<!DOCTYPE svg SYSTEM 'http://www.w3.org/a'>`,
		`<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" 'file:/a'>`,
		`<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" 'http://www.w3.org.invalid/a'>`,
		good+good,
	}) {
		testing.expect(t, check(bytes_of(fmt.tprintf("%s%s%s", prefix, ROOT, END))) == .Unsupported,
		               "a foreign document type must be refused")
	}
	testing.expect_value(t, check(bytes_of(ROOT+END+good)), container.Error.Unsupported)
	testing.expect_value(t, check(bytes_of(good[:len(good)-1])), container.Error.Truncated)
}
