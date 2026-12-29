#+test
package gekko_svg_markup

import "../../container"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private)
PLOT :: #load("../../../tests/nested_svg/files/plot.svg", string)

@(private)
FLAT_PLOT :: #load("../../../tests/nested_svg/files/plot_flat.svg", string)

@(private)
closed :: proc(t: ^testing.T, encoded: []u8, expected_elements := 0) {
	prepared, report, err := prepare(encoded)
	defer prepared_destroy(&prepared)
	if !testing.expectf(t, err == .None, "prepare: %v %v", err, report) {return}
	if expected_elements > 0 {testing.expect_value(t, report.expanded_elements, expected_elements)}
	output := string(prepared.bytes)
	reread := Document{source = output}
	parse_err := read(&reread, expanded = true)
	testing.expectf(t, parse_err == .None && reread.uses == 0 && !reread.has_doctype &&
	                len(output) <= report.expanded_bytes && reread.elements <= report.expanded_elements &&
	                reread.depth <= report.depth,
	                "output must be closed: %v, bytes=%d elements=%d depth=%d bound=%v",
	                parse_err, len(output), reread.elements, reread.depth, report)
	if len(output) <= MAX_BYTES && reread.elements <= MAX_ELEMENTS && reread.depth <= MAX_DEPTH {
		testing.expect_value(t, check(prepared.bytes), container.Error.None)
	}
	if prepared.owned != nil {testing.expect(t, !strings.contains(output, "<!"), "rewritten output contains a declaration or comment")}
}

@(private)
random_step :: proc(seed: ^u32, cap: int) -> int {
	seed^ ~= seed^ << 13
	seed^ ~= seed^ >> 17
	seed^ ~= seed^ << 5
	return int(seed^ % u32(cap))
}

@(test)
output_is_closed :: proc(t: ^testing.T) {
	for pair in DRAWING_CASES {closed(t, bytes_of(svg_body(pair.source)))}
	for document in ([?]string{PLOT, FLAT_PLOT}) {closed(t, bytes_of(document))}
	buf: [4096]u8
	closed(t, bytes_of(doubling(buf[:], 12)))
	seed: u32 = 0x67de1083
	for _ in 0..<2000 {
		at := copy(buf[:], ROOT+"<defs>")
		costs: [7]int
		total := 2
		levels := 2+random_step(&seed, len(costs)-1)
		for i in 0..<levels {
			at += len(fmt.bprintf(buf[at:], `<g id="g%d"><rect/>`, i))
			costs[i] = 2
			if i > 0 {
				for _ in 0..<1+random_step(&seed, 3) {
					child := random_step(&seed, i)
					at += len(fmt.bprintf(buf[at:], `<use href="#g%d" x="%d"/>`, child, random_step(&seed, 10)))
					costs[i] += 2+costs[child]
				}
			}
			at += copy(buf[at:], "</g>")
			total += costs[i]
		}
		at += len(fmt.bprintf(buf[at:], `</defs><use href="#g%d"/>%s`, levels-1, END))
		closed(t, buf[:at], total+2+costs[levels-1])
	}
}

@(private)
next_damage_name :: proc(s: string, at: int) -> int {
	next := at
	if next > 0 && plain_name(s[next-1]) {
		for next < len(s) && plain_name(s[next]) {next += 1}
	}
	for next < len(s) && !name_start(s[next]) {next += 1}
	return next
}

@(private)
damage_name_end :: proc(s: string, at: int) -> int {
	end := at+1
	for end < len(s) && plain_name(s[end]) {end += 1}
	return end
}

@(private)
damage :: proc(buf: []u8, source: string, seed: ^u32, action: int) -> []u8 {
	first := random_step(seed, len(source))
	count := 1+random_step(seed, min(len(source)-first, 24))
	last := first+count
	size := copy(buf, source[:first])
	switch action {
	case 0:
		for _ in first..<last {
			buf[size] = u8(random_step(seed, 256))
			size += 1
		}
	case 1: // Delete the selected bytes.
	case 2:
		size += copy(buf[size:], source[first:last])
		size += copy(buf[size:], source[first:last])
	case 3:
		// Choose two non-overlapping complete names in the file.
		begin := next_damage_name(source, first)
		if begin == len(source) {return buf[:copy(buf, source)]}
		end := damage_name_end(source, begin)
		second := next_damage_name(source, end+random_step(seed, len(source)-end+1))
		if second == len(source) {return buf[:copy(buf, source)]}
		second_end := damage_name_end(source, second)
		size = copy(buf, source[:begin])
		size += copy(buf[size:], source[second:second_end])
		size += copy(buf[size:], source[end:second])
		size += copy(buf[size:], source[begin:end])
		last = second_end
	}
	size += copy(buf[size:], source[last:])
	return buf[:size]
}

@(test)
damaged_input :: proc(t: ^testing.T) {
	seed: u32 = 0xb7d51c23
	buf: [4096]u8
	for fixture in ([?]string{PLOT, FLAT_PLOT}) {
		source := trim(fixture)
		for i in 0..<len(source) {
			testing.expectf(t, check(bytes_of(source[:i])) != .None, "accepted unfinished document at %d", i)
		}
		for i in 0..<10_000 {
			encoded := damage(buf[:], source, &seed, i % 4)
			prepared, report, err := prepare(encoded)
			defer prepared_destroy(&prepared)
			if err == .None {
				testing.expect(t, len(prepared.bytes) > 0 && report.reason == .None)
			} else {
				testing.expect(t, prepared.bytes == nil && prepared.owned == nil)
			}
		}
	}
}

@(private)
Failure_Allocator :: struct {
	backing: mem.Allocator,
	fail_at, calls, live: int,
}

@(private)
fail_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	// lifetime: the test owns the fail point for the inspect or prepare call and cleanup.
	owner := (^Failure_Allocator)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		index := owner.calls
		owner.calls += 1
		if index == owner.fail_at {return nil, .Out_Of_Memory}
	}
	result, err := owner.backing.procedure(owner.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil {
		if allocating {owner.live += 1}
		if mode == .Free {owner.live -= 1}
	}
	return result, err
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	for publishing in ([2]bool{false, true}) {
		allocations := 4 if publishing else 3
		for fail_at in 0..=allocations {
			owner := Failure_Allocator{backing = context.allocator, fail_at = fail_at}
			// lifetime: owner lives until prepared_destroy returns.
			allocator := mem.Allocator{fail_allocation, &owner}
			prepared: Prepared
			report: Report
			err: container.Error
			if publishing {
				prepared, report, err = prepare(bytes_of(PLOT), allocator)
			} else {
				report, err = inspect(bytes_of(PLOT), allocator)
			}
			want := container.Error.Out_Of_Memory if fail_at < allocations else container.Error.None
			testing.expect_value(t, err, want)
			testing.expect_value(t, report.reason, Reason.None)
			if err != .None {testing.expect(t, prepared.bytes == nil && prepared.owned == nil)}
			prepared_destroy(&prepared)
			testing.expect_value(t, owner.live, 0)
			testing.expect_value(t, owner.calls, min(fail_at+1, allocations))
		}
	}
	owner := Failure_Allocator{backing = context.allocator, fail_at = 0}
	// lifetime: the call borrows owner for the allocator probe.
	allocator := mem.Allocator{fail_allocation, &owner}
	_, err := inspect(bytes_of(ROOT+`<use href="external"/>`+END), allocator)
	testing.expect_value(t, err, container.Error.Unsupported)
	testing.expect_value(t, owner.calls, 0)
}
