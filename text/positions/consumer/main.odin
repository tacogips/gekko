#+build darwin
package main

// Independent public-consumer regression suite for text/positions/design.md.
//
// Exercises gekko_text.caret_positions, gekko_text.line_init / line_stops, and
// the public Position_Collector operations from an external package (`package main`),
// comparing every stop against independent direct CTLineGetOffsetForStringIndex
// calls on the exact same CTLine and independent UTF-8 -> UTF-16 prefix tables.
//
// Prints exactly once, only after all assertions and memory checks pass:
//   POSITIONS_EQUIVALENT cases=N leaks=0 bad_frees=0
// Exit codes: 0 ok, 1 assertion/equivalence failure, 3 memory error.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"
import text "../.."

Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
	allocs:    int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
		f.allocs += 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

die :: proc(code: int, format: string, args: ..any) {
	fmt.eprintf(format, ..args)
	fmt.eprint("\n")
	os.exit(code)
}

check_mem :: proc(track: ^mem.Tracking_Allocator, label: string) {
	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaks != 0 || bad != 0 {
		die(3, "MEM_ERR case=%s leaks=%d bad_frees=%d", label, leaks, bad)
	}
}

cf_release :: proc(ref: rawptr) {
	if ref != nil {
		CF.Release(ref)
	}
}

make_cf_str :: proc(s: string) -> CF.StringRef {
	dummy: [1]u8
	ptr: ^CF.UInt8 = (^CF.UInt8)(&dummy[0])
	if len(s) > 0 {
		ptr = (^CF.UInt8)(raw_data(s))
	}
	return CF.StringCreateWithBytes(nil, ptr, CF.Index(len(s)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
}

make_font :: proc(family: string, size: f64) -> CT.FontRef {
	if len(family) == 0 {
		return CT.FontCreateUIFontForLanguage(.System, CG.Float(size), nil)
	}
	fam := make_cf_str(family)
	if fam == nil {
		return nil
	}
	defer cf_release(rawptr(fam))
	keys := [1]rawptr{rawptr(CT.kFontFamilyNameAttribute)}
	vals := [1]rawptr{rawptr(fam)}
	dict := CF.DictionaryCreate(
		nil,
		&keys[0],
		&vals[0],
		1,
		&CF.kTypeDictionaryKeyCallBacks,
		&CF.kTypeDictionaryValueCallBacks,
	)
	if dict == nil {
		return nil
	}
	defer cf_release(rawptr(dict))
	desc := CT.FontDescriptorCreateWithAttributes(dict)
	if desc == nil {
		return nil
	}
	defer cf_release(rawptr(desc))
	return CT.FontCreateWithFontDescriptor(desc, CG.Float(size), nil)
}

make_attr_str :: proc(s: string, font: CT.FontRef) -> CF.AttributedStringRef {
	cf := make_cf_str(s)
	if cf == nil {
		return nil
	}
	defer cf_release(rawptr(cf))
	m := CF.AttributedStringCreateMutable(nil, 0)
	if m == nil {
		return nil
	}
	defer cf_release(rawptr(m))
	CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
	n := CF.AttributedStringGetLength(m)
	if n > 0 && font != nil {
		CF.AttributedStringSetAttribute(m, CF.Range{0, n}, CT.kFontAttributeName, rawptr(font))
	}
	return CF.AttributedStringCreateCopy(nil, m)
}

make_ct_line :: proc(s: string, family := "", size := 16.0) -> (CT.LineRef, CT.FontRef) {
	font := make_font(family, size)
	if font == nil {
		return nil, nil
	}
	as := make_attr_str(s, font)
	if as == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	defer cf_release(rawptr(as))
	line := CT.LineCreateWithAttributedString(as)
	if line == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	return line, font
}

repeat_motif :: proc(motif: string, n: int, alloc := context.allocator) -> string {
	b := strings.builder_make(0, len(motif) * n, alloc)
	for _ in 0 ..< n {
		strings.write_string(&b, motif)
	}
	return strings.to_string(b)
}

// Independent UTF-8 byte offset for a UTF-16 unit boundary (never uses gekko_text.Index_Table).
independent_utf16_to_byte :: proc(s: string, target_u: int) -> (byte_off: int, ok: bool) {
	i := 0
	u := 0
	for i < len(s) {
		if u == target_u {
			return i, true
		}
		if u > target_u {
			return 0, false
		}
		r, w := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			return 0, false
		}
		u += 2 if r >= 0x10000 else 1
		i += w
	}
	if u == target_u {
		return i, true
	}
	return 0, false
}

// Compare every Stop returned by caret_positions against independent direct
// CT.LineGetOffsetForStringIndex calls on the exact same CTLine.
verify_ct_positions :: proc(
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	label: string,
	ct_line: CT.LineRef,
	units: []int,
) {
	rc_before := CF.GetRetainCount(CF.TypeRef(ct_line))
	stops, err := text.caret_positions(ct_line, units, alloc)
	rc_after := CF.GetRetainCount(CF.TypeRef(ct_line))
	if rc_before != rc_after {
		if stops != nil {
			delete(stops, alloc)
		}
		die(1, "RETAIN_COUNT_CHANGED case=%s before=%d after=%d", label, rc_before, rc_after)
	}
	if err != .None {
		if stops != nil {
			delete(stops, alloc)
		}
		die(1, "CALL_ERR case=%s err=%v", label, err)
	}
	if len(units) == 0 {
		if stops != nil {
			delete(stops, alloc)
			die(1, "EMPTY_NON_NIL case=%s", label)
		}
		check_mem(track, label)
		return
	}
	if len(stops) != len(units) {
		delete(stops, alloc)
		die(1, "LEN_MISMATCH case=%s got=%d want=%d", label, len(stops), len(units))
	}

	rng := CT.LineGetStringRange(ct_line)
	for u, i in units {
		sec: CG.Float = 0
		pri := CT.LineGetOffsetForStringIndex(ct_line, rng.location + CF.Index(u), &sec)
		wp, ws := f64(pri), f64(sec)
		whas := abs(ws - wp) > 1e-6
		st := stops[i]
		if st.byte_offset != 0 {
			delete(stops, alloc)
			die(1, "NONZERO_BYTE case=%s idx=%d got=%d", label, i, st.byte_offset)
		}
		if st.utf16_offset != u {
			delete(stops, alloc)
			die(1, "WRONG_INDEX case=%s idx=%d got=%d want=%d", label, i, st.utf16_offset, u)
		}
		if st.has_secondary != whas || transmute(u64)st.secondary != transmute(u64)ws {
			delete(stops, alloc)
			if whas && (!st.has_secondary || transmute(u64)st.secondary == transmute(u64)st.primary) {
				die(
					1,
					"LOST_SECONDARY case=%s idx=%d u=%d parent=%d got=(p=%v s=%v hs=%v) want=(p=%v s=%v hs=%v)",
					label, i, u, rng.location + CF.Index(u),
					st.primary, st.secondary, st.has_secondary, wp, ws, whas,
				)
			}
			die(
				1,
				"SECONDARY_MISMATCH case=%s idx=%d u=%d parent=%d got=(p=%v s=%v hs=%v) want=(p=%v s=%v hs=%v)",
				label, i, u, rng.location + CF.Index(u),
				st.primary, st.secondary, st.has_secondary, wp, ws, whas,
			)
		}
		if transmute(u64)st.primary != transmute(u64)wp {
			delete(stops, alloc)
			die(
				1,
				"PRIMARY_MISMATCH case=%s idx=%d u=%d parent=%d got=%v [0x%016x] want=%v [0x%016x]",
				label, i, u, rng.location + CF.Index(u),
				st.primary, transmute(u64)st.primary, wp, transmute(u64)wp,
			)
		}
	}

	delete(stops, alloc)
	check_mem(track, label)
}

// Compare integrated gekko_text.line_init / line_stops against direct CTLine
// calls and independent UTF-8 byte prefixes.
verify_integrated_line :: proc(
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	label: string,
	s: string,
	family := "",
	size := 16.0,
) {
	line: text.Line
	err := text.line_init(&line, s, family, size, alloc)
	if err == .Inconsistent_Ranges {
		text.line_destroy(&line)
		check_mem(track, label)
		return
	}
	if err != .None {
		text.line_destroy(&line)
		die(1, "LINE_INIT_ERR case=%s err=%v", label, err)
	}
	stops := text.line_stops(&line)
	if len(s) == 0 {
		if len(stops) != 1 || stops[0] != {} {
			text.line_destroy(&line)
			die(1, "EMPTY_LINE_STOPS_ERR case=%s len=%d", label, len(stops))
		}
		text.line_destroy(&line)
		check_mem(track, label)
		return
	}

	units_buf := make([]int, len(stops))
	for st, i in stops {
		units_buf[i] = st.utf16_offset
		want_b, ok_b := independent_utf16_to_byte(s, st.utf16_offset)
		if !ok_b || st.byte_offset != want_b {
			delete(units_buf)
			text.line_destroy(&line)
			die(1, "BYTE_OFFSET_MISMATCH case=%s idx=%d u=%d got_b=%d want_b=%d", label, i, st.utf16_offset, st.byte_offset, want_b)
		}
		sec: CG.Float = 0
		pri := CT.LineGetOffsetForStringIndex(line.ct_line, CF.Index(st.utf16_offset), &sec)
		wp, ws := f64(pri), f64(sec)
		whas := abs(ws - wp) > 1e-6
		if st.has_secondary != whas || transmute(u64)st.secondary != transmute(u64)ws {
			delete(units_buf)
			text.line_destroy(&line)
			if whas && (!st.has_secondary || transmute(u64)st.secondary == transmute(u64)st.primary) {
				die(1, "LOST_SECONDARY integrated case=%s idx=%d u=%d got=(%v,%v,%v) want=(%v,%v,%v)",
					label, i, st.utf16_offset, st.primary, st.secondary, st.has_secondary, wp, ws, whas)
			}
			die(1, "INTEGRATED_SECONDARY_MISMATCH case=%s idx=%d u=%d", label, i, st.utf16_offset)
		}
		if transmute(u64)st.primary != transmute(u64)wp {
			delete(units_buf)
			text.line_destroy(&line)
			die(1, "INTEGRATED_PRIMARY_MISMATCH case=%s idx=%d u=%d got=%v want=%v", label, i, st.utf16_offset, st.primary, wp)
		}
	}

	// Also verify public caret_positions on line.ct_line produces identical coordinates.
	pub_stops, perr := text.caret_positions(line.ct_line, units_buf, alloc)
	if perr != .None || len(pub_stops) != len(stops) {
		if pub_stops != nil {
			delete(pub_stops, alloc)
		}
		delete(units_buf)
		text.line_destroy(&line)
		die(1, "INTEGRATED_PUB_ERR case=%s err=%v", label, perr)
	}
	for i in 0 ..< len(stops) {
		if pub_stops[i].utf16_offset != stops[i].utf16_offset ||
		   transmute(u64)pub_stops[i].primary != transmute(u64)stops[i].primary ||
		   transmute(u64)pub_stops[i].secondary != transmute(u64)stops[i].secondary ||
		   pub_stops[i].has_secondary != stops[i].has_secondary {
			delete(pub_stops, alloc)
			delete(units_buf)
			text.line_destroy(&line)
			die(1, "INTEGRATED_PUB_MISMATCH case=%s idx=%d", label, i)
		}
	}
	delete(pub_stops, alloc)
	delete(units_buf)
	text.line_destroy(&line)
	check_mem(track, label)
}

att_ascent :: proc "c" (_: rawptr) -> CG.Float { return 14.0 }
att_descent :: proc "c" (_: rawptr) -> CG.Float { return 4.0 }
att_width :: proc "c" (_: rawptr) -> CG.Float { return 22.0 }

make_dense_units :: proc(span: int) -> []int {
	u := make([]int, span + 1)
	for i in 0 ..= span {
		u[i] = i
	}
	return u
}

make_sparse_units :: proc(span: int, stride: int, start: int) -> []int {
	list := make([dynamic]int)
	for i := start; i <= span; i += stride {
		append(&list, i)
	}
	if len(list) == 0 && span >= 0 {
		append(&list, 0)
	}
	out := make([]int, len(list))
	copy(out, list[:])
	delete(list)
	return out
}

// Verify poisoned stream and late failure behavior via public collector API,
// plus zero premature publication on failed line_init/caret_positions.
verify_collector_and_atomic_failure :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	// 1. Poisoned stream + late nonfinite direct lookup must return .Native and leave
	// no published output in a consumer wrapper.
	units := [?]int{1, 3}
	stops: [2]text.Stop
	c: text.Position_Collector
	if err := text.position_collector_init(&c, 5, 5, units[:], stops[:]); err != .None {
		die(1, "COLLECTOR_INIT_ERR err=%v", err)
	}
	// Push matching edges for u=1, then poison with out-of-range index 10.
	text.position_collector_push(&c, 6, true, 10.0)
	text.position_collector_push(&c, 5, false, 10.0)
	text.position_collector_push(&c, 10, true, 50.0)
	if !c.poisoned {
		die(1, "POISON_NOT_SET")
	}

	Ctx :: struct {
		calls: int,
	}
	late_fail :: proc(ctx: rawptr, idx: CF.Index) -> (f64, f64, bool) {
		st := (^Ctx)(ctx)
		st.calls += 1
		if idx == 6 {
			return 10.0, 10.0, true
		}
		if idx == 8 {
			return f64(0h7FF8000000000000), 30.0, true
		}
		die(1, "WRONG_INDEX late_fail parent=%d want=6_or_8", idx)
		return 0, 0, false
	}
	ctx := Ctx{}
	ferr := text.position_collector_finish(&c, &ctx, late_fail)
	if ferr != .Native {
		die(1, "LATE_FAIL_MISSED err=%v", ferr)
	}
	if ctx.calls != 2 {
		die(1, "POISON_DID_NOT_FALLBACK calls=%d want=2", ctx.calls)
	}

	// 2. Atomic publication on failed line_init (OOM during stops allocation):
	// line.stops MUST remain nil and line.ready MUST remain false on error.
	long_txt := repeat_motif("Atomic publication test line 0123456789! ", 2)
	defer delete(long_txt)
	succeeded := false
	for limit in 0 ..< 64 {
		fa := Fail_Alloc{backing = alloc, remaining = limit}
		falloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
		line: text.Line
		lerr := text.line_init(&line, long_txt, "", 16.0, falloc)
		if lerr == .None {
			text.line_destroy(&line)
			succeeded = true
		} else {
			if lerr != .Allocation {
				die(1, "OOM_WRONG_ERR limit=%d err=%v", limit, lerr)
			}
			if line.ready || text.line_stops(&line) != nil {
				die(1, "PREMATURE_PUBLICATION limit=%d ready=%v stops_non_nil=%v", limit, line.ready, text.line_stops(&line) != nil)
			}
		}
		check_mem(track, "oom_line_init")
		if succeeded {
			break
		}
	}
	if !succeeded {
		die(1, "OOM_NEVER_SUCCEEDED")
	}

	// 3. caret_positions OOM at allocation limit 0 and exact 1-allocation success at limit 1.
	ct_line, font := make_ct_line(long_txt)
	if ct_line == nil {
		die(1, "CT_LINE_CREATE_FAIL")
	}
	defer cf_release(rawptr(ct_line))
	defer cf_release(rawptr(font))
	dense := make_dense_units(int(CT.LineGetStringRange(ct_line).length))
	defer delete(dense)

	fa0 := Fail_Alloc{backing = alloc, remaining = 0}
	a0 := runtime.Allocator{procedure = fail_alloc_proc, data = &fa0}
	s0, e0 := text.caret_positions(ct_line, dense, a0)
	if e0 != .Allocation || s0 != nil {
		if s0 != nil {
			delete(s0, a0)
		}
		die(1, "PREMATURE_PUBLICATION caret_positions oom err=%v non_nil=%v", e0, s0 != nil)
	}
	check_mem(track, "oom_caret_positions_0")

	fa1 := Fail_Alloc{backing = alloc, remaining = 1}
	a1 := runtime.Allocator{procedure = fail_alloc_proc, data = &fa1}
	s1, e1 := text.caret_positions(ct_line, dense, a1)
	if e1 != .None || s1 == nil || fa1.allocs != 1 {
		if s1 != nil {
			delete(s1, a1)
		}
		die(1, "SCRATCH_ALLOC_UNEXPECTED err=%v allocs=%d", e1, fa1.allocs)
	}
	delete(s1, a1)
	check_mem(track, "oom_caret_positions_1")
}

verify_validation_matrix :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	// Nil line -> Bad_Input.
	s, err := text.caret_positions(nil, []int{0}, alloc)
	if err != .Bad_Input || s != nil {
		die(1, "VAL_NIL_LINE err=%v", err)
	}
	s, err = text.caret_positions(nil, nil, alloc)
	if err != .Bad_Input || s != nil {
		die(1, "VAL_NIL_LINE_EMPTY err=%v", err)
	}

	// Empty CTLine (real zero-length).
	ct_empty, f_empty := make_ct_line("")
	if ct_empty == nil {
		die(1, "VAL_EMPTY_CREATE")
	}
	defer cf_release(rawptr(ct_empty))
	defer cf_release(rawptr(f_empty))
	verify_ct_positions(track, alloc, "zero_len_empty_req", ct_empty, nil)
	verify_ct_positions(track, alloc, "zero_len_sole_stop", ct_empty, []int{0})
	s, err = text.caret_positions(ct_empty, []int{1}, alloc)
	if err != .Bad_Input || s != nil {
		die(1, "VAL_ZERO_LEN_OOB err=%v", err)
	}

	// Malformed requests on normal line.
	ct_line, font := make_ct_line("abcdef")
	if ct_line == nil {
		die(1, "VAL_NORM_CREATE")
	}
	defer cf_release(rawptr(ct_line))
	defer cf_release(rawptr(font))

	bad_cases := [?][]int {
		{-1},
		{0, -1},
		{2, 2},
		{3, 2},
		{0, 1, 7},
		{100},
	}
	for bc, idx in bad_cases {
		s, err = text.caret_positions(ct_line, bc, alloc)
		if err != .Bad_Input || s != nil {
			die(1, "VAL_BAD_CASE idx=%d err=%v non_nil=%v", idx, err, s != nil)
		}
	}
	// Empty request on valid non-empty line -> nil, .None.
	verify_ct_positions(track, alloc, "valid_empty_req", ct_line, nil)
	check_mem(track, "validation_matrix")
}

main :: proc() {
	base_alloc := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, base_alloc)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	cases := 0

	// 1. Validation matrix.
	verify_validation_matrix(&track, alloc)

	// 2. Named script/shaping matrix (short + long past threshold, dense + sparse + integrated).
	Named :: struct {
		name:   string,
		text:   string,
		family: string,
		rep:    int,
	}
	named := [?]Named {
		{"empty_line", "", "", 1},
		{"tiny_1", "a", "", 1},
		{"tiny_3", "abc", "", 1},
		{"tiny_bidi", "aאבb", "", 1},
		{"tiny_surrogate", "a😀b", "", 1},
		{"tiny_31", "0123456789012345678901234567890", "", 1},
		{"edge_32", "01234567890123456789012345678901", "", 1},
		{"ascii_long", "The quick brown fox jumps over the lazy dog 0123456789! ", "", 3},
		{"cjk_long", "日本語のテキスト表示とカーソル位置計算を検証する。漢字とかな。", "", 4},
		{"hebrew_pure", "שלום עולם בדיקה ארוכה ", "", 5},
		{"arabic_pure", "مرحبا بالعالم بسم الله الرحمن الرحيم لا ", "", 4},
		{"mixed_bidi_digits", "abc 123 שלום 456 مرحبا 789 def ", "", 4},
		{"bidi_long_hebrew_latin", "prefix אבגדהוזחטיךכלםמןנסעףפץצקרשת 12345 suffix ", "", 3},
		{"emoji_zwj_flags", "a😀b 🇯🇵🇺🇸 👍🏽 👨‍👩‍👧‍👦 👩‍💻 1️⃣ ", "", 4},
		{"supplementary_tails", "𠮷野家𠮟る😀🚀𝔘𝔫𝔦", "", 6},
		{"combining_marks", "e\u0301 a\u0300\u0301\u0302 か\u3099き\u3099 ", "", 6},
		{"ligatures_georgia", "office ffi fl fi ffl affluent ", "Georgia", 4},
		{"ligatures_helvetica", "office ffi fl fi ffl ", "Helvetica", 5},
		{"tabs_default", "col1\tcol2\tcol3\tcol4\t", "", 4},
		{"trailing_spaces", "word1 word2 word3          ", "", 3},
		{"devanagari_thai", "नमस्ते दुनिया สวัสดีชาวโลก ", "", 4},
		{"fallback_mix", "Latin 日本語 שלום مرحبا 😀 office ffi 123 ", "Helvetica", 3},
		{"nul_and_fffd", "a\x00b\xef\xbf\xbd", "", 12},
	}

	for nc in named {
		s := repeat_motif(nc.text, nc.rep) if nc.rep > 1 else nc.text
		defer if nc.rep > 1 {
			delete(s)
		}

		// Integrated line_init / line_stops check.
		verify_integrated_line(&track, alloc, fmt.tprintf("integrated_%s", nc.name), s, nc.family, 16.0)
		cases += 1

		if len(s) > 0 {
			ct_line, font := make_ct_line(s, nc.family, 16.0)
			if ct_line == nil {
				die(1, "CREATE_NAMED_FAIL case=%s", nc.name)
			}
			span := int(CT.LineGetStringRange(ct_line).length)
			dense := make_dense_units(span)
			verify_ct_positions(&track, alloc, fmt.tprintf("dense_%s", nc.name), ct_line, dense)
			delete(dense)
			cases += 1

			if span >= 4 {
				sparse := make_sparse_units(span, 3, 1)
				verify_ct_positions(&track, alloc, fmt.tprintf("sparse_%s", nc.name), ct_line, sparse)
				delete(sparse)
				cases += 1
			}

			cf_release(rawptr(ct_line))
			cf_release(rawptr(font))
		}
	}

	// 3. Nonzero parent origin typesetter lines with hard breaks (\n, \r\n, \u2028) & mixed scripts.
	{
		para := "First paragraph line with enough ASCII characters to exceed 32 stops easily.\n" +
			"Second line: abc שלום مرحبا 12345 日本語 a😀b office ffi fl trailing   \r\n" +
			"Third line after CRLF with e\u0301x 🇯🇵🇺🇸 👨‍👩‍👧‍👦 and Latin words to pass threshold.\u2028" +
			"Fourth line after U+2028 separator with 0123456789 0123456789 0123456789.\n" +
			"Fifth line: שלום עולם مرحبا بالعالم 9876543210 日本語のテキスト表示と検証。"
		font := make_font("", 16.0)
		as := make_attr_str(para, font)
		total := CF.AttributedStringGetLength(as)
		ts := CT.TypesetterCreateWithAttributedString(as)
		pos := CF.Index(0)
		saw_nonzero := false
		for pos < total {
			cnt := CT.TypesetterSuggestLineBreak(ts, pos, 380.0)
			if cnt <= 0 {
				break
			}
			ct_line := CT.TypesetterCreateLine(ts, CF.Range{pos, cnt})
			rng := CT.LineGetStringRange(ct_line)
			if rng.location > 0 {
				saw_nonzero = true
			}
			span := int(rng.length)
			dense := make_dense_units(span)
			verify_ct_positions(&track, alloc, fmt.tprintf("ts_dense_%d_%d", rng.location, span), ct_line, dense)
			delete(dense)
			cases += 1

			if span >= 6 {
				// Interior-only subset without either endpoint.
				interior := make_sparse_units(span - 1, 2, 1)
				verify_ct_positions(&track, alloc, fmt.tprintf("ts_interior_%d_%d", rng.location, span), ct_line, interior)
				delete(interior)
				cases += 1
			}
			cf_release(rawptr(ct_line))
			pos += cnt
		}
		cf_release(rawptr(ts))
		cf_release(rawptr(as))
		cf_release(rawptr(font))
		if !saw_nonzero {
			die(1, "NO_NONZERO_ORIGIN_LINES")
		}
	}

	// 4. Styled runs + CTRunDelegate attachments + truncated + justified + vertical + non-identity matrix.
	{
		f1 := make_font("Helvetica", 13.0)
		f2 := make_font("Georgia", 19.0)
		raw_txt := repeat_motif("ab\uFFFCcd שלום \uFFFC ef ", 4)
		cf := make_cf_str(raw_txt)
		m := CF.AttributedStringCreateMutable(nil, 0)
		CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
		n := CF.AttributedStringGetLength(m)
		CF.AttributedStringSetAttribute(m, CF.Range{0, n / 2}, CT.kFontAttributeName, rawptr(f1))
		CF.AttributedStringSetAttribute(m, CF.Range{n / 2, n - n / 2}, CT.kFontAttributeName, rawptr(f2))
		cbs := CT.RunDelegateCallbacks {
			version    = CT.kRunDelegateVersion1,
			getAscent  = att_ascent,
			getDescent = att_descent,
			getWidth   = att_width,
		}
		del := CT.RunDelegateCreate(&cbs, nil)
		for i := CF.Index(0); i < n; i += 1 {
			if CF.StringGetCharacterAtIndex(cf, i) == 0xFFFC {
				CF.AttributedStringSetAttribute(m, CF.Range{i, 1}, CT.kRunDelegateAttributeName, rawptr(del))
			}
		}
		frozen := CF.AttributedStringCreateCopy(nil, m)
		ct_line := CT.LineCreateWithAttributedString(frozen)
		dense := make_dense_units(int(n))
		verify_ct_positions(&track, alloc, "styled_attachments", ct_line, dense)
		delete(dense)
		cases += 1

		// Truncated & justified variants of styled_attachments.
		tok_line, tok_font := make_ct_line("…")
		for tt in ([?]CT.LineTruncationType{.Start, .Middle, .End}) {
			tr := CT.LineCreateTruncatedLine(ct_line, 180.0, tt, tok_line)
			if tr != nil {
				td := make_dense_units(int(CT.LineGetStringRange(tr).length))
				verify_ct_positions(&track, alloc, fmt.tprintf("trunc_%v", tt), tr, td)
				delete(td)
				cf_release(rawptr(tr))
				cases += 1
			}
		}
		cf_release(rawptr(tok_line))
		cf_release(rawptr(tok_font))

		w := CT.LineGetTypographicBounds(ct_line, nil, nil, nil)
		just := CT.LineCreateJustifiedLine(ct_line, 1.0, w + 90.0)
		if just != nil {
			jd := make_dense_units(int(CT.LineGetStringRange(just).length))
			verify_ct_positions(&track, alloc, "justified", just, jd)
			delete(jd)
			cf_release(rawptr(just))
			cases += 1
		}

		cf_release(rawptr(ct_line))
		cf_release(rawptr(frozen))
		cf_release(rawptr(del))
		cf_release(rawptr(m))
		cf_release(rawptr(cf))
		delete(raw_txt)
		cf_release(rawptr(f1))
		cf_release(rawptr(f2))

		// Vertical forms.
		vtxt := repeat_motif("日本語縦書き確認", 6)
		vf := make_font("", 16.0)
		vcf := make_cf_str(vtxt)
		vm := CF.AttributedStringCreateMutable(nil, 0)
		CF.AttributedStringReplaceString(vm, CF.Range{0, 0}, vcf)
		vn := CF.AttributedStringGetLength(vm)
		CF.AttributedStringSetAttribute(vm, CF.Range{0, vn}, CT.kFontAttributeName, rawptr(vf))
		CF.AttributedStringSetAttribute(vm, CF.Range{0, vn}, CT.kVerticalFormsAttributeName, rawptr(CF.kBooleanTrue))
		vfr := CF.AttributedStringCreateCopy(nil, vm)
		vline := CT.LineCreateWithAttributedString(vfr)
		vd := make_dense_units(int(vn))
		verify_ct_positions(&track, alloc, "vertical_forms", vline, vd)
		delete(vd)
		cases += 1
		cf_release(rawptr(vline))
		cf_release(rawptr(vfr))
		cf_release(rawptr(vm))
		cf_release(rawptr(vcf))
		cf_release(rawptr(vf))
		delete(vtxt)

		// Non-identity matrix font.
		mtxt := repeat_motif("Matrix transform line 0123456789 ", 3)
		bf := make_font("Helvetica", 16.0)
		mat := CG.AffineTransform{1.0, 0.0, 0.2, 1.0, 0.0, 0.0}
		sf := CT.FontCreateCopyWithAttributes(bf, 16.0, &mat, nil)
		mas := make_attr_str(mtxt, sf)
		mline := CT.LineCreateWithAttributedString(mas)
		md := make_dense_units(int(CT.LineGetStringRange(mline).length))
		verify_ct_positions(&track, alloc, "non_identity_matrix", mline, md)
		delete(md)
		cases += 1
		cf_release(rawptr(mline))
		cf_release(rawptr(mas))
		cf_release(rawptr(sf))
		cf_release(rawptr(bf))
		delete(mtxt)
	}

	// 5. Deterministic generated combinations across tokens, families, nonzero origins, and subsets
	// to exceed 100 independent cases easily.
	tokens := [?]string {
		"alpha ",
		"שלום ",
		"مرحبا ",
		"日本語",
		"😀",
		"𠮷",
		"e\u0301",
		"か\u3099",
		"🇯🇵",
		"👨‍👩‍👧",
		"office ffi ",
		"12345 ",
		"\t",
		"   ",
	}
	rng_state := u64(0x9E37_79B9_7F4A_7C15)
	next_u64 :: proc(state: ^u64) -> u64 {
		x := state^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		state^ = x
		return x
	}

	for g in 0 ..< 80 {
		b := strings.builder_make()
		n_toks := int(next_u64(&rng_state) % 14) + 6
		for _ in 0 ..< n_toks {
			tok := tokens[int(next_u64(&rng_state) % u64(len(tokens)))]
			strings.write_string(&b, tok)
		}
		s := strings.to_string(b)

		// Alternate between direct CTLine (origin 0), typesetter slice (nonzero origin), and integrated line_init.
		mode := g % 3
		if mode == 0 {
			verify_integrated_line(&track, alloc, fmt.tprintf("gen_int_%d", g), s, "", 14.0 + f64(g % 5))
			cases += 1
		} else if mode == 1 {
			ct_line, font := make_ct_line(s, "", 15.0)
			span := int(CT.LineGetStringRange(ct_line).length)
			if g % 2 == 0 {
				u := make_dense_units(span)
				verify_ct_positions(&track, alloc, fmt.tprintf("gen_dense_%d", g), ct_line, u)
				delete(u)
			} else {
				stride := int(next_u64(&rng_state) % 4) + 1
				start := int(next_u64(&rng_state) % 3)
				if start > span {
					start = 0
				}
				u := make_sparse_units(span, stride, start)
				verify_ct_positions(&track, alloc, fmt.tprintf("gen_sparse_%d", g), ct_line, u)
				delete(u)
			}
			cf_release(rawptr(ct_line))
			cf_release(rawptr(font))
			cases += 1
		} else {
			// Prepend a prefix so CTTypesetterCreateLine starts at a nonzero parent index.
			prefixed := strings.concatenate({"PREFIX_0123456789\n", s})
			font := make_font("", 16.0)
			as := make_attr_str(prefixed, font)
			total := CF.AttributedStringGetLength(as)
			ts := CT.TypesetterCreateWithAttributedString(as)
			prefix_len := CF.Index(18)
			if prefix_len < total {
				ct_line := CT.TypesetterCreateLine(ts, CF.Range{prefix_len, total - prefix_len})
				span := int(CT.LineGetStringRange(ct_line).length)
				u := make_dense_units(span)
				verify_ct_positions(&track, alloc, fmt.tprintf("gen_nonzero_%d", g), ct_line, u)
				delete(u)
				cf_release(rawptr(ct_line))
				cases += 1
			}
			cf_release(rawptr(ts))
			cf_release(rawptr(as))
			cf_release(rawptr(font))
			delete(prefixed)
		}
		delete(s)
		free_all(context.temp_allocator)
	}

	// 6. Collector poisoning, late failure, and OOM / atomic publication sweep.
	verify_collector_and_atomic_failure(&track, alloc)

	if cases < 100 {
		die(1, "TOO_FEW_CASES cases=%d", cases)
	}
	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	if leaks != 0 || bad_frees != 0 {
		die(3, "FINAL_MEM_ERR leaks=%d bad_frees=%d", leaks, bad_frees)
	}
	fmt.printfln("POSITIONS_EQUIVALENT cases=%d leaks=0 bad_frees=0", cases)
}
