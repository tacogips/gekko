#+build darwin
#+test
package gekko_text

// Deterministic ranking tests and native checks of numeric weight matching on
// the system UI font, the variable font every macOS install provides.

import "core:math"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"
import NS "core:sys/darwin/Foundation"

@(test)
weight_tables_traits_and_axes_reject_adversarial_values :: proc(tt: ^testing.T) {
	_, short := os2_weight([]u8{0, 0, 0, 0, 1})
	testing.expect(tt, !short)
	value, ok := os2_weight([]u8{0, 0, 0, 0, 0x02, 0xBC})
	testing.expect(tt, ok && value == 700)
	for bad in ([][2]u8{{0, 0}, {0x03, 0xE9}, {0xFF, 0xFF}}) {
		table := [6]u8{0, 0, 0, 0, bad[0], bad[1]}
		_, accepted := os2_weight(table[:])
		testing.expect(tt, !accepted)
	}
	for item in ([][2]f64{{-1, 100}, {-0.8, 100}, {0, 400}, {0.23, 500}, {0.4, 700}, {0.62, 900}, {1, 900}}) {
		got, known := trait_weight(item[0])
		testing.expect(tt, known)
		testing.expect(tt, abs(got - item[1]) < 1e-9)
	}
	between, _ := trait_weight(-0.2)
	testing.expect(tt, between > 300 && between < 400)
	nan := f64(math.nan_f32())
	_, nan_trait := trait_weight(nan)
	testing.expect(tt, !nan_trait)

	testing.expect(tt, valid_wght_axis(100, 400, 900))
	testing.expect(tt, valid_wght_axis(300, 300, 700))
	for bad in ([][3]f64{{900, 400, 100}, {0.48, 1, 3.2}, {100, 950, 900}, {100, 400, 1001}, {nan, 400, 900}, {100, nan, 900}, {100, 400, nan}}) {
		testing.expect(tt, !valid_wght_axis(bad[0], bad[1], bad[2]))
	}
}

// ranked builds a static candidate as rank_of would.
ranked :: proc(wanted, supported: f64, name: string, slant_miss := false, weighted := true, width: f64 = 0) -> (rank: Font_Rank) {
	rank.slant_miss, rank.weighted, rank.width = slant_miss, weighted, width
	if weighted {
		rank.supported, rank.distance = supported, abs(supported - wanted)
	}
	rank.name_len = copy(rank.name[:], name)
	return
}

winner :: proc(candidates: []Font_Rank) -> string {
	best := 0
	for index in 1 ..< len(candidates) {
		if rank_better(&candidates[index], &candidates[best]) {
			best = index
		}
	}
	return string(candidates[best].name[:candidates[best].name_len])
}

@(test)
ranking_orders_slant_distance_lower_weight_width_and_name :: proc(tt: ^testing.T) {
	// Every rotation of an unordered candidate set picks the same face.
	set := [?]Font_Rank {
		ranked(550, 700, "bold"),
		ranked(550, 400, "b-regular"),
		ranked(550, 400, "a-condensed", width = 0.2),
		ranked(550, 400, "a-regular"),
		ranked(550, 550, "italic", slant_miss = true),
		ranked(550, 0, "unknown", weighted = false),
	}
	for _ in 0 ..< len(set) {
		testing.expect_value(tt, winner(set[:]), "a-regular")
		first := set[0]
		copy(set[:], set[1:])
		set[len(set) - 1] = first
	}
	above := [?]Font_Rank{ranked(550.5, 400, "r"), ranked(550.5, 700, "b")}
	testing.expect_value(tt, winner(above[:]), "b")
	single := [?]Font_Rank{ranked(900, 100, "only")}
	testing.expect_value(tt, winner(single[:]), "only")
	// Without italic faces the available slant is still ranked by weight.
	missing := [?]Font_Rank{ranked(700, 400, "r", slant_miss = true), ranked(700, 700, "b", slant_miss = true)}
	testing.expect_value(tt, winner(missing[:]), "b")
	// Unknown weights never replace the base.
	unknown := [?]Font_Rank{ranked(700, 0, "z-base", weighted = false), ranked(700, 0, "a", weighted = false)}
	testing.expect_value(tt, winner(unknown[:]), "z-base")
}

// The reference builds the varied descriptor directly and reads Core Text's
// coordinate independently of the matcher's axis reader.
@(private = "file")
observed_system_coordinate :: proc(font: CT.FontRef) -> f64 {
	value: f64 = 400
	variation := CT.FontCopyVariation(font)
	if variation == nil {
		return value
	}
	defer release(rawptr(variation))
	tag := i64(0x77676874)
	key := CF.NumberCreate(nil, .SInt64Type, &tag)
	if key == nil {
		return value
	}
	defer release(rawptr(key))
	if number := CF.DictionaryGetValue(variation, rawptr(key)); number != nil {
		CF.NumberGetValue(CF.NumberRef(number), .Float64Type, &value)
	}
	return value
}

@(private = "file")
reference_system_coordinate :: proc(tt: ^testing.T, base: CT.FontRef, weight: f64) -> f64 {
	descriptor := CT.FontCopyFontDescriptor(base)
	if !testing.expect(tt, descriptor != nil) {return 0}
	defer release(rawptr(descriptor))
	tag := i64(0x77676874)
	key := CF.NumberCreate(nil, .SInt64Type, &tag)
	if !testing.expect(tt, key != nil) {return 0}
	defer release(rawptr(key))
	varied := CT.FontDescriptorCreateCopyWithVariation(descriptor, key, CG.Float(weight))
	if !testing.expect(tt, varied != nil) {return 0}
	defer release(rawptr(varied))
	font := CT.FontCreateCopyWithAttributes(base, 16, nil, varied)
	if !testing.expect(tt, font != nil) {return 0}
	defer release(rawptr(font))
	return observed_system_coordinate(font)
}

@(test)
system_font_receives_numeric_coordinates :: proc(tt: ^testing.T) {
	NS.scoped_autoreleasepool()
	base := CT.FontCreateUIFontForLanguage(.System, 16, nil)
	if !testing.expect(tt, base != nil) {return}
	defer release(rawptr(base))
	weights := [?]f32{100, 250, 450.25, 450.75, 650, 900}
	seen: [len(weights)]f64
	for weight, index in weights {
		for italic in ([?]bool{false, true}) {
			font, err := font_match(base, 16, weight, italic)
			if !testing.expect_value(tt, err, Error.None) {continue}
			defer release(rawptr(font))
			got := observed_system_coordinate(font)
			want := reference_system_coordinate(tt, base, f64(weight))
			testing.expectf(tt, abs(got - want) < 0.01, "weight %v italic %v: coordinate %v, reference %v", weight, italic, got, want)
			testing.expect_value(tt, transmute(u32)(CT.FontGetSymbolicTraits(font)) & 1 != 0, italic)
			if !italic {
				seen[index] = got
			}
		}
	}
	for index in 1 ..< len(seen) {
		testing.expectf(tt, seen[index] > seen[index - 1], "coordinates must stay distinct and ordered: %v", seen)
	}
	// Regular and bold keep the trait-derived PostScript names.
	for italic in ([?]bool{false, true}) {
		for bold in ([?]bool{false, true}) {
			traits: CT.FontSymbolicTraits = {.Italic} if italic else {}
			if bold {traits |= {.Bold}}
			reference := CT.FontCreateCopyWithSymbolicTraits(base, 16, nil, traits, {.Italic, .Bold})
			if !testing.expect(tt, reference != nil) {continue}
			defer release(rawptr(reference))
			font, err := font_match(base, 16, 700 if bold else 400, italic)
			if !testing.expect_value(tt, err, Error.None) {continue}
			defer release(rawptr(font))
			want := CT.FontCopyPostScriptName(reference)
			defer release(rawptr(want))
			got := CT.FontCopyPostScriptName(font)
			defer release(rawptr(got))
			if testing.expect(tt, want != nil && got != nil) {
				testing.expectf(tt, bool(CF.Equal(CF.TypeRef(want), CF.TypeRef(got))), "bold %v italic %v selected another face", bold, italic)
			}
		}
	}
}

@(test)
numeric_font_rejects_bad_arguments :: proc(tt: ^testing.T) {
	NS.scoped_autoreleasepool()
	base := CT.FontCreateUIFontForLanguage(.System, 16, nil)
	if !testing.expect(tt, base != nil) {return}
	defer release(rawptr(base))
	for weight in ([?]f32{math.nan_f32(), math.inf_f32(1), math.inf_f32(-1), 0, 1001}) {
		font, err := font_match(base, 16, weight, false)
		defer release(rawptr(font))
		testing.expect(tt, font == nil)
		testing.expect_value(tt, err, Error.Bad_Input)
	}
	for size in ([?]f64{math.nan_f64(), math.inf_f64(1), 0, -1, MAX_FONT_SIZE + 1}) {
		font, err := font_match(base, size, 400, false)
		defer release(rawptr(font))
		testing.expect(tt, font == nil)
		testing.expect_value(tt, err, Error.Bad_Size)
	}
	font, err := font_match(nil, 16, 400, false)
	defer release(rawptr(font))
	testing.expect(tt, font == nil)
	testing.expect_value(tt, err, Error.Bad_Input)
}

when TEXT_COUNT_WORK {
	@(private = "file")
	expect_match_references_balance :: proc(tt: ^testing.T, base: CT.FontRef, family: string, weights: []f32) {
		for weight in weights {
			for italic in ([?]bool{false, true}) {
				made, released := font_cf_creates, font_cf_releases
				font, err := font_match(base, 16, weight, italic)
				if !testing.expectf(tt, err == .None && font != nil, "%q weight %v italic %v: %v", family, weight, italic, err) {return}
				testing.expectf(tt, font_cf_creates - made == font_cf_releases - released + 1,
					"%q weight %v italic %v: created %v, released %v with one font outstanding",
					family, weight, italic, font_cf_creates - made, font_cf_releases - released)
				font_cf_release(font)
				testing.expect_value(tt, font_cf_creates - made, font_cf_releases - released)
			}
		}
	}

	@(test)
	numeric_font_references_balance :: proc(tt: ^testing.T) {
		NS.scoped_autoreleasepool()
		for family in ([?]string{"", "Menlo"}) {
			base, err := font_base(family, 16)
			if !testing.expect_value(tt, err, Error.None) {return}
			defer font_cf_release(base)
			axis := wght_axis(base)
			testing.expect_value(tt, axis.ok, family == "")
			font_cf_release(axis.key)
			weights := [?]f32{1, 100, 200, 300, 350, 400, 450, 500, 600, 650, 700, 800, 900, 1000}
			expect_match_references_balance(tt, base, family, weights[:])
		}

		families, err := font_families()
		if !testing.expect_value(tt, err, Error.None) {return}
		defer {
			for family in families {
				if len(family) > 0 {delete(family)}
			}
			delete(families)
		}
		testing.expect(tt, len(families) > 0)
		weights := [?]f32{100, 400, 650, 900}
		for family in families {
			base, status := font_base(family, 16)
			if !testing.expectf(tt, status == .None && base != nil, "base font for %q: %v", family, status) {return}
			defer font_cf_release(base)
			expect_match_references_balance(tt, base, family, weights[:])
		}
	}
}
