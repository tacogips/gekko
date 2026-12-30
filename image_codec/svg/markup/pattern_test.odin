#+test
package gekko_svg_markup

import "core:fmt"
import "core:testing"

@(private)
NESTED_PATTERNS :: `<defs><pattern id="q" patternUnits="userSpaceOnUse" width="2" height="2"><rect width="1" height="2"/></pattern><pattern id="p" patternUnits="userSpaceOnUse" width="10" height="10"><rect width="6" height="6" fill="url(#q)"/></pattern></defs><rect width="40" height="40" fill="url(#p)"/>`

@(test)
pattern_cycles_are_refused :: proc(t: ^testing.T) {
	for row in ([?]struct{before, link, after: string}{
		{`<pattern id="p"><rect`, ` fill="url(#p)"`, `/></pattern>`},
		{`<pattern id="p"`, ` href="#p"`, `/>`},
		{`<pattern id="q" href="#p"/><pattern id="p"`, ` href="#q"`, `/>`},
		{`<pattern id="q" patternUnits="userSpaceOnUse"><rect fill="url(#p)"/></pattern><pattern id="p" patternUnits="userSpaceOnUse"><rect`,
		 ` fill="url(#q)"`, `/></pattern>`},
		{`<g id="r"><rect fill="url(#p)"/></g><pattern id="p" patternUnits="userSpaceOnUse"><use`, ` href="#r"`, `/></pattern>`},
		{`<pattern id="p"><rect`, ` stroke="url(#p)"`, `/></pattern>`},
	}) {
		picture_reason(t, fmt.tprintf("%s%s%s", row.before, row.link, row.after),
		               .Cycle, -1, "a pattern cycle must be refused as a cycle")
		_, err := inspect(bytes_of(svg_body(fmt.tprintf("%s%s", row.before, row.after))))
		testing.expectf(t, err == .None, "open graph must be accepted: %v", err)
	}
}

@(private)
CANVAS :: `<svg xmlns="http://www.w3.org/2000/svg" width="500" height="500" viewBox="0 0 500 500">`

@(private)
pattern_drawing :: proc(paint_units, tile, pattern_transform, shape_attrs, group: string) -> string {
	return fmt.tprintf(`%s<defs><pattern id="p" %s width="%s" height="%s" %s><rect width="1" height="1"/></pattern></defs><g %s><rect %s fill="url(#p)"/></g></svg>`,
	                   CANVAS, paint_units, tile, tile, pattern_transform, group, shape_attrs)
}

@(test)
pattern_work_is_bounded :: proc(t: ^testing.T) {
	user :: `patternUnits="userSpaceOnUse"`
	turn :: `patternTransform="rotate(30)"`
	full :: `width="500" height="500"`
	for row in ([?]struct{tile, transform, group: string, want: int}{
		{"2", turn, "", -1}, {"5", turn, "", 19044}, {"5", "", "", 1}, {"5", "", `transform="rotate(30)"`, 10404},
	}) {
		report, err := inspect(bytes_of(pattern_drawing(user, row.tile, row.transform, full, row.group)))
		ok := report.reason == .Tiles && err == .Too_Large if row.want < 0 else err == .None && report.pattern_work == row.want
		testing.expectf(t, ok, "turned tiles must be counted: %v %v, want %d", err, report, row.want)
	}
	path := CANVAS+`<defs><pattern id="p" patternUnits="userSpaceOnUse" width="5" height="5"><rect width="1" height="1"/></pattern></defs>
<g transform="rotate(30)"><path d="M0 0H500V500H0Z" fill="url(#p)"/></g></svg>`
	report, err := inspect(bytes_of(path))
	testing.expectf(t, err == .None && report.pattern_work == 19044,
	                "turned tiles must be counted through an ancestor: %v %v", err, report)
	report, err = inspect(bytes_of(CANVAS+NESTED_PATTERNS+"</svg>"))
	testing.expectf(t, err == .None && report.pattern_work == 26, "nested work must include inner tiles: %v %v", err, report)
}

@(test)
box_tiles_are_scaled :: proc(t: ^testing.T) {
	for row in ([?]struct{tile: string, width, height, want: int}{
		{"0.5", 10, 10, 16}, {"50%", 10, 10, 16}, {"0.5", 500, 500, 16},
		{"1%", 10, 10, 10404}, {"0.1%", 10, 10, -1}, {"50%", 0, 10, 0},
	}) {
		attrs := fmt.tprintf(`width="%d" height="%d"`, row.width, row.height)
		report, err := inspect(bytes_of(pattern_drawing("", row.tile, "", attrs, `transform="rotate(30)"`)))
		ok := report.reason == .Tiles && err == .Too_Large if row.want < 0 else err == .None && report.pattern_work == row.want
		testing.expectf(t, ok, "box tiles must be scaled by the shape: %v %v, want %d", err, report, row.want)
	}
}

@(test)
degenerate_transforms :: proc(t: ^testing.T) {
	for row in ([?]struct{tile, transform: string, reason: Reason, want: int}{
		{"5", "matrix(1 1 1 1 0 0)", .Length, 0},
		{"5", "scale(1e200) scale(1e200) rotate(30)", .Length, 0},
		{"5", "scale(0)", .None, 1},
		{"1e-6", "rotate(30)", .Tiles, 0},
	}) {
		source := pattern_drawing(`patternUnits="userSpaceOnUse"`, row.tile, "", `width="10" height="10"`, fmt.tprintf(`transform="%s"`, row.transform))
		report, err := inspect(bytes_of(source))
		ok := report.reason == row.reason && (err == .None) == (row.reason == .None) && report.pattern_work == row.want
		if row.reason != .None {ok = ok && source[report.at:][:5] == "<rect"}
		testing.expectf(t, ok, "a singular transform must be refused and finite work bounded: %v %v", err, report)
	}
}

@(test)
pattern_forms :: proc(t: ^testing.T) {
	for attrs in ([?]string{
		`href="#missing"`, `transform="scale(2)"`, `display="none"`, `visibility="visible"`,
		`style="opacity:1"`, `style="clip-path:url(#c)"`, `style="transform:scale(1)"`,
		`style="display:block"`, `style="visibility:visible"`, `width="4pt"`,
		`patternUnits="userSpaceOnUse" width="50%"`, `width="1000001"`, `height="0.0000001"`,
		`viewBox="0 0 10 0"`, `preserveAspectRatio="oops"`, `patternUnits="other"`,
		`patternContentUnits="other"`, `patternTransform="scale(1,)"`, `patternTransform="scale(0)"`,
		`patternUnits="userSpaceOnUse" patternContentUnits="objectBoundingBox"`,
	}) {
		picture_reason(t, fmt.tprintf(`<pattern id="p" %s/>`, attrs), .Pattern, 0, "unsupported pattern form")
	}
	box :: `<defs><pattern id="p" width="0.5" height="0.5"><rect width="3" height="3"/></pattern><linearGradient id="g"/></defs>`
	for row in ([?]struct{body: string, reason: Reason}{
		{`<g transform="scale(1)"><pattern id="p"/></g>`, .Pattern},
		{`<pattern id="p"/><g id="p"/>`, .Pattern},
		{`<rect id="q"/><pattern href="#q"/>`, .Pattern},
		{box+`<style>rect{fill:url(#p)}</style>`, .Stylesheet},
		{box+`<style>rect{transform:scale(1)}</style>`, .Stylesheet},
		{box+`<path fill="url(#p)"/>`, .Pattern},
		{box+`<g fill="url(#p)"><rect width="10" height="10"/></g>`, .Pattern},
		{box+`<rect stroke="url(#p)"/>`, .Pattern},
		{box+`<rect fill="url(#p)" clip-path="url(#c)"/>`, .Pattern},
		{box+`<rect fill="url(#p)" stroke="url(#g)"/>`, .Pattern},
		{box+`<g stroke="url(#g)"><rect fill="url(#p)" width="10" height="10"/></g>`, .Pattern},
		{box+`<style>rect {stroke:url(#g)}</style><rect fill="url(#p)" width="10" height="10"/>`, .Stylesheet},
		{box+`<style>rect {width:20px}</style><rect fill="url(#p)" width="10" height="10"/>`, .Stylesheet},
		{box+`<rect fill="url(#p)" x="1%"/>`, .Length},
		{box+`<rect fill="url(#p)" style="x:1"/>`, .Length},
		{box+`<ellipse fill="url(#p)" rx="1"/>`, .Length},
		{box+`<circle fill="url(#p)" r="-1"/>`, .Length},
		{box+`<rect transform="frob(1)"/>`, .Length},
		{box+`<rect style="transform:scale(1)"/>`, .Length},
		{box+`<svg viewBox="0 0 10 10" width="50%" height="10"><rect/></svg>`, .Viewport},
		{`<pattern id="p" patternTransform="scale(1)" width=".5" height=".5"/><rect fill="url(#p)"/>`, .Pattern},
		{`<pattern id="a" patternUnits="userSpaceOnUse" width="1" height="1"><rect/></pattern><pattern id="p" width=".5" height=".5"><rect fill="url(#a)"/></pattern>`, .Pattern},
		{`<pattern id="a" patternUnits="userSpaceOnUse"/><pattern id="p" patternUnits="userSpaceOnUse"/><rect fill="url(#p)" style="fill:url(#a)"/>`, .Pattern},
	}) {picture_reason(t, row.body, row.reason, -1, "unsupported pattern form")}
}

@(test)
picture_text :: proc(t: ^testing.T) {
	canonical := `<image href="`+PNG_DATA+PNG_TWO+`"/>`
	for pair in ([?][2]string{
		{`<image transform="translate(2 3)" clip-path="url(#c)" href="`+PNG_DATA+PNG_TWO+`"/>`,
		 `<g transform="translate(2 3)"><image clip-path="url(#c)" href="`+PNG_DATA+PNG_TWO+`"/></g>`},
		{`<image xlink:href="DATA:IMAGE/PNG;BASE64,`+"\n"+PNG_TWO+`"/>`, canonical},
		{`<defs><image id="a" href="`+PNG_DATA+PNG_TWO+`"/></defs><use href="#a"/>`,
		 `<defs></defs><g><g><image id="a" href="`+PNG_DATA+PNG_TWO+`"/></g></g>`},
		{`<defs><rect id="r"/><pattern id="p" patternUnits="userSpaceOnUse" width="2" height="2"><use href="#r"/></pattern></defs>`,
		 `<defs><pattern id="p" patternUnits="userSpaceOnUse" width="2" height="2"><g><g><rect id="r"/></g></g></pattern></defs>`},
		{`<pattern id="p"/><rect transform="scale(2)" x="+3" y="-4" fill="url(#p)"/>`,
		 `<pattern id="p"/><g transform="scale(2) translate(+3 -4)"><rect fill="url(#p)"/></g>`},
		{`<pattern id="p"/><circle cx="-6" cy="+4" r="+2" fill="url(#p)"/>`,
		 `<pattern id="p"/><g transform="translate(-6 +4) translate(-2 -2)"><circle r="+2" fill="url(#p)" cx="+2" cy="+2"/></g>`},
	}) {
		prepared, report, err := prepare(bytes_of(svg_body(pair[0])))
		defer prepared_destroy(&prepared)
		testing.expectf(t, err == .None, "rewrite refused: %v %v", err, report)
		testing.expect_value(t, string(prepared.bytes), svg_body(pair[1]))
	}
}
