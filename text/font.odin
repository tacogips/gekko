#+build darwin
package gekko_text

// One resolved font for many lines, so that shaping or measuring does not build a
// font each time.

import "base:runtime"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Work counters for the cost tests. Compiled out unless TEXT_COUNT_WORK is set.
TEXT_COUNT_WORK :: #config(TEXT_COUNT_WORK, false)
when TEXT_COUNT_WORK {
	@(private) work_fonts: int // fonts created
	@(private) work_probes: int // prefixes measured
	@(private) work_windows: int // windows shaped by fit
}


// These counters account for Core Text objects in the base constructor and numeric font APIs.
// They are thread-local because each call creates and releases synchronously.
when TEXT_COUNT_WORK {
	@(private, thread_local) font_cf_creates: int
	@(private, thread_local) font_cf_releases: int
}

@(private)
font_cf_made :: proc(object: $T) -> T {
	when TEXT_COUNT_WORK {
		if object != nil {
			font_cf_creates += 1
		}
	}
	return object
}

@(private)
font_cf_release :: proc(object: $T) {
	if object != nil {
		when TEXT_COUNT_WORK {
			font_cf_releases += 1
		}
		CF.Release(CF.TypeRef(object))
	}
}

// Resolve a borrowed family name and size through Core Text. An empty family
// selects the system UI font. The caller owns one reference on .None and
// releases it with CF.Release. On error the font is nil.
font_base :: proc(family: string, size: f64) -> (CT.FontRef, Error) {
	when TEXT_COUNT_WORK {
		work_fonts += 1
	}
	if len(family) == 0 {
		font := font_cf_made(CT.FontCreateUIFontForLanguage(.System, CG.Float(size), nil))
		return font, .None if font != nil else .Native
	}
	fam := font_cf_made(cf_string_from_utf8(family))
	if fam == nil {
		return nil, .Native
	}
	defer font_cf_release(fam)
	keys := [1]rawptr{rawptr(CT.kFontFamilyNameAttribute)}
	vals := [1]rawptr{rawptr(fam)}
	dict := font_cf_made(font_dictionary(keys[:], vals[:]))
	if dict == nil {
		return nil, .Native
	}
	defer font_cf_release(dict)
	desc := font_cf_made(CT.FontDescriptorCreateWithAttributes(dict))
	if desc == nil {
		return nil, .Native
	}
	defer font_cf_release(desc)
	font := font_cf_made(CT.FontCreateWithFontDescriptor(desc, CG.Float(size), nil))
	return font, .None if font != nil else .Native
}

// One resolved font for many lines. Keep it at a stable address; release with font_destroy.
Font :: struct {
	allocator: runtime.Allocator,
	family:    string, // owned; what Core Text resolved
	size:      f64,
	ref:       CT.FontRef,
	ready:     bool,
	weight:    Weight,
}

// An empty family selects the system UI font. On error the record is zero and
// nothing is retained.
font_init :: proc(font: ^Font, family: string, size_pt: f64, allocator := context.allocator, weight := Weight.Regular) -> (err: Error) {
	if font == nil {
		return .Bad_Input
	}
	font^ = {}
	if weight > .Bold {return .Bad_Input}
	if !finite(size_pt) || !(size_pt > 0) || size_pt > MAX_FONT_SIZE {
		return .Bad_Size
	}
	if len(family) > MAX_FAMILY_BYTES {
		return .Too_Large
	}
	if !utf8_strict_valid(family) {
		return .Invalid_UTF8
	}
	font.allocator = allocator
	font.size = size_pt
	defer if err != .None {
		font_destroy(font)
	}
	font.ref = create_font(family, size_pt, weight)
	if font.ref == nil {
		return .Native
	}
	if weight != .Regular {font.weight = resolved_weight(font.ref)}
	fam := CT.FontCopyFamilyName(font.ref)
	if fam == nil {
		return .Native
	}
	defer release(rawptr(fam))
	font.family = cf_to_string(fam, allocator) or_return
	font.ready = true
	return .None
}

// Safe on a zero record, after a failed font_init and twice.
font_destroy :: proc(font: ^Font) {
	if font == nil {
		return
	}
	release(rawptr(font.ref))
	if len(font.family) > 0 {
		delete(font.family, font.allocator)
	}
	font^ = {}
}

// Same result as line_init with the font's family and size. The line keeps its own
// reference to the font, so it stays valid after font_destroy.
line_init_font :: proc(line: ^Line, text: string, font: ^Font, allocator := context.allocator) -> (err: Error) {
	if line == nil {
		return .Bad_Input
	}
	line^ = {}
	if font == nil || !font.ready {
		return .Not_Ready
	}
	validate_line_text(text) or_return

	line.allocator = allocator
	line.size = font.size
	line.weight = font.weight
	defer if err != .None {
		line_destroy(line)
	}
	cloned, cerr := strings.clone(text, allocator)
	if cerr != nil {
		return .Allocation
	}
	line.text = cloned
	index_table_init(&line.table, line.text, allocator) or_return
	total16 := line.table.units[len(line.table.units) - 1]
	line.cf_string = cf_string_from_utf8(line.text)
	if line.cf_string == nil {
		return .Native
	}
	if int(CF.StringGetLength(line.cf_string)) != total16 {
		return .Inconsistent_Ranges
	}
	line.font = cast(CT.FontRef)CF.Retain(cast(CF.TypeRef)font.ref)
	family, ferr := strings.clone(font.family, allocator)
	if ferr != nil {
		return .Allocation
	}
	line.family = family
	line_shape(line, total16) or_return
	line.ready = true
	return .None
}

// The metrics of line_init without caret stops. Allocates nothing from Odin.
font_measure :: proc(font: ^Font, text: string) -> (metrics: Metrics, err: Error) {
	if font == nil || !font.ready {
		return {}, .Not_Ready
	}
	validate_line_text(text) or_return
	when TEXT_COUNT_WORK {
		work_probes += 1
	}
	// A borrowed font and a private CTLine; nothing here is owned by the caller.
	line := Line{font = font.ref, cf_string = cf_string_from_utf8(text)}
	if line.cf_string == nil {
		return {}, .Native
	}
	defer {
		release(rawptr(line.ct_line))
		release(rawptr(line.cf_string))
	}
	measure_shape(&line, int(CF.StringGetLength(line.cf_string))) or_return
	return line.metrics, .None
}
