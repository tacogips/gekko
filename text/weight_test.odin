#+build darwin
#+test
package gekko_text

import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
expected_font :: proc(family: string, weight: Weight) -> CT.FontRef {
	name: CF.StringRef
	base: CT.FontDescriptorRef
	if family == "" {
		ui := CT.FontCreateUIFontForLanguage(.System, 32, nil)
		if ui == nil {return nil}
		defer CF.Release(rawptr(ui))
		if weight == .Regular {return CT.FontRef(CF.Retain(rawptr(ui)))}
		base = CT.FontCopyFontDescriptor(ui)
		if base == nil {return nil}
	} else {
		name = cf_string_from_utf8(family)
		if name == nil {return nil}
	}
	defer release(rawptr(name))
	defer release(rawptr(base))

	weights := [?]f64{0, 0.23, 0.30, 0.40}
	request := weights[weight]
	number := CF.NumberCreate(nil, .Float64Type, &request)
	if number == nil {return nil}
	defer CF.Release(rawptr(number))
	weight_key, weight_value := rawptr(CT.kFontWeightTrait), rawptr(number)
	traits := CF.DictionaryCreate(nil, &weight_key, &weight_value, 1,
		&CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if traits == nil {return nil}
	defer CF.Release(rawptr(traits))
	keys := [2]rawptr{rawptr(CT.kFontTraitsAttribute), rawptr(CT.kFontFamilyNameAttribute)}
	vals := [2]rawptr{rawptr(traits), rawptr(name)}
	first, count := 0, 2
	if family == "" {count = 1}
	if family != "" && weight == .Regular {first,count = 1,1}
	dict := CF.DictionaryCreate(nil, &keys[first], &vals[first], CF.Index(count),
		&CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if dict == nil {return nil}
	defer CF.Release(rawptr(dict))
	descriptor := CT.FontDescriptorCreateCopyWithAttributes(base, dict) if family == "" else CT.FontDescriptorCreateWithAttributes(dict)
	if descriptor == nil {return nil}
	defer CF.Release(rawptr(descriptor))
	return CT.FontCreateWithFontDescriptor(descriptor, 32, nil)
}

@(test)
weight_faces :: proc(t: ^testing.T) {
	for family in ([?]string{"", "Helvetica Neue", "Helvetica", "Menlo", "Monaco"}) {
		last: f64
		for request in Weight {
			want := expected_font(family, request)
			if !testing.expect(t, want != nil) {return}
			defer CF.Release(rawptr(want))
			f: Font
			if !testing.expect_value(t,font_init(&f,family,32,weight=request),Error.None) {return}
			defer font_destroy(&f)
			got_name, want_name := CT.FontCopyPostScriptName(f.ref), CT.FontCopyPostScriptName(want)
			defer release(rawptr(got_name))
			defer release(rawptr(want_name))
			if !testing.expect(t, got_name != nil && want_name != nil) {return}
			testing.expectf(t, bool(CF.Equal(rawptr(got_name), rawptr(want_name))), "%q weight %v PostScript name", family, request)
			m := CF.UniChar('M')
			glyph: CG.Glyph
			if !testing.expect(t, bool(CT.FontGetGlyphsForCharacters(want,&m,&glyph,1))) {return}
			advance := CT.FontGetAdvancesForGlyphs(want,.Horizontal,&glyph,nil,1)
			metrics, err := font_measure(&f,"M")
			testing.expect_value(t, err, Error.None)
			testing.expectf(t, abs(metrics.advance-f64(advance)) < 0.001, "%q weight %v advance", family, request)
			if family == "" {
				testing.expect_value(t, f.weight, request)
				testing.expect(t, metrics.advance > last, "system font advance increases with weight")
			} else if family == "Monaco" {
				testing.expect_value(t, f.weight, Weight.Regular)
			} else if family == "Helvetica Neue" && request == .Semibold {
				testing.expect_value(t, f.weight, Weight.Medium)
			} else if family == "Helvetica" && request == .Medium {
				testing.expect_value(t, f.weight, Weight.Bold)
			}
			last = metrics.advance
		}
	}
	unknown: Font
	if testing.expect_value(t,font_init(&unknown,"Gekko-Nonexistent-Family",32,weight=.Bold),Error.None) {
		testing.expect_value(t, unknown.family, "Helvetica")
		testing.expect_value(t, unknown.weight, Weight.Bold)
		font_destroy(&unknown)
	}
}

@(test)
weight_measure_equals_draw :: proc(t: ^testing.T) {
	sample :: "MMMMM Gekko"
	ink: [Weight]int
	for weight in Weight {
		font: Font
		direct, from_font: Line
		if !testing.expect_value(t,font_init(&font,"",32,weight=weight),Error.None) {return}
		defer font_destroy(&font)
		if !testing.expect_value(t,line_init(&direct,sample,"",32,weight=weight),Error.None) {return}
		defer line_destroy(&direct)
		if !testing.expect_value(t,line_init_font(&from_font,sample,&font),Error.None) {return}
		defer line_destroy(&from_font)
		metrics, measure_err := font_measure(&font,sample)
		testing.expect_value(t, measure_err, Error.None)
		testing.expect(t, metrics == direct.metrics && from_font.metrics == direct.metrics && from_font.weight == direct.weight,
			"font measurement and drawing must use the requested weight")
		result, fit_err := fit(sample,&font,metrics.advance+1)
		testing.expect_value(t, fit_err, Error.None)
		testing.expect(t, result.whole && result.advance == direct.metrics.advance,
			"font measurement and drawing must use the requested weight")

		a, b: Bitmap
		if !testing.expect_value(t, rasterize(&a,&direct,{1,1,1,1},{1,1}), Error.None) {return}
		defer bitmap_destroy(&a)
		if !testing.expect_value(t, rasterize(&b,&from_font,{1,1,1,1},{1,1}), Error.None) {return}
		defer bitmap_destroy(&b)
		testing.expect(t, string(a.pixels) == string(b.pixels), "font measurement and drawing must use the requested weight")
		for i := 3; i < len(a.pixels); i += 4 {ink[weight] += int(a.pixels[i])}
		if weight == .Regular {
			implicit: Line
			if !testing.expect_value(t,line_init(&implicit,sample,"",32),Error.None) {return}
			defer line_destroy(&implicit)
			regular: Bitmap
			if !testing.expect_value(t,rasterize(&regular,&implicit,{1,1,1,1},{1,1}),Error.None) {return}
			defer bitmap_destroy(&regular)
			testing.expect(t, implicit.metrics == direct.metrics && string(regular.pixels) == string(a.pixels))
		}
	}
	testing.expect(t, ink[.Bold] > ink[.Regular], "bold has more ink")
	bad: Font
	testing.expect_value(t, font_init(&bad,"",32,weight=Weight(255)),Error.Bad_Input)
	unshaped: Line
	testing.expect_value(t, line_init(&unshaped,"x","",32,weight=Weight(255)),Error.Bad_Input)
}
