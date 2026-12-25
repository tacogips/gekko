#+build darwin
#+test
package gekko_text

// Font and fit against independent measurements: every expected break comes from
// measuring prefixes with line_init, never from fit itself.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import CT "core:sys/darwin/CoreText"

@(private = "file")
SIZE :: 13.0

@(private = "file")
TEXTS := [11]string {
	"The quick brown fox jumps over the lazy dog, and then it keeps running across the field until dusk falls.",
	"AVAVA To Wa Ye. LT WAVY Type AVATAR Tokyo, WAVE after WAVE of Yawning Toads.",
	"吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。",
	"في البدء كانت الكلمة، ثم صار النص العربي يتصل حرفا بحرف حتى يكتمل السطر الطويل جدا.",
	"Hi 👨‍👩‍👧‍👦 there 👍🏽 and 🏳️‍🌈 again 👩‍🚀👩‍🚀 ok 🙂🙂🙂 done 🎉 end",
	"नमस्ते दुनिया, यह एक लंबी पंक्ति है जिसमें संयुक्ताक्षर क्षत्रिय और श्रद्धा शामिल हैं।",
	"🇯🇵🇺🇸🇫🇷🇩🇪🇬🇧🇮🇹🇨🇦🇧🇷🇮🇳🇰🇷🇪🇸🇲🇽🇳🇱🇸🇪🇨🇭🇦🇺",
	"Mixed שלום עולם direction مرحبا with English 123 words and עוד טקסט here.",
	"e\u0301a\u0300o\u0302u\u0308 n\u0303 c\u0327 e\u0301e\u0301 combining marks a\u030A over and over again e\u0301",
	"ภาษาไทยเป็นภาษาที่ไม่มีการเว้นวรรคระหว่างคำ ทำให้การตัดบรรทัดทำได้ยากกว่าภาษาอื่น",
	"iiiiiiiiiiiiiiiiiiiiiiiiiillllllllllllllllllllllll.,.,.,.,.,.,.,;;;;;;||||||||||||||||",
}

@(private = "file")
advance_of :: proc(s: string) -> f64 {
	line: Line
	if line_init(&line, s, "", SIZE) != .None {return math.nan_f64()}
	defer line_destroy(&line)
	return line.metrics.advance
}

// Cluster boundaries of the whole text, 0 first, and the measured width up to each.
@(private = "file")
clusters :: proc(t: ^testing.T, s: string) -> (cuts: []int, widths: []f64) {
	line: Line
	testing.expect_value(t, line_init(&line, s, "", SIZE), Error.None)
	defer line_destroy(&line)
	stops := line_stops(&line)
	cuts = make([]int, len(stops), context.temp_allocator)
	widths = make([]f64, len(stops), context.temp_allocator)
	for stop, i in stops {
		cuts[i] = stop.byte_offset
		if i > 0 {widths[i] = advance_of(s[:stop.byte_offset])}
	}
	return
}

// Bukko's text_wrapped search over scalars, floored to a cluster boundary.
@(private = "file")
scalar_search :: proc(s: string, width: f64, cuts: []int) -> int {
	offsets := make([dynamic]int, context.temp_allocator)
	for _, i in s {append(&offsets, i)}
	append(&offsets, len(s))
	n := len(offsets) - 1
	lo, hi := min(1, n), n
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if advance_of(s[:offsets[mid]]) <= width {lo = mid} else {hi = mid - 1}
	}
	best := cuts[1]
	for cut in cuts[1:] {
		if cut <= offsets[lo] {best = cut}
	}
	return best
}

@(test)
font_matches_line_init :: proc(t: ^testing.T) {
	for s, i in TEXTS {
		font: Font
		testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
		a, b: Line
		testing.expect_value(t, line_init(&a, s, "", SIZE), Error.None)
		testing.expect_value(t, line_init_font(&b, s, &font), Error.None)
		m, err := font_measure(&font, s)
		testing.expect_value(t, err, Error.None)
		testing.expectf(t, a.metrics == b.metrics && a.metrics == m, "text %d metrics %v %v %v", i, a.metrics, b.metrics, m)
		testing.expectf(t, a.family == b.family && font.family == a.family && a.size == b.size, "text %d family", i)
		testing.expectf(t, len(a.stops) == len(b.stops), "text %d stop count", i)
		for stop, k in a.stops {
			if k < len(b.stops) {testing.expectf(t, b.stops[k] == stop, "text %d stop %d", i, k)}
		}
		font_destroy(&font)
		font_destroy(&font)
		testing.expect(t, font == Font{})
		testing.expect(t, CT.FontGetAscent(b.font) > 0 && line_metrics(&b) == a.metrics, "the line lost its font")
		line_destroy(&a)
		line_destroy(&b)
	}
	font: Font
	m, err := font_measure(&font, "a")
	testing.expect(t, err == .Not_Ready && m == {})
	testing.expect_value(t, font_init(&font, "", 0), Error.Bad_Size)
	testing.expect_value(t, font_init(&font, "\xff", SIZE), Error.Invalid_UTF8)
	testing.expect(t, font == Font{})
}

@(test)
fit_breaks_where_it_must :: proc(t: ^testing.T) {
	font: Font
	testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
	defer font_destroy(&font)
	single := 0
	for s, i in TEXTS {
		defer free_all(context.temp_allocator)
		cuts, widths := clusters(t, s)
		n := len(cuts) - 1
		for j in 0 ..< 55 {
			width := 4.0 + f64(j) * 11.0
			got, err := fit(s, &font, width)
			testing.expect_value(t, err, Error.None)
			valid, count, only := false, 0, 0
			for k in 1 ..= n {
				if (widths[k] <= width || k == 1) && (k == n || widths[k + 1] > width) {
					count, only = count + 1, cuts[k]
					valid = valid || cuts[k] == got.end
				}
			}
			testing.expectf(t, valid, "text %d width %v: end %d breaks the contract", i, width, got.end)
			testing.expectf(t, got.advance == advance_of(s[:got.end]), "text %d width %v: advance", i, width)
			testing.expectf(t, got.whole == (got.end == len(s)) && got.over == (widths[1] > width), "text %d width %v: flags", i, width)
			if count != 1 {continue}
			// Where no longer cluster prefix is narrower, the search has one answer.
			growing := true
			for k in 1 ..= n {growing = growing && widths[k] >= widths[k - 1]}
			if !growing {continue}
			single += 1
			want := scalar_search(s, width, cuts)
			testing.expectf(t, got.end == want && got.end == only, "text %d width %v: end %d, search %d", i, width, got.end, want)
		}
	}
	testing.expectf(t, single >= 400, "only %d cases compared with the search", single)
}

// Bukko's two word rules on a break `end`, from the white space before it.
@(private = "file")
wrap_lines :: proc(t: ^testing.T, font: ^Font, s: string, width: f64, panel, use_fit: bool) -> [dynamic]int {
	breaks := make([dynamic]int, context.temp_allocator)
	at := 0
	for at < len(s) {
		rest := s[at:]
		end, space, after := 0, -1, -1
		whole := false
		if use_fit {
			got, err := fit(rest, font, width)
			testing.expect_value(t, err, Error.None)
			end, space, after, whole = got.end, got.space, got.after, got.whole
		} else {
			whole = advance_of(rest) <= width
			if !whole {
				cuts, _ := clusters(t, rest)
				end = scalar_search(rest, width, cuts)
				for i in 0 ..< end {
					if rest[i] == ' ' {space, after = i, i + 1}
				}
			}
		}
		if whole {
			append(&breaks, len(s))
			break
		}
		cut := end
		if panel {
			if space > 0 && space >= end / 2 {cut = after}
		} else if space > 0 {
			cut = space
		}
		at += cut
		if !panel {
			for at < len(s) && s[at] == ' ' {at += 1}
		}
		append(&breaks, at)
	}
	return breaks
}

@(test)
fit_word_rules :: proc(t: ^testing.T) {
	font: Font
	testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
	defer font_destroy(&font)
	s := strings.concatenate({TEXTS[0], " ", TEXTS[0], " Pneumonoultramicroscopicsilicovolcanoconiosis is long."}, context.temp_allocator)
	defer free_all(context.temp_allocator)
	for width in ([3]f64{40, 300, 620}) {
		for panel in ([2]bool{false, true}) {
			want := wrap_lines(t, &font, s, width, panel, false)
			got := wrap_lines(t, &font, s, width, panel, true)
			testing.expectf(t, len(want) == len(got), "width %v panel %v: %v != %v", width, panel, got[:], want[:])
			for w, i in want {
				if i < len(got) {testing.expectf(t, got[i] == w, "width %v panel %v line %d: %d != %d", width, panel, i, got[i], w)}
			}
		}
	}
}

@(test)
fit_giant_cluster :: proc(t: ^testing.T) {
	font: Font
	testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
	defer font_destroy(&font)
	marks := strings.repeat("\u0301", 40, context.temp_allocator)
	s := strings.concatenate({"e", marks, "xyz"}, context.temp_allocator)
	defer free_all(context.temp_allocator)
	got, err := fit(s, &font, 1)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got.end, 1 + len(marks))
	testing.expect(t, got.over && !got.whole)
	testing.expect(t, got.space == -1 && got.after == -1)
}

@(test)
fit_lines_cover_the_text :: proc(t: ^testing.T) {
	font: Font
	testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
	defer font_destroy(&font)
	for s, i in TEXTS {
		for width in ([3]f64{1, 57, 240}) {
			at := 0
			for at < len(s) {
				got, err := fit(s[at:], &font, width)
				testing.expect_value(t, err, Error.None)
				if got.end <= 0 {testing.expectf(t, false, "text %d width %v: no progress at %d", i, width, at); break}
				testing.expect(t, utf8.valid_string(s[at:at + got.end]))
				at += got.end
			}
			testing.expectf(t, at == len(s), "text %d width %v: consumed %d of %d", i, width, at, len(s))
		}
	}
	empty, err := fit("", &font, 10)
	testing.expect(t, err == .None && empty == Fit{space = -1, after = -1, whole = true})
}

when TEXT_COUNT_WORK {
	@(test)
	fit_cost :: proc(t: ^testing.T) {
		font: Font
		testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
		defer font_destroy(&font)
		defer free_all(context.temp_allocator)
		s := strings.repeat("lorem ipsum dolor sit ", 500, context.temp_allocator) // 2000 words
		work_fonts, work_probes, work_windows = 0, 0, 0
		at, lines := 0, 0
		for at < len(s) {
			probes, windows := work_probes, work_windows
			got, err := fit(s[at:], &font, 300)
			testing.expect_value(t, err, Error.None)
			if got.end <= 0 {break}
			// At most 256 clusters in a window: 2 * ceil(log2(257)) + 2.
			testing.expectf(t, work_probes - probes <= 20 && work_windows - windows <= 2,
				"line %d: %d probes, %d windows", lines, work_probes - probes, work_windows - windows)
			at += got.end
			lines += 1
		}
		testing.expect(t, at == len(s) && lines > 100)
		testing.expectf(t, work_fonts == 0, "%d fonts created while wrapping", work_fonts)
		testing.expectf(t, work_probes <= lines * 5, "%d probes for %d lines", work_probes, lines)

		big := strings.repeat("word ", (1 << 20) / 5, context.temp_allocator)
		cost :: proc(t: ^testing.T, s: string, font: ^Font) -> [2]int {
			probes, windows := work_probes, work_windows
			_, err := fit(s, font, 300)
			testing.expect_value(t, err, Error.None)
			return {work_probes - probes, work_windows - windows}
		}
		testing.expect_value(t, cost(t, big, &font), cost(t, big[:4096], &font))
		testing.expect_value(t, work_fonts, 0)
	}
}

@(private = "file")
Limited :: struct {backing: runtime.Allocator, remaining: int}

// Fails every allocation after the first `remaining`.
@(private = "file")
limited_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Limited)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {return nil, .Out_Of_Memory}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
fit_refuses :: proc(t: ^testing.T) {
	font, unready: Font
	testing.expect_value(t, font_init(&font, "", SIZE), Error.None)
	defer font_destroy(&font)
	for width in ([5]f64{0, -1, math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		got, err := fit("abc", &font, width)
		testing.expect(t, err == .Bad_Input && got == Fit{})
	}
	got, err := fit("abc", &unready, 10)
	testing.expect(t, err == .Not_Ready && got == Fit{})
	got, err = fit("ab\xffcd", &font, 100)
	testing.expect(t, err == .Invalid_UTF8 && got == Fit{})
	got, err = fit("ab\ncd", &font, 100)
	testing.expect(t, err == .Hard_Break && got == Fit{})

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	reached := false
	// A window that must grow, so that failures hit both attempts.
	long := strings.repeat("i", 600, context.temp_allocator)
	defer free_all(context.temp_allocator)
	for limit in 0 ..< 64 {
		fa := Limited{backing = mem.tracking_allocator(&track), remaining = limit}
		alloc := runtime.Allocator{procedure = limited_proc, data = &fa}
		result, ferr := fit(long, &font, 400, alloc)
		testing.expectf(t, len(track.allocation_map) == 0, "limit %d leaked %d", limit, len(track.allocation_map))
		if ferr == .None {
			reached = true
			break
		}
		testing.expectf(t, ferr == .Allocation && result == Fit{}, "limit %d: %v", limit, ferr)
	}
	testing.expect(t, reached, "an unconstrained run must complete")
	testing.expect_value(t, len(track.bad_free_array), 0)
}
