#+build darwin
#+test
package gekko_text

// Caret stops read in one pass must be the values Core Text gives for each index.

import "core:strings"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
FIXTURES := [?]string {
	// layout_test.odin
	"Hello world", "a😀b", "𠮷野 Lean", "野球 日本語", "é x", "🇯🇵🇺🇸", "👍🏽 👨‍👩‍👧", "1️⃣", "office ffi fl", "trailing   ",
	"שלום עולם", "abc שלום def", "مرحبا abc",
	// sweep_test.odin
	"a", "abc", "a\x00b", "a😀\u0301b", "e\u0301x", "か\u3099き\u309Ax", "🇯🇵🇺", "👍🏽!", "👨\u200D👩\u200D👧x",
	"1\uFE0F\u20E3z", "𠮷野", "שלום abc", "\uFFFD", "日本語のテキスト表示とカーソル境界計算。", "a😀\u0301b🇯🇵🇺🇸e\u0301x",
	// mapping_test.odin
	"こんにちはカナ漢字", "e\u0301x👨\u200D👩\u200D👧 שלום abc", "が\u3099😀\u0301z",
	// contract_test.odin
	"\x7f", "\xc2\x80", "\xdf\xbf", "\xe0\xa0\x80", "\xed\x9f\xbf", "\xee\x80\x80", "\xef\xbf\xbf", "\xf0\x90\x80\x80",
	"\xf4\x8f\xbf\xbf", "\xc2\x86", "\xc2\x84", "\xe2\x80\xa7", "\xe2\x80\xaa", "Mg",
	// tabs, ligatures, marks that reorder glyphs, and controls that change direction
	"\tif x {\t\treturn\t}", "a\t", "AVATAR To. Wa fi ffl -> != >= ===", "कि किताब क्षत्रिय", "தமிழ் கொ", "ខ្មែរ",
	"กำลังไป ที่นี่", "한글 \u1112\u1161\u11AB", "a\u200Bb\u00ADc\u200Cd\u200De", "\u200Fabc", "abc\u200F", "\u200Eabc def",
	"\u202Babc def\u202C", "a\u200E\U0001F3FDb", ".\u200E\U0001F3FDl-\u200B",
	"7\u200Fé>7ก", "1\u200FL\U0001F468\u0F71-\U0001F3FD", "'-\u1820\u2067\u200D\u180Eカ\u200Fำ\u2069 ", "\u200E_\u0F71\u2067f\u2067ำカ\"\u1820\u2009", "\u2067abc\u2069 def", "\u202Eabc\u202C", "x\u0651y", "\u0301a", "   ", "12:34 (56) [78]",
	// soft hyphen, and system font lines that open with full-width punctuation
	"（y.\u00ADl=\"", "「y\u0301, 、", "「TéT ", "（aWV", "（\u200B\U0001F3FD7、\U0001F1EFi", "【a\u200B1.", "《yA、L", "“\u200B\U0001F3FDカ,「i\u0301",
	"‘f-", "｛féW",
}

// Compares every stop with the per-index query. Returns false after the first difference.
@(private = "file")
stops_equal_oracle :: proc(t: ^testing.T, value, family: string, size: f64) -> bool {
	line: Line
	err := line_init(&line, value, family, size)
	if !testing.expectf(t, err == .None, "line_init(%q, %q, %v): %v", value, family, size, err) {
		return false
	}
	defer line_destroy(&line)
	for stop in line_stops(&line) {
		p, s: f64
		if line.ct_line != nil {
			secondary: CG.Float
			p = f64(CT.LineGetOffsetForStringIndex(line.ct_line, CF.Index(stop.utf16_offset), &secondary))
			s = f64(secondary)
		}
		if !testing.expectf(
			t,
			stop.primary == p && stop.secondary == s && stop.has_secondary == (abs(s - p) > 1e-6),
			"%q %q %v unit %d: got %v %v %v, want %v %v",
			value, family, size, stop.utf16_offset, stop.primary, stop.secondary, stop.has_secondary, p, s,
		) {
			return false
		}
	}
	return true
}

@(test)
line_stops_equal_per_index_offsets :: proc(t: ^testing.T) {
	long := strings.repeat("if (a != b) { office += ffi; } // 𠮷 ", 8, context.temp_allocator) // a long line
	for family in ([]string{"Menlo", "", "Hoefler Text", "Zapfino", "Courier", "Apple Color Emoji"}) {
		for size in ([]f64{13, 16.5}) {
			for value in FIXTURES {
				if !stops_equal_oracle(t, value, family, size) {
					return
				}
			}
			if !stops_equal_oracle(t, long, family, size) {
				return
			}
		}
	}
}

// Deterministic mixtures of scripts, marks, joiners and direction controls.
@(test)
line_stops_equal_per_index_offsets_for_mixtures :: proc(t: ^testing.T) {
	pieces := [?]string {
		"a", "f", "i", "l", "T", "o", "A", "V", " ", " ", "\t", ".", "(", "-", ">", "=", "1", "é", "\u0301", "\u3099",
		"か", "漢", "。", "😀", "👨", "\u200D", "\uFE0F", "\u20E3", "🇯", "🏽", "ש", "ל", "م", "ر", "\u0651", "क", "\u093F",
		"\u094D", "ก", "\u0E33", "\u1112", "\u1161", "\u200B", "\u200E", "\u200F", "\u00AD", "\u202F", "\u3000",
	}
	state := u64(0x9E3779B97F4A7C15)
	builder := strings.builder_make(context.temp_allocator)
	for round in 0 ..< 3000 {
		strings.builder_reset(&builder)
		// Every other round draws from the left-to-right prefix only, so the one-pass path is exercised.
		limit := u64(len(pieces)) if round % 2 == 0 else 30
		state = state * 6364136223846793005 + 1442695040888963407
		for _ in 0 ..< int(state >> 33 % 24) + 1 {
			state = state * 6364136223846793005 + 1442695040888963407
			strings.write_string(&builder, pieces[(state >> 33) % limit])
		}
		value := strings.to_string(builder)
		line: Line
		if line_init(&line, value, "Menlo", 14) != .None {
			continue // inputs that line_init refuses are covered by the contract tests
		}
		line_destroy(&line)
		if !stops_equal_oracle(t, value, "" if round % 3 == 0 else "Menlo", 14) {
			return
		}
	}
}

@(test)
ascii_line_asks_for_almost_no_offsets :: proc(t: ^testing.T) {
	value := strings.repeat("let value = f(a, b); ", 58, context.temp_allocator)[:1200]
	line: Line
	mapping_work = {}
	if !testing.expect_value(t, line_init(&line, value, "Menlo", 14), Error.None) {
		return
	}
	defer line_destroy(&line)
	testing.expect_value(t, len(line_stops(&line)), 1201)
	testing.expectf(t, mapping_work.offset_queries <= 2, "%d offset queries", mapping_work.offset_queries)

	// A line the pass cannot judge asks for every stop: the counter counts.
	other: Line
	mapping_work = {}
	if !testing.expect_value(t, line_init(&other, "a\u00ADb", "Menlo", 14), Error.None) {
		return
	}
	defer line_destroy(&other)
	testing.expect_value(t, mapping_work.offset_queries, len(line_stops(&other)))
}

@(test)
line_init_refuses_a_non_finite_run_position :: proc(t: ^testing.T) {
	defer non_finite_stop = 0
	for n in ([]int{1, 3}) {
		non_finite_stop = n
		line: Line
		testing.expect_value(t, line_init(&line, "abc", "Menlo", 13), Error.Native)
		testing.expect(t, line.stops == nil && line.ct_line == nil, "a refused line kept state")
		line_destroy(&line)
	}
}
