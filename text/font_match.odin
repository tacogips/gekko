#+build darwin
package gekko_text

import CF "core:sys/darwin/CoreFoundation"
import CT "core:sys/darwin/CoreText"
import CG "core:sys/darwin/CoreGraphics"

@(private)
WGHT_TAG :: i64(0x77676874)
@(private)
OS2_TAG :: u32(0x4F532F32)

// ---------------------------------------------------------------------------
// Pure decisions

// os2_weight reads usWeightClass (big-endian at byte 4). Only 1 through 1000
// is accepted.
@(private)
os2_weight :: proc(table: []u8) -> (f64, bool) {
	if len(table) < 6 {
		return 0, false
	}
	value := int(table[4]) << 8 | int(table[5])
	if value < 1 || value > 1000 {
		return 0, false
	}
	return f64(value), true
}

// trait_weight estimates a weight from the CoreText weight trait by linear
// interpolation between the platform anchors. It is an approximation.
@(private)
trait_weight :: proc(trait: f64) -> (f64, bool) {
	if trait != trait {
		return 0, false
	}
	anchors := [9]f64{-0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62}
	if trait <= anchors[0] {
		return 100, true
	}
	for index in 1 ..< len(anchors) {
		if trait <= anchors[index] {
			part := (trait - anchors[index - 1]) / (anchors[index] - anchors[index - 1])
			return f64(index) * 100 + part * 100, true
		}
	}
	return 900, true
}

// valid_wght_axis accepts only an interval in OpenType weight units. NaN fails
// every comparison.
@(private)
valid_wght_axis :: proc(lo, def, hi: f64) -> bool {
	return lo >= 1 && hi <= 1000 && lo <= def && def <= hi
}

@(private)
Font_Rank :: struct {
	slant_miss, weighted: bool,
	distance, supported:  f64,
	width:                f64, // absolute width trait, zero is normal
	offset:               f64, // distance of the present coordinate from the supported one
	name:                 [256]u8,
	name_len:             int,
}

// rank_better is a strict order: slant, usable weight, distance, lower
// supported weight, normal width, nearest present instance, PostScript name.
// lifetime: the callers own both ranks for the comparison.
@(private)
rank_better :: proc(a, b: ^Font_Rank) -> bool {
	if a.slant_miss != b.slant_miss {
		return !a.slant_miss
	}
	if a.weighted != b.weighted {
		return a.weighted
	}
	if !a.weighted {
		return false
	}
	if a.distance != b.distance {
		return a.distance < b.distance
	}
	if a.supported != b.supported {
		return a.supported < b.supported
	}
	if a.width != b.width {
		return a.width < b.width
	}
	if a.offset != b.offset {
		return a.offset < b.offset
	}
	return string(a.name[:a.name_len]) < string(b.name[:b.name_len])
}

// ---------------------------------------------------------------------------
// Native observations

@(private)
Wght_Axis :: struct {
	key:         CF.NumberRef, // lifetime: the caller owns and releases this CFNumber
	lo, def, hi: f64,
	ok:          bool,
}

// Validate all advertised axes, as face_identity already does. Previously a
// usable wght entry could be accepted even if a different axis was malformed.
@(private)
wght_axis :: proc(font: CT.FontRef) -> Wght_Axis {
	set, ok := font_axes(font)
	if !ok {
		return {}
	}
	for item in set.items[:set.count] {
		if item.id != WGHT_TAG {
			continue
		}
		if !valid_wght_axis(item.lo, item.def, item.hi) {
			return {}
		}
		tag := WGHT_TAG
		key := font_cf_made(CF.NumberCreate(nil, .SInt64Type, &tag))
		if key == nil {
			return {}
		}
		return {key, item.lo, item.def, item.hi, true}
	}
	return {}
}

// The present coordinate. CoreText may omit a coordinate at its default.
@(private)
wght_current :: proc(font: CT.FontRef, axis: Wght_Axis) -> f64 {
	variation := font_cf_made(CT.FontCopyVariation(font))
	if variation == nil {
		return axis.def
	}
	defer font_cf_release(variation)
	// lifetime: variation retains its borrowed coordinate through number_f64.
	value, ok := number_f64(CF.DictionaryGetValue(variation, rawptr(axis.key)))
	return value if ok else axis.def
}

@(private)
static_weight :: proc(font: CT.FontRef, traits: CF.DictionaryRef) -> (f64, bool) {
	if data := font_cf_made(CT.FontCopyTable(font, CT.FontTableTag(OS2_TAG), {})); data != nil {
		defer font_cf_release(data)
		// lifetime: data owns the bytes through os2_weight.
		length := int(CF.DataGetLength(data))
		bytes := ([^]u8)(CF.DataGetBytePtr(data))
		if length > 0 && bytes != nil {
			if value, ok := os2_weight(bytes[:length]); ok {
				return value, true
			}
		}
	}
	if traits != nil {
		if trait, ok := number_f64(CF.DictionaryGetValue(traits, rawptr(CT.kFontWeightTrait))); ok {
			return trait_weight(trait)
		}
	}
	return 0, false
}

@(private)
in_family :: proc(font: CT.FontRef, family: CF.StringRef) -> bool {
	name := font_cf_made(CT.FontCopyFamilyName(font))
	if name == nil {
		return false
	}
	defer font_cf_release(name)
	return bool(CF.Equal(CF.TypeRef(name), CF.TypeRef(family)))
}

@(private)
font_slant :: proc(font: CT.FontRef) -> bool {
	// The pinned compiler cannot lower 'in' on this returned bit set in release builds.
	return transmute(u32)(CT.FontGetSymbolicTraits(font)) & (1 << u32(CT.FontSymbolicTrait.Italic)) != 0
}

@(private)
rank_of :: proc(font: CT.FontRef, weight: f64, italic: bool) -> (rank: Font_Rank) {
	rank.slant_miss = font_slant(font) != italic
	traits := font_cf_made(CT.FontCopyTraits(font))
	defer font_cf_release(traits)
	if traits != nil {
		if width, ok := number_f64(CF.DictionaryGetValue(traits, rawptr(CT.kFontWidthTrait))); ok && width == width {
			rank.width = abs(width)
		}
	}
	axis := wght_axis(font)
	defer font_cf_release(axis.key)
	if axis.ok {
		rank.weighted = true
		rank.supported = clamp(weight, axis.lo, axis.hi)
		rank.offset = abs(wght_current(font, axis) - rank.supported)
	} else {
		rank.supported, rank.weighted = static_weight(font, traits)
	}
	if rank.weighted {
		rank.distance = abs(rank.supported - weight)
	}
	if name := font_cf_made(CT.FontCopyPostScriptName(font)); name != nil {
		defer font_cf_release(name)
		used: CF.Index
		count := CF.StringGetLength(name)
		CF.StringGetBytes(name, {0, count}, CF.StringEncoding(0x08000100), 0, false, &rank.name[0], CF.Index(len(rank.name)), &used)
		rank.name_len = clamp(int(used), 0, len(rank.name))
	}
	return
}

@(private)
Font_Choice :: struct {
	font: CT.FontRef, // lifetime: choice owns the selected candidate
	rank: Font_Rank,
}

// lifetime: the caller owns choice and family through this call.
// offer_font consumes one owned candidate. It is kept only when it belongs to
// the family and strictly improves on the winner.
@(private)
offer_font :: proc(choice: ^Font_Choice, font: CT.FontRef, family: CF.StringRef, weight: f64, italic: bool) {
	if font == nil {
		return
	}
	if !in_family(font, family) {
		font_cf_release(font)
		return
	}
	rank := rank_of(font, weight, italic)
	if choice.font == nil || rank_better(&rank, &choice.rank) {
		font_cf_release(choice.font)
		choice.font, choice.rank = font, rank
		return
	}
	font_cf_release(font)
}

// lifetime: the caller owns choice and family through this call.
@(private)
offer_family :: proc(choice: ^Font_Choice, family: CF.StringRef, size: CG.Float, weight: f64, italic: bool) -> Error {
	keys := [1]rawptr{rawptr(CT.kFontFamilyNameAttribute)}
	values := [1]rawptr{rawptr(family)}
	dict := font_cf_made(CF.DictionaryCreate(nil, &keys[0], &values[0], 1, &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks))
	if dict == nil {
		return .Native
	}
	defer font_cf_release(dict)
	descriptor := font_cf_made(CT.FontDescriptorCreateWithAttributes(dict))
	if descriptor == nil {
		return .Native
	}
	defer font_cf_release(descriptor)
	// No match is a missing capability, not an error.
	matches := font_cf_made(CT.FontDescriptorCreateMatchingFontDescriptors(descriptor, nil))
	if matches == nil {
		return .None
	}
	defer font_cf_release(matches)
	count := int(CF.ArrayGetCount(matches))
	for index in 0 ..< max(count, 0) {
		// lifetime: matches owns the descriptor through font creation.
		member := CF.ArrayGetValueAtIndex(matches, CF.Index(index))
		if member == nil {
			continue
		}
		font := font_cf_made(CT.FontCreateWithFontDescriptor(auto_cast member, size, nil))
		offer_font(choice, font, family, weight, italic)
	}
	return .None
}

// lifetime: the caller owns choice and family through this call.
// apply_weight retunes the winner along its wght axis, preserving other axes.
// A result outside the family, with another slant or farther from the request
// than the winner is discarded.
@(private)
apply_weight :: proc(choice: ^Font_Choice, family: CF.StringRef, size: CG.Float, weight: f64) -> Error {
	axis := wght_axis(choice.font)
	defer font_cf_release(axis.key)
	if !axis.ok {
		return .None
	}
	target := clamp(weight, axis.lo, axis.hi)
	current := wght_current(choice.font, axis)
	if current == target {
		return .None
	}
	descriptor := font_cf_made(CT.FontCopyFontDescriptor(choice.font))
	if descriptor == nil {
		return .Native
	}
	defer font_cf_release(descriptor)
	varied := font_cf_made(CT.FontDescriptorCreateCopyWithVariation(descriptor, axis.key, CG.Float(target)))
	if varied == nil {
		return .Native
	}
	defer font_cf_release(varied)
	font := font_cf_made(CT.FontCreateCopyWithAttributes(choice.font, size, nil, varied))
	if font == nil {
		return .Native
	}
	if in_family(font, family) && font_slant(font) == font_slant(choice.font) && abs(wght_current(font, axis) - target) < abs(current - target) {
		font_cf_release(choice.font)
		choice.font = font
		return .None
	}
	font_cf_release(font)
	return .None
}

// font_match returns one owned font on success.
// lifetime: the caller owns base through the call.
font_match :: proc(base: CT.FontRef, size: f64, weight: f32, italic: bool) -> (CT.FontRef, Error) {
	if base == nil || !finite(f64(weight)) || weight < 1 || weight > 1000 {
		return nil, .Bad_Input
	}
	if !finite(size) || !(size > 0) || size > MAX_FONT_SIZE {
		return nil, .Bad_Size
	}
	wanted := f64(weight)
	points := CG.Float(size)
	sized := font_cf_made(CT.FontCreateCopyWithAttributes(base, points, nil, nil))
	if sized == nil {
		return nil, .Native
	}
	family := font_cf_made(CT.FontCopyFamilyName(sized))
	if family == nil {
		font_cf_release(sized)
		return nil, .Native
	}
	defer font_cf_release(family)
	slant: CT.FontSymbolicTraits = {.Italic} if italic else {}
	// Derived before the base is offered, which may release it.
	slanted := font_cf_made(CT.FontCreateCopyWithSymbolicTraits(sized, points, nil, slant, {.Italic}))
	bolded := font_cf_made(CT.FontCreateCopyWithSymbolicTraits(sized, points, nil, slant | {.Bold}, {.Italic, .Bold}))
	choice: Font_Choice
	offer_font(&choice, sized, family, wanted, italic)
	offer_font(&choice, slanted, family, wanted, italic)
	offer_font(&choice, bolded, family, wanted, italic)
	err := offer_family(&choice, family, points, wanted, italic)
	if err == .None && choice.font != nil {
		err = apply_weight(&choice, family, points, wanted)
	}
	if err == .None && choice.font == nil {
		err = .Native
	}
	if err != .None {
		font_cf_release(choice.font)
		return nil, err
	}
	return choice.font, .None
}
