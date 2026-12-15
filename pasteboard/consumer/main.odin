#+build darwin
package main

// External consumer of the pasteboard package. `exercise` uses only the public API
// (write, read, compare, free). In the repository this program is built for linkage only
// and is never run, because its `main` would address the user's general pasteboard.
// check.py runs it only from a staged copy where `main` is replaced by a fixture wrapper
// that binds a private disposable board and checks allocator balance.

import "core:fmt"
import "core:os"
import "core:thread"
import pb ".."

CAP :: 1 << 24

// Japanese, astral scalars, precomposed and combining sequences, embedded NUL and CRLF.
// Escapes keep each sequence unambiguous in the source.
ROUND_TRIPS :: [?]string {
	"日本語のテキスト、こんにちは世界",
	"\U0001F600\U0001D11E\U00010000\U0010FFFF",
	"é é あ゙ 각",
	"a\x00b\x00",
	"\x00",
	"\r\n\r\n\n\r",
	"\xEF\xBB\xBFbom",
}

Off_Main :: struct {
	write_err: pb.Error,
	read_err:  pb.Error,
	read_data: []u8,
	present:   bool,
}

off_main :: proc(p: ^Off_Main) {
	p.write_err = pb.write_text("must never be published")
	p.read_data, p.present, p.read_err = pb.read_text({})
}

SAMPLE :: "日本語 😀 é é \x00 end\r\n "

fail :: proc(what: string, args: ..any) -> bool {
	fmt.eprintf("consumer: ")
	fmt.eprintfln(what, ..args)
	return false
}

exercise :: proc() -> bool {
	allocator := context.allocator
	if e := pb.write_text(SAMPLE); e != .None {
		return fail("write: %v", e)
	}
	data, present, err := pb.read_text(allocator)
	if err != .None || !present {
		return fail("read: %v present=%v", err, present)
	}
	same := string(data) == SAMPLE
	delete(data, allocator)
	if !same {
		return fail("round trip changed the bytes")
	}

	// Rejected input leaves the previous text in place.
	bad := [?]u8{0xC0, 0x80}
	if e := pb.write_text(string(bad[:])); e != .Invalid_UTF8 {
		return fail("invalid input returned %v", e)
	}
	data, present, err = pb.read_text(allocator)
	if err != .None || !present || string(data) != SAMPLE {
		delete(data, allocator)
		return fail("rejected write disturbed the text")
	}
	delete(data, allocator)

	// An oversized value is refused before anything is cleared. The bound is checked
	// before the content, so zero bytes (valid UTF-8) prove the bound itself.
	huge := make([]u8, CAP + 1)
	big_err := pb.write_text(string(huge))
	delete(huge)
	if big_err != .Too_Large {
		return fail("oversized write returned %v", big_err)
	}
	data, present, err = pb.read_text(allocator)
	if err != .None || !present || string(data) != SAMPLE {
		delete(data, allocator)
		return fail("oversized write disturbed the text")
	}
	delete(data, allocator)

	// Off the main thread both operations are refused and nothing is published.
	probe: Off_Main
	th := thread.create_and_start_with_poly_data(&probe, off_main)
	if th == nil {
		return fail("worker thread did not start")
	}
	thread.join(th)
	thread.destroy(th)
	if probe.write_err != .Wrong_Thread || probe.read_err != .Wrong_Thread || probe.present || probe.read_data != nil {
		return fail("worker results: write=%v read=%v present=%v", probe.write_err, probe.read_err, probe.present)
	}
	data, present, err = pb.read_text(allocator)
	if err != .None || !present || string(data) != SAMPLE {
		delete(data, allocator)
		return fail("a worker call disturbed the text")
	}
	delete(data, allocator)

	// Exact round trips; each result is an independent allocation freed exactly once.
	for value, i in ROUND_TRIPS {
		if we := pb.write_text(value); we != .None {
			return fail("value %d write: %v", i, we)
		}
		got, there, gerr := pb.read_text(allocator)
		if gerr != .None || !there {
			return fail("value %d read: %v present=%v", i, gerr, there)
		}
		again, _, _ := pb.read_text(allocator)
		equal := string(got) == value && string(again) == value && raw_data(got) != raw_data(again)
		delete(got, allocator)
		delete(again, allocator)
		if !equal {
			return fail("value %d changed or shared storage", i)
		}
	}

	// Present but empty is distinct from absent and from failure.
	if e := pb.write_text(""); e != .None {
		return fail("empty write: %v", e)
	}
	data, present, err = pb.read_text(allocator)
	if err != .None || !present || data != nil {
		delete(data, allocator)
		return fail("empty read: err=%v present=%v", err, present)
	}

	// A missing allocator is reported only when bytes would need one.
	if e := pb.write_text("x"); e != .None {
		return fail("write x: %v", e)
	}
	data, present, err = pb.read_text({})
	if err != .Allocation || present || data != nil {
		delete(data, allocator)
		return fail("zero allocator: err=%v present=%v", err, present)
	}
	return true
}

main :: proc() {
	os.exit(0 if exercise() else 1)
}
