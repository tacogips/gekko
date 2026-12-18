#+build darwin
#+test
package gekko_text

// Unit, differential, empirical CoreText edge-case, ownership and corpus-stats
// tests for batched caret position lookup (text/positions/design.md).

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
test_cf_str :: proc(s: string) -> CF.StringRef {
	return cf_string_from_utf8(s)
}

@(private = "file")
make_attr_string :: proc(text: string, font: CT.FontRef) -> CF.AttributedStringRef {
	cf := test_cf_str(text)
	if cf == nil {
		return nil
	}
	defer release(rawptr(cf))
	m := CF.AttributedStringCreateMutable(nil, 0)
	if m == nil {
		return nil
	}
	defer release(rawptr(m))
	CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
	n := CF.AttributedStringGetLength(m)
	if n > 0 && font != nil {
		CF.AttributedStringSetAttribute(m, CF.Range{0, n}, CT.kFontAttributeName, rawptr(font))
	}
	return CF.AttributedStringCreateCopy(nil, m)
}

@(private = "file")
make_simple_ct_line :: proc(text: string, family := "", size := 16.0) -> (CT.LineRef, CT.FontRef) {
	font := create_font(family, size)
	if font == nil {
		return nil, nil
	}
	as := make_attr_string(text, font)
	if as == nil {
		release(rawptr(font))
		return nil, nil
	}
	defer release(rawptr(as))
	ct_line := CT.LineCreateWithAttributedString(as)
	if ct_line == nil {
		release(rawptr(font))
		return nil, nil
	}
	return ct_line, font
}

@(private = "file")
expect_exact_ct_match :: proc(
	t: ^testing.T,
	label: string,
	ct_line: CT.LineRef,
	units: []int,
	alloc := context.allocator,
) {
	stops, err := caret_positions(ct_line, units, alloc)
	if !testing.expectf(t, err == .None, "%s: caret_positions error %v", label, err) {
		return
	}
	defer delete(stops, alloc)
	if !testing.expectf(t, len(stops) == len(units), "%s: len %d != %d", label, len(stops), len(units)) {
		return
	}
	rng := CT.LineGetStringRange(ct_line)
	for u, i in units {
		sec: CG.Float = 0
		pri := CT.LineGetOffsetForStringIndex(ct_line, rng.location + CF.Index(u), &sec)
		wp, ws := f64(pri), f64(sec)
		whas := abs(ws - wp) > 1e-6
		st := stops[i]
		if st.byte_offset != 0 ||
		   st.utf16_offset != u ||
		   transmute(u64)st.primary != transmute(u64)wp ||
		   transmute(u64)st.secondary != transmute(u64)ws ||
		   st.has_secondary != whas {
			testing.expectf(
				t,
				false,
				"%s[%d] u=%d parent=%d: got (b=%d u=%d p=%v [0x%016x] s=%v [0x%016x] hs=%v) want (0 %d %v [0x%016x] %v [0x%016x] %v)",
				label,
				i,
				u,
				rng.location + CF.Index(u),
				st.byte_offset,
				st.utf16_offset,
				st.primary,
				transmute(u64)st.primary,
				st.secondary,
				transmute(u64)st.secondary,
				st.has_secondary,
				u,
				wp,
				transmute(u64)wp,
				ws,
				transmute(u64)ws,
				whas,
			)
			return
		}
	}
}

@(private = "file")
all_local_units :: proc(span: int, alloc := context.allocator) -> []int {
	units := make([]int, span + 1, alloc)
	for i in 0 ..= span {
		units[i] = i
	}
	return units
}

@(private = "file")
repeat_str :: proc(motif: string, times: int, alloc := context.allocator) -> string {
	b := strings.builder_make(0, len(motif) * times, alloc)
	for _ in 0 ..< times {
		strings.write_string(&b, motif)
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------
// 1. Validation, overflow, and pure collector unit tests

@(test)
positions_range_and_count_validation :: proc(t: ^testing.T) {
	// Negative range components (including kCFNotFound = -1) -> Inconsistent_Ranges.
	_, _, err := validate_line_range(CF.Range{-1, 5})
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	_, _, err = validate_line_range(CF.Range{0, -1})
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	_, _, err = validate_line_range(CF.Range{-1, -1})
	testing.expect_value(t, err, Error.Inconsistent_Ranges)

	// Overflow in b + n -> Too_Large.
	max_cf := max(CF.Index)
	_, _, err = validate_line_range(CF.Range{max_cf, 1})
	testing.expect_value(t, err, Error.Too_Large)
	_, _, err = validate_line_range(CF.Range{max_cf - 5, 6})
	testing.expect_value(t, err, Error.Too_Large)

	// Exact representable boundaries succeed.
	b, n: int
	b, n, err = validate_line_range(CF.Range{0, 0})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, b, 0)
	testing.expect_value(t, n, 0)

	b, n, err = validate_line_range(CF.Range{max_cf - 5, 5})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, b, int(max_cf - 5))
	testing.expect_value(t, n, 5)

	// Stop count overflow -> Too_Large.
	max_stops := max(int) / size_of(Stop)
	testing.expect_value(t, validate_stop_count(0), Error.None)
	testing.expect_value(t, validate_stop_count(max_stops), Error.None)
	testing.expect_value(t, validate_stop_count(max_stops + 1), Error.Too_Large)
	testing.expect_value(t, validate_stop_count(-1), Error.Bad_Input)

	// Local units validation.
	testing.expect_value(t, validate_local_units(nil, 0), Error.None)
	testing.expect_value(t, validate_local_units([]int{0}, 0), Error.None)
	testing.expect_value(t, validate_local_units([]int{1}, 0), Error.Bad_Input)
	testing.expect_value(t, validate_local_units([]int{-1, 0}, 5), Error.Bad_Input)
	testing.expect_value(t, validate_local_units([]int{1, 1}, 5), Error.Bad_Input)
	testing.expect_value(t, validate_local_units([]int{3, 2}, 5), Error.Bad_Input)
	testing.expect_value(t, validate_local_units([]int{0, 6}, 5), Error.Bad_Input)
	testing.expect_value(t, validate_local_units([]int{0, 2, 5}, 5), Error.None)
}

@(private = "file")
Mock_Lookup :: struct {
	calls:     [dynamic]CF.Index,
	fail_at:   CF.Index,
	fail_nan:  bool,
	fail_ok:   bool,
}

@(private = "file")
mock_lookup_proc :: proc(ctx: rawptr, parent_index: CF.Index) -> (f64, f64, bool) {
	m := (^Mock_Lookup)(ctx)
	append(&m.calls, parent_index)
	if m.fail_at == parent_index {
		if m.fail_ok {
			return 0, 0, false
		}
		if m.fail_nan {
			return f64(0h7FF8000000000000), 1.0, true
		}
		return 1.0, f64(0h7FF0000000000000), true
	}
	v := f64(parent_index) * 10.0
	return v, v + 5.0, true
}

@(test)
positions_collector_edge_semantics :: proc(t: ^testing.T) {
	// Parent [10, 16), local [0, 1, 2, 3, 4, 5, 6] (contiguous).
	units := [?]int{0, 1, 2, 3, 4, 5, 6}
	stops: [len(units)]Stop
	c: Position_Collector
	testing.expect_value(t, position_collector_init(&c, 10, 6, units[:], stops[:]), Error.None)
	testing.expect(t, c.contiguous)

	// Endpoint u=0 gets leading at 10 -> still endpoint, must NOT accept.
	position_collector_push(&c, 10, true, 0.0)
	// Endpoint u=6 gets trailing at 15 -> still endpoint, must NOT accept.
	position_collector_push(&c, 15, false, 60.0)

	// u=1: identical finite bits (12.5) on both sides -> ACCEPTED.
	position_collector_push(&c, 11, true, 12.5)
	position_collector_push(&c, 10, false, 12.5)

	// u=2: +0.0 vs -0.0 (differing signed zeros!) -> REJECTED, must fall back.
	pos_zero := 0.0
	neg_zero := transmute(f64)(u64(0x8000_0000_0000_0000))
	position_collector_push(&c, 12, true, pos_zero)
	position_collector_push(&c, 11, false, neg_zero)

	// u=3: 1-ULP difference (way below 1e-6) -> REJECTED, must fall back.
	x3 := 30.0
	x3_next := math.nextafter(x3, 31.0)
	position_collector_push(&c, 13, true, x3)
	position_collector_push(&c, 12, false, x3_next)

	// u=4: duplicate identical leading event -> REJECTED, must fall back.
	position_collector_push(&c, 14, true, 40.0)
	position_collector_push(&c, 14, true, 40.0)
	position_collector_push(&c, 13, false, 40.0)

	// u=5: only trailing event (missing leading) -> REJECTED, must fall back.
	position_collector_push(&c, 14, false, 50.0)

	st_state, st_off, st_ok := position_collector_slot(&c, 1, true)
	testing.expect(t, st_ok && st_state == .Single && st_off == 12.5)
	st_state, _, st_ok = position_collector_slot(&c, 4, true)
	testing.expect(t, st_ok && st_state == .Duplicate)
	st_state, _, st_ok = position_collector_slot(&c, 5, true)
	testing.expect(t, st_ok && st_state == .Absent)

	mock := Mock_Lookup{fail_at = -1}
	defer delete(mock.calls)
	err := position_collector_finish(&c, &mock, mock_lookup_proc)
	testing.expect_value(t, err, Error.None)

	// Only u=1 (parent 11) should have skipped direct lookup.
	want_calls := [?]CF.Index{10, 12, 13, 14, 15, 16}
	testing.expect_value(t, len(mock.calls), len(want_calls))
	for wc, i in want_calls {
		if i < len(mock.calls) {
			testing.expect_value(t, mock.calls[i], wc)
		}
	}
	testing.expect_value(t, stops[1].primary, 12.5)
	testing.expect_value(t, stops[1].secondary, 12.5)
	testing.expect_value(t, stops[1].has_secondary, false)
	testing.expect_value(t, stops[2].primary, 120.0)
	testing.expect_value(t, stops[2].secondary, 125.0)
	testing.expect_value(t, stops[2].has_secondary, true)
}

@(test)
positions_collector_poison_and_late_failure :: proc(t: ^testing.T) {
	// Sparse requests [1, 3] on parent [5, 10).
	units := [?]int{1, 3}
	stops: [2]Stop
	c: Position_Collector
	testing.expect_value(t, position_collector_init(&c, 5, 5, units[:], stops[:]), Error.None)
	testing.expect(t, !c.contiguous)

	// Poison with out-of-range event, then push matching events for u=1.
	position_collector_push(&c, 10, true, 50.0)
	testing.expect(t, c.poisoned)
	position_collector_push(&c, 6, true, 10.0)
	position_collector_push(&c, 5, false, 10.0)

	// Verify post-poison slot updates are preserved (required by Quint replay).
	s0, v0, ok0 := position_collector_slot(&c, 0, true)
	testing.expect(t, ok0 && s0 == .Single && v0 == 10.0)
	s1, v1, ok1 := position_collector_slot(&c, 0, false)
	testing.expect(t, ok1 && s1 == .Single && v1 == 10.0)

	// Finish must still fall back for BOTH 6 and 8 because poisoned is sticky.
	mock := Mock_Lookup{fail_at = 8, fail_nan = true}
	defer delete(mock.calls)
	err := position_collector_finish(&c, &mock, mock_lookup_proc)
	testing.expect_value(t, err, Error.Native)
	testing.expect_value(t, len(mock.calls), 2)
	testing.expect_value(t, mock.calls[0], CF.Index(6))
	testing.expect_value(t, mock.calls[1], CF.Index(8))

	// Also check nonfinite offset poisons stream.
	testing.expect_value(t, position_collector_init(&c, 5, 5, units[:], stops[:]), Error.None)
	position_collector_push(&c, 6, true, f64(0h7FF8000000000000))
	testing.expect(t, c.poisoned)
}

// ---------------------------------------------------------------------------------
// 2. Real CoreText differential tests across scripts, origins, and exotic lines

@(test)
positions_public_api_validation_and_empty :: proc(t: ^testing.T) {
	// Nil line -> Bad_Input.
	s, err := caret_positions(nil, []int{0})
	testing.expect_value(t, err, Error.Bad_Input)
	testing.expect(t, s == nil)

	// Empty attributed string creates a real zero-length CTLine.
	ct_empty, font_empty := make_simple_ct_line("")
	if !testing.expect(t, ct_empty != nil, "empty CTLine created") {
		return
	}
	defer release(rawptr(ct_empty))
	defer release(rawptr(font_empty))

	rng := CT.LineGetStringRange(ct_empty)
	testing.expect_value(t, rng.location, CF.Index(0))
	testing.expect_value(t, rng.length, CF.Index(0))

	// Empty request on valid line -> nil, .None.
	s, err = caret_positions(ct_empty, nil)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, s == nil)

	// Sole valid boundary [0] on zero-length line.
	expect_exact_ct_match(t, "zero-len-ctline", ct_empty, []int{0})

	// Out-of-line request [1] on zero-length line -> Bad_Input.
	s, err = caret_positions(ct_empty, []int{1})
	testing.expect_value(t, err, Error.Bad_Input)
	testing.expect(t, s == nil)

	// Check borrowed retain count is unchanged across success and error.
	ct_line, font := make_simple_ct_line("Hello world, this is a longer line for retain count testing 0123456789!")
	if !testing.expect(t, ct_line != nil) {
		return
	}
	defer release(rawptr(ct_line))
	defer release(rawptr(font))
	rc_before := CF.GetRetainCount(CF.TypeRef(ct_line))

	units := all_local_units(int(CT.LineGetStringRange(ct_line).length))
	defer delete(units)
	expect_exact_ct_match(t, "retain-ok", ct_line, units)
	testing.expect_value(t, CF.GetRetainCount(CF.TypeRef(ct_line)), rc_before)

	_, err = caret_positions(ct_line, []int{5, 3})
	testing.expect_value(t, err, Error.Bad_Input)
	testing.expect_value(t, CF.GetRetainCount(CF.TypeRef(ct_line)), rc_before)
}

@(test)
positions_real_coretext_scripts_and_motifs :: proc(t: ^testing.T) {
	motifs := [?]struct {
		name:   string,
		text:   string,
		family: string,
	}{
		{"ascii_short", "abc", ""},
		{"ascii_long", repeat_str("The quick brown fox jumps over 0123456789! ", 3), ""},
		{"cjk_long", repeat_str("日本語のテキスト表示とカーソル位置計算を検証する。", 4), ""},
		{"hebrew_pure", repeat_str("שלום עולם בדיקה ", 5), ""},
		{"arabic_pure", repeat_str("مرحبا بالعالم بسم الله الرحمن الرحيم لا ", 4), ""},
		{"mixed_bidi_digits", repeat_str("abc 123 שלום 456 مرحبا 789 def ", 4), ""},
		{"emoji_zwj_flags", repeat_str("a😀b 🇯🇵🇺🇸 👍🏽 👨‍👩‍👧‍👦 👩‍💻 1️⃣ ", 4), ""},
		{"supplementary", repeat_str("𠮷野家𠮟る😀🚀", 8), ""},
		{"combining_marks", repeat_str("e\u0301 a\u0300\u0301\u0302 か\u3099き\u3099 ", 6), ""},
		{"ligatures_georgia", repeat_str("office ffi fl fi ffl affluent ", 4), "Georgia"},
		{"ligatures_helvetica", repeat_str("office ffi fl fi ffl ", 5), "Helvetica"},
		{"tabs", repeat_str("col1\tcol2\tcol3\t", 5), ""},
		{"trailing_spaces", repeat_str("word        ", 6), ""},
		{"devanagari_thai", repeat_str("नमस्ते दुनिया สวัสดีชาวโลก ", 4), ""},
		{"nul_and_fffd", repeat_str("a\x00b\xef\xbf\xbd", 12), ""},
	}
	defer {
		for m, idx in motifs {
			if idx >= 1 {
				delete(m.text)
			}
		}
	}

	for m in motifs {
		ct_line, font := make_simple_ct_line(m.text, m.family, 16.0)
		if !testing.expectf(t, ct_line != nil, "create line %s", m.name) {
			continue
		}
		span := int(CT.LineGetStringRange(ct_line).length)
		// Dense all-units request.
		dense := all_local_units(span)
		expect_exact_ct_match(t, m.name, ct_line, dense)
		delete(dense)

		// Sparse request (every 2nd unit, plus end).
		sparse := make([dynamic]int)
		for u := 0; u <= span; u += 2 {
			append(&sparse, u)
		}
		if len(sparse) == 0 || sparse[len(sparse) - 1] != span {
			append(&sparse, span)
		}
		expect_exact_ct_match(t, m.name, ct_line, sparse[:])
		delete(sparse)

		release(rawptr(ct_line))
		release(rawptr(font))

		// Also compare integrated gekko_text.line_init / line_stops against direct CTLine calls
		// for single-line text without hard breaks.
		line: Line
		lerr := line_init(&line, m.text, m.family, 16.0)
		if lerr == .None {
			stops := line_stops(&line)
			for st, i in stops {
				sec: CG.Float = 0
				pri := CT.LineGetOffsetForStringIndex(line.ct_line, CF.Index(st.utf16_offset), &sec)
				wp, ws := f64(pri), f64(sec)
				testing.expectf(
					t,
					transmute(u64)st.primary == transmute(u64)wp &&
					transmute(u64)st.secondary == transmute(u64)ws &&
					st.has_secondary == (abs(ws - wp) > 1e-6),
					"line_init %s stop %d mismatch",
					m.name,
					i,
				)
			}
			line_destroy(&line)
		} else {
			// Only Inconsistent_Ranges is possible on pre-existing combining-after-RI edge cases.
			testing.expectf(t, lerr == .Inconsistent_Ranges, "line_init %s unexpected err %v", m.name, lerr)
		}
	}
}

@(test)
positions_nonzero_typesetter_and_hard_breaks :: proc(t: ^testing.T) {
	// Multi-line paragraph with hard breaks and mixed scripts, split via CTTypesetter
	// so lines have nonzero parent origins [b, b+n).
	para := "First paragraph line with enough ASCII characters to exceed 32 stops easily.\n" +
		"Second line: abc שלום مرحبا 12345 日本語 a😀b office ffi fl trailing   \r\n" +
		"Third line after CRLF with e\u0301x 🇯🇵🇺🇸 👨‍👩‍👧‍👦 and more Latin words to pass threshold.\u2028" +
		"Fourth line after U+2028 line separator with 0123456789 repeated 0123456789 0123456789."
	font := create_font("", 16.0)
	if !testing.expect(t, font != nil) {
		return
	}
	defer release(rawptr(font))
	as := make_attr_string(para, font)
	if !testing.expect(t, as != nil) {
		return
	}
	defer release(rawptr(as))
	total := CF.AttributedStringGetLength(as)
	ts := CT.TypesetterCreateWithAttributedString(as)
	if !testing.expect(t, ts != nil) {
		return
	}
	defer release(rawptr(ts))

	pos := CF.Index(0)
	line_idx := 0
	saw_nonzero := false
	for pos < total {
		count := CT.TypesetterSuggestLineBreak(ts, pos, 420.0)
		if count <= 0 {
			break
		}
		ct_line := CT.TypesetterCreateLine(ts, CF.Range{pos, count})
		if !testing.expect(t, ct_line != nil) {
			break
		}
		rng := CT.LineGetStringRange(ct_line)
		if rng.location > 0 {
			saw_nonzero = true
		}
		span := int(rng.length)
		units := all_local_units(span)
		label := fmt.tprintf("typesetter_line_%d_loc_%d_len_%d", line_idx, rng.location, rng.length)
		expect_exact_ct_match(t, label, ct_line, units)
		delete(units)
		release(rawptr(ct_line))
		pos += count
		line_idx += 1
	}
	testing.expect(t, saw_nonzero, "exercised nonzero parent origin typesetter lines")
}

@(private = "file")
att_ascent :: proc "c" (_: rawptr) -> CG.Float { return 14.0 }
@(private = "file")
att_descent :: proc "c" (_: rawptr) -> CG.Float { return 4.0 }
@(private = "file")
att_width :: proc "c" (_: rawptr) -> CG.Float { return 24.0 }

@(test)
positions_exotic_runs_attachments_truncation_vertical_matrix :: proc(t: ^testing.T) {
	// 1. Styled runs (multiple fonts & sizes) + CTRunDelegate attachments.
	{
		f1 := create_font("Helvetica", 14.0)
		f2 := create_font("Georgia", 20.0)
		defer release(rawptr(f1))
		defer release(rawptr(f2))

		// Build string with repeated text and U+FFFC attachment placeholders (>32 units).
		raw_text := repeat_str("ab\uFFFCcd שלום \uFFFC ef ", 4)
		defer delete(raw_text)
		cf := test_cf_str(raw_text)
		defer release(rawptr(cf))
		m := CF.AttributedStringCreateMutable(nil, 0)
		defer release(rawptr(m))
		CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
		n := CF.AttributedStringGetLength(m)
		half := n / 2
		CF.AttributedStringSetAttribute(m, CF.Range{0, half}, CT.kFontAttributeName, rawptr(f1))
		CF.AttributedStringSetAttribute(m, CF.Range{half, n - half}, CT.kFontAttributeName, rawptr(f2))

		cbs := CT.RunDelegateCallbacks {
			version    = CT.kRunDelegateVersion1,
			getAscent  = att_ascent,
			getDescent = att_descent,
			getWidth   = att_width,
		}
		del := CT.RunDelegateCreate(&cbs, nil)
		defer release(rawptr(del))
		// Attach delegate to every U+FFFC code unit.
		for i := CF.Index(0); i < n; i += 1 {
			if CF.StringGetCharacterAtIndex(cf, i) == 0xFFFC {
				CF.AttributedStringSetAttribute(m, CF.Range{i, 1}, CT.kRunDelegateAttributeName, rawptr(del))
			}
		}
		frozen := CF.AttributedStringCreateCopy(nil, m)
		defer release(rawptr(frozen))
		ct_line := CT.LineCreateWithAttributedString(frozen)
		defer release(rawptr(ct_line))
		units := all_local_units(int(n))
		defer delete(units)
		expect_exact_ct_match(t, "styled_and_attachments", ct_line, units)
	}

	// 2. Truncated lines (Start, Middle, End) with single-unit and multi-unit tokens.
	{
		long_txt := repeat_str("Truncated line test 0123456789 שלום 日本語 ", 4)
		defer delete(long_txt)
		base_line, font := make_simple_ct_line(long_txt)
		defer release(rawptr(base_line))
		defer release(rawptr(font))

		for tok_str in ([?]string{"…", "...", "[truncated]"}) {
			tok_line, tok_font := make_simple_ct_line(tok_str)
			for tt in ([?]CT.LineTruncationType{.Start, .Middle, .End}) {
				trunc := CT.LineCreateTruncatedLine(base_line, 220.0, tt, tok_line)
				if trunc != nil {
					span := int(CT.LineGetStringRange(trunc).length)
					units := all_local_units(span)
					expect_exact_ct_match(t, fmt.tprintf("truncated_%v_%s", tt, tok_str), trunc, units)
					delete(units)
					release(rawptr(trunc))
				}
			}
			release(rawptr(tok_line))
			release(rawptr(tok_font))
		}
	}

	// 3. Justified line.
	{
		long_txt := repeat_str("Justified text spacing check across words ", 3)
		defer delete(long_txt)
		base_line, font := make_simple_ct_line(long_txt)
		defer release(rawptr(base_line))
		defer release(rawptr(font))
		width := CT.LineGetTypographicBounds(base_line, nil, nil, nil)
		just := CT.LineCreateJustifiedLine(base_line, 1.0, width + 120.0)
		if just != nil {
			span := int(CT.LineGetStringRange(just).length)
			units := all_local_units(span)
			expect_exact_ct_match(t, "justified", just, units)
			delete(units)
			release(rawptr(just))
		}
	}

	// 4. Vertical forms attribute -> eligibility rejects, direct fallback matches.
	{
		txt := repeat_str("日本語縦書きテキストテスト", 4)
		defer delete(txt)
		font := create_font("", 16.0)
		defer release(rawptr(font))
		cf := test_cf_str(txt)
		defer release(rawptr(cf))
		m := CF.AttributedStringCreateMutable(nil, 0)
		defer release(rawptr(m))
		CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
		n := CF.AttributedStringGetLength(m)
		CF.AttributedStringSetAttribute(m, CF.Range{0, n}, CT.kFontAttributeName, rawptr(font))
		CF.AttributedStringSetAttribute(m, CF.Range{0, n}, CT.kVerticalFormsAttributeName, rawptr(CF.kBooleanTrue))
		frozen := CF.AttributedStringCreateCopy(nil, m)
		defer release(rawptr(frozen))
		ct_line := CT.LineCreateWithAttributedString(frozen)
		defer release(rawptr(ct_line))
		testing.expect(t, !line_eligible_for_enumeration(ct_line, 0, int(n)), "vertical forms rejected by eligibility")
		units := all_local_units(int(n))
		defer delete(units)
		expect_exact_ct_match(t, "vertical_forms", ct_line, units)
	}

	// 5. Non-identity text matrix font -> eligibility rejects, direct fallback matches.
	{
		txt := repeat_str("Skewed matrix text check 0123456789 ", 3)
		defer delete(txt)
		base_font := create_font("Helvetica", 16.0)
		defer release(rawptr(base_font))
		mat := CG.AffineTransform{1.0, 0.0, 0.25, 1.0, 0.0, 0.0}
		skew_font := CT.FontCreateCopyWithAttributes(base_font, 16.0, &mat, nil)
		defer release(rawptr(skew_font))
		as := make_attr_string(txt, skew_font)
		defer release(rawptr(as))
		ct_line := CT.LineCreateWithAttributedString(as)
		defer release(rawptr(ct_line))
		n := int(CT.LineGetStringRange(ct_line).length)
		testing.expect(t, !line_eligible_for_enumeration(ct_line, 0, n), "non-identity matrix rejected by eligibility")
		units := all_local_units(n)
		defer delete(units)
		expect_exact_ct_match(t, "non_identity_matrix", ct_line, units)
	}
}

// ---------------------------------------------------------------------------------
// 3. Allocator failure sweep & zero-scratch check

@(private = "file")
Pos_Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
	allocs:    int,
}

@(private = "file")
pos_fail_alloc_proc :: proc(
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
	f := (^Pos_Fail_Alloc)(data)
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

@(test)
positions_allocation_budget_and_oom :: proc(t: ^testing.T) {
	txt := repeat_str("Allocation budget test with enough stops to trigger fast enumeration! ", 2)
	defer delete(txt)
	ct_line, font := make_simple_ct_line(txt)
	defer release(rawptr(ct_line))
	defer release(rawptr(font))
	span := int(CT.LineGetStringRange(ct_line).length)
	units := all_local_units(span)
	defer delete(units)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	// Limit 0 fails with .Allocation and leaks nothing.
	fa0 := Pos_Fail_Alloc{backing = mem.tracking_allocator(&track), remaining = 0}
	a0 := runtime.Allocator{procedure = pos_fail_alloc_proc, data = &fa0}
	s0, err0 := caret_positions(ct_line, units, a0)
	testing.expect_value(t, err0, Error.Allocation)
	testing.expect(t, s0 == nil)
	testing.expect_value(t, len(track.allocation_map), 0)

	// Limit 1 succeeds with EXACTLY 1 allocation (0 scratch allocations!).
	fa1 := Pos_Fail_Alloc{backing = mem.tracking_allocator(&track), remaining = 1}
	a1 := runtime.Allocator{procedure = pos_fail_alloc_proc, data = &fa1}
	s1, err1 := caret_positions(ct_line, units, a1)
	testing.expect_value(t, err1, Error.None)
	testing.expect_value(t, fa1.allocs, 1)
	testing.expect_value(t, len(s1), len(units))
	delete(s1, a1)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
positions_atomic_no_premature_publication :: proc(t: ^testing.T) {
	txt := repeat_str("Premature publication atomic check 0123456789! ", 2)
	defer delete(txt)
	line: Line
	if !testing.expect_value(t, line_init(&line, txt, "", 16.0), Error.None) {
		return
	}
	defer line_destroy(&line)

	// Clear existing published stops so we can observe whether build_stops_with_lookup
	// ever publishes line.stops before fill_caret_positions succeeds.
	delete(line.stops, line.allocator)
	line.stops = nil
	total16 := line.table.units[len(line.table.units) - 1]

	Probe_Ctx :: struct {
		line:          ^Line,
		total16:       int,
		saw_published: bool,
	}
	probe_lookup :: proc(ctx: rawptr, parent_index: CF.Index) -> (f64, f64, bool) {
		p := (^Probe_Ctx)(ctx)
		if p.line.stops != nil {
			p.saw_published = true
		}
		if int(parent_index) == p.total16 {
			// Inject late nonfinite failure at the terminal stop.
			return f64(0h7FF8000000000000), 0.0, true
		}
		return direct_ct_lookup(rawptr(p.line.ct_line), parent_index)
	}

	pctx := Probe_Ctx{line = &line, total16 = total16}
	err := build_stops_with_lookup(&line, total16, &pctx, probe_lookup)
	testing.expect_value(t, err, Error.Native)
	testing.expectf(t, !pctx.saw_published, "PREMATURE_PUBLICATION: line.stops was non-nil while fill_caret_positions was in progress")
	testing.expectf(t, line.stops == nil, "PREMATURE_PUBLICATION: line.stops remained non-nil after failed build_stops")
}

// ---------------------------------------------------------------------------------
// 4. Test-only benchmark corpus fallback-call instrumentation (never in production)

@(private = "file")
Counting_Lookup :: struct {
	line:  CT.LineRef,
	calls: int,
}

@(private = "file")
counting_ct_lookup :: proc(ctx: rawptr, parent_index: CF.Index) -> (f64, f64, bool) {
	c := (^Counting_Lookup)(ctx)
	c.calls += 1
	return direct_ct_lookup(rawptr(c.line), parent_index)
}

@(private = "file")
build_corpus_utf16_target :: proc(seed: string, target_units: int, alloc := context.allocator) -> string {
	b := strings.builder_make(0, target_units * 3, alloc)
	u := 0
	for u < target_units {
		rem := target_units - u
		// Walk runes of seed, stopping exactly at target_units.
		i := 0
		added := false
		for i < len(seed) && rem > 0 {
			r, w := runtime.string_decode_rune(seed[i:])
			ru := 2 if r >= 0x10000 else 1
			if ru > rem {
				break
			}
			strings.write_string(&b, seed[i:i + w])
			i += w
			u += ru
			rem -= ru
			added = true
		}
		if !added {
			strings.write_byte(&b, 'a')
			u += 1
		}
	}
	return strings.to_string(b)
}

@(private = "file")
hash_stops_test :: proc(stops: []Stop) -> u64 {
	h := u64(14695981039346656037)
	for st in stops {
		h = (h ~ u64(st.utf16_offset)) * 1099511628211
		h = (h ~ transmute(u64)st.primary) * 1099511628211
		h = (h ~ transmute(u64)st.secondary) * 1099511628211
		h = (h ~ u64(1 if st.has_secondary else 0)) * 1099511628211
	}
	return h
}

@(test)
positions_corpus_stats :: proc(t: ^testing.T) {
	seeds := [?]struct {
		name: string,
		seed: string,
	}{
		{"ascii", "The quick brown fox jumps over the lazy dog 0123456789! "},
		{"japanese", "日本語のテキスト表示とカーソル位置計算を高速に検証する。漢字とかな混じり文。"},
		{"mixed_bidi", "abc 123 שלום 456 مرحبا 789 def "},
	}
	sizes := [?]int{32, 256, 1024, 4096}
	for sc in seeds {
		for sz in sizes {
			txt := build_corpus_utf16_target(sc.seed, sz)
			defer delete(txt)
			units, berr := caret_boundaries(txt)
			if !testing.expectf(t, berr == .None, "caret_boundaries(%s,%d): %v", sc.name, sz, berr) {
				continue
			}
			defer delete(units)
			ct_line, font := make_simple_ct_line(txt)
			if !testing.expect(t, ct_line != nil) {
				continue
			}
			defer release(rawptr(ct_line))
			defer release(rawptr(font))
			rng := CT.LineGetStringRange(ct_line)
			testing.expect_value(t, int(rng.length), sz)

			stops := make([]Stop, len(units))
			defer delete(stops)
			cl := Counting_Lookup{line = ct_line, calls = 0}
			ferr := fill_caret_positions(ct_line, int(rng.location), int(rng.length), units, stops, nil, &cl, counting_ct_lookup)
			testing.expect_value(t, ferr, Error.None)

			eligible := line_eligible_for_enumeration(ct_line, int(rng.location), int(rng.length))
			enum_used := len(units) >= CARET_ENUM_MIN_REQUESTS && eligible
			fmt.printfln(
				"CORPUS_STATS corpus=%s units=%d stops=%d enum_used=%v fallback_calls=%d checksum=0x%016x",
				sc.name,
				sz,
				len(units),
				enum_used,
				cl.calls,
				hash_stops_test(stops),
			)
		}
	}
}
