#+build darwin
package gekko_text

import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Weight asks Core Text for the nearest upright face in the resolved family.
Weight :: enum u8 {Regular, Medium, Semibold, Bold}

@(private)
WEIGHT_TRAIT := [Weight]f64{.Regular = 0, .Medium = 0.23, .Semibold = 0.3, .Bold = 0.4}

@(private)
font_dictionary :: proc(keys, values: []rawptr) -> CF.DictionaryRef {
	return CF.DictionaryCreate(nil, raw_data(keys), raw_data(values), CF.Index(len(keys)),
		&CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
}

@(private)
create_font :: proc(family: string, size: f64, weight: Weight) -> CT.FontRef {
	base := create_regular_font(family, size) // lifetime: owns +1 until returned or replaced.
	if base == nil || weight == .Regular {
		return base
	}
	weighted, ok := weighted_font(base, size, weight, family == "")
	if !ok {
		release(rawptr(base))
		return nil
	}
	if weighted == nil {
		return base
	}
	release(rawptr(base))
	return weighted
}

// A nil face with ok set means the descriptor resolved outside the family.
@(private)
weighted_font :: proc(base: CT.FontRef, size: f64, weight: Weight, system: bool) -> (CT.FontRef, bool) {
	family := CT.FontCopyFamilyName(base)
	if family == nil {return nil, false}
	defer release(rawptr(family))

	trait := WEIGHT_TRAIT[weight]
	number := CF.NumberCreate(nil, .Float64Type, &trait)
	if number == nil {return nil, false}
	defer release(rawptr(number))
	trait_keys := [1]rawptr{rawptr(CT.kFontWeightTrait)}
	trait_values := [1]rawptr{rawptr(number)}
	traits := font_dictionary(trait_keys[:], trait_values[:])
	if traits == nil {return nil, false}
	defer release(rawptr(traits))

	keys := [2]rawptr{rawptr(CT.kFontTraitsAttribute), rawptr(CT.kFontFamilyNameAttribute)}
	values := [2]rawptr{rawptr(traits), rawptr(family)}
	count := 1 if system else 2
	attributes := font_dictionary(keys[:count], values[:count])
	if attributes == nil {return nil, false}
	defer release(rawptr(attributes))

	descriptor: CT.FontDescriptorRef
	if system {
		original := CT.FontCopyFontDescriptor(base)
		if original == nil {return nil, false}
		descriptor = CT.FontDescriptorCreateCopyWithAttributes(original, attributes)
		release(rawptr(original))
	} else {
		descriptor = CT.FontDescriptorCreateWithAttributes(attributes)
	}
	if descriptor == nil {return nil, false}
	defer release(rawptr(descriptor))

	font := CT.FontCreateWithFontDescriptor(descriptor, CG.Float(size), nil)
	if font == nil {return nil, false}
	resolved := CT.FontCopyFamilyName(font)
	if resolved == nil {
		release(rawptr(font))
		return nil, false
	}
	defer release(rawptr(resolved))
	if !bool(CF.Equal(rawptr(resolved), rawptr(family))) {
		release(rawptr(font))
		return nil, true
	}
	return font, true
}

@(private)
resolved_weight :: proc(font: CT.FontRef) -> Weight {
	traits := CT.FontCopyTraits(font)
	if traits == nil {return .Regular}
	defer release(rawptr(traits))
	// lifetime: the traits dictionary owns the borrowed number until release.
	number := CF.DictionaryGetValue(traits, rawptr(CT.kFontWeightTrait))
	value: f64
	if number == nil || CF.GetTypeID(number) != CF.NumberGetTypeID() ||
	   !bool(CF.NumberGetValue(CF.NumberRef(number), .Float64Type, &value)) {
		return .Regular
	}
	switch {
	case value < 0.115: return .Regular
	case value < 0.265: return .Medium
	case value < 0.35: return .Semibold
	}
	return .Bold
}
