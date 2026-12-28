#+test
package gekko_svg_markup

import "core:fmt"
import "core:testing"
import "../../container"

ROOT :: `<svg xmlns="http://www.w3.org/2000/svg">`

@(test)
markup_rules :: proc(t: ^testing.T) {
	drawing := `<?xml version="1.0" encoding="UTF-8"?>` + ROOT +
		`<defs><clipPath id="c"><rect width="10" height="10"/></clipPath></defs><g clip-path="UrL( '#c' )"><text>文字 &amp; 🐍</text></g></svg>`
	testing.expect_value(t, check(transmute([]u8)drawing), container.Error.None)
	for i in 0..<len(drawing) {
		testing.expectf(t, check(transmute([]u8)drawing[:i]) != .None, "SVG prefix %d was accepted", i)
	}
	external := ROOT + `<use href="file:local"/></svg>`
	testing.expect(t, check(transmute([]u8)external) == .Unsupported, "external href must be refused")
	for c in ([?]struct{xml: string, want: container.Error}{
		{ROOT + "<g/></svg", .Truncated},
		{ROOT + "\x00</svg>", .Malformed},
		{ROOT + "\xc0\xaf</svg>", .Malformed},
		{ROOT + "<g></svg>", .Malformed},
		{ROOT + "<g x=1/></svg>", .Malformed},
		{ROOT + `<g x="1" x="2"/></svg>`, .Malformed},
		{ROOT + "</svg>trailing", .Malformed},
		{`<svg xmlns="urn:else"/>`, .Unsupported},
		{`<rect xmlns="http://www.w3.org/2000/svg"/>`, .Unsupported},
		{`<?xml version="1.0" encoding="UTF-16"?>` + ROOT + "</svg>", .Unsupported},
		{`<!DOCTYPE svg>` + ROOT + "</svg>", .Unsupported},
		{ROOT + "<![CDATA[x]]></svg>", .Unsupported},
		{ROOT + "<?render now?></svg>", .Unsupported},
		{ROOT + "<filter/></svg>", .Unsupported},
		{ROOT + "<dc::title/></svg>", .Malformed},
		{ROOT + "<:title/></svg>", .Malformed},
		{ROOT + "<dc:/></svg>", .Malformed},
		{ROOT + `<g x::href="#r"/></svg>`, .Malformed},
		{ROOT + `<g href="https://example.invalid"/></svg>`, .Unsupported},
		{ROOT + `<g fill="uRl( file:test )"/></svg>`, .Unsupported},
		{ROOT + `<g fill="uRl( 'file:test' )"/></svg>`, .Unsupported},
		{ROOT + `<g fill="url( &#35;c )"/></svg>`, .Unsupported},
		{ROOT + `<g fill="u\72l(file:test)"/></svg>`, .Unsupported},
		{ROOT + `<g style="fill:u&#114;l(file:test)"/></svg>`, .Unsupported},
		{ROOT + `<style>@import "file:test";</style></svg>`, .Unsupported},
		{ROOT + `<style>g{fill:URL( "file:test" )}</style></svg>`, .Unsupported},
		{ROOT + `<style>g{fill:u\72l(file:test)}</style></svg>`, .Unsupported},
		{ROOT + `<style>g{fill:u&#114;l(file:test)}</style></svg>`, .Unsupported},
		{ROOT + `<g title="&custom;"/></svg>`, .Unsupported},
		{ROOT + `<g title="&amp; &lt; &gt; &quot; &apos;"/></svg>`, .None},
		{ROOT + `<use id="cycle" href="#cycle"/></svg>`, .Unsupported},
		{ROOT + `<g xmlns:x="urn:q" x:id="r"><use href="#r"/></g></svg>`, .Unsupported},
		{ROOT + `<use xmlns:x="urn:q" x:href="#r"/></svg>`, .None},
		{ROOT + `<metadata xmlns:sodipodi="urn:s" xmlns:rdf="urn:r"><sodipodi:namedview/><rdf:RDF/></metadata></svg>`, .None},
	}) {
		testing.expectf(t, check(transmute([]u8)c.xml) == c.want, "%q expected %v, got %v", c.xml, c.want, check(transmute([]u8)c.xml))
	}

	for namespace in ([?]string{"http://www.w3.org/1999/xlink", "urn:other"}) {
		for attr in ([?]string{"x:href", "X:HREF", "x:src", "x:base", "x:onload"}) {
			doc := fmt.tprintf(`%s<use xmlns:x="%s" xmlns:X="%s" %s="file:local"/></svg>`, ROOT, namespace, namespace, attr)
			testing.expect(t, check(transmute([]u8)doc) == .Unsupported, "prefixed reference or event attribute must be refused")
		}
	}
	for namespace in ([?]string{"http://www.w3.org/2000/svg", "http://purl.org/dc/elements/1.1/"}) {
		for element in ([?]string{"dc:image", "dc:script", "dc:rect", "dc:use", "svg:rect"}) {
			doc := fmt.tprintf(`%s<%s xmlns:dc="%s" xmlns:svg="%s"/></svg>`, ROOT, element, namespace, namespace)
			testing.expect(t, check(transmute([]u8)doc) == .Unsupported, "unknown prefixed elements must be refused")
		}
	}
}

@(test)
markup_limits :: proc(t: ^testing.T) {
	big, err := make([]u8, MAX_BYTES+1, context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	testing.expect_value(t, check(big), container.Error.Too_Large)

	limits := [?]struct{count: int, item, close: string, want: container.Error}{
		{64,"<g>","</g>",.Too_Large}, {20000,"<g/>","",.Too_Large},
		{257,`<use href="#r"/>`,"",.Unsupported},
	}
	for limit in limits {
		size := len(ROOT) + limit.count*(len(limit.item)+len(limit.close)) + len("</svg>")
		buf, aerr := make([]u8, size, context.temp_allocator)
		if !testing.expect(t, aerr == nil) {return}
		at := copy(buf, ROOT)
		for _ in 0..<limit.count {at += copy(buf[at:], limit.item)}
		for _ in 0..<limit.count {at += copy(buf[at:], limit.close)}
		copy(buf[at:], "</svg>")
		testing.expect_value(t, check(buf), limit.want)
	}
}
