#+build darwin
package main

// Prints the guard table of the production classifiers through the staged decision
// probes. STAGED ONLY. check.py compares it row for row with the table Lean evaluates
// from Bounds.lean, against independently generated expected keys. The probes take
// synthetic lengths, so no buffer is forged and no board is touched.
//
// Row format (one per line, fields separated by single spaces):
//   ROW cap n=.. | ok=.. signed=.. last=..
//   ROW gate main=.. bounded=.. valid=.. board=.. type=.. data=.. | clear=..
//   ROW write main=.. n=.. valid=.. board=.. type=.. data=.. | err=.. clear=..
//   ROW classify_read meta=.. dnil=.. n=.. bnil=.. proc=.. alloc=.. valid=.. |
//       step=.. err=.. present=.. acq=.. freed=.. trans=..
// The classify_read counts are what the classifiers decide, not allocations seen: they are
// filled in by the probe. The measured `ROW balance` and `ROW publish` rows come from the
// native fixture, which drives read_from and write_text on a disposable board.
// Booleans are 0/1. err uses the package Error order.

import "core:fmt"
import "core:mem"
import "core:os"
import pb ".."

LENGTHS :: [8]u64{0, 1, 16777215, 16777216, 16777217, 9223372036854775807, 9223372036854775808, 18446744073709551615}

b2i :: proc(b: bool) -> int {
	return 1 if b else 0
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	rows := 0
	for n in LENGTHS {
		ok, signed, last := pb.fixture_probe_cap(n)
		fmt.printfln("ROW cap n=%d | ok=%d signed=%d last=%d", n, b2i(ok), b2i(signed), b2i(last))
		rows += 1
	}
	for mask in 0 ..< 64 {
		f := [6]bool{mask & 1 != 0, mask & 2 != 0, mask & 4 != 0, mask & 8 != 0, mask & 16 != 0, mask & 32 != 0}
		clear_ok := pb.fixture_probe_gate(f[0], f[1], f[2], f[3], f[4], f[5])
		fmt.printfln(
			"ROW gate main=%d bounded=%d valid=%d board=%d type=%d data=%d | clear=%d",
			b2i(f[0]),
			b2i(f[1]),
			b2i(f[2]),
			b2i(f[3]),
			b2i(f[4]),
			b2i(f[5]),
			b2i(clear_ok),
		)
		rows += 1
	}
	for n in LENGTHS {
		for mask in 0 ..< 32 {
			main_ok, valid, board, type_ok, data := mask & 1 != 0, mask & 2 != 0, mask & 4 != 0, mask & 8 != 0, mask & 16 != 0
			err, cleared := pb.fixture_probe_write(main_ok, n, valid, board, type_ok, data)
			fmt.printfln(
				"ROW write main=%d n=%d valid=%d board=%d type=%d data=%d | err=%d clear=%d",
				b2i(main_ok),
				n,
				b2i(valid),
				b2i(board),
				b2i(type_ok),
				b2i(data),
				int(err),
				b2i(cleared),
			)
			rows += 1
		}
	}
	for meta in 0 ..< 3 {
		for n in LENGTHS {
			for mask in 0 ..< 16 {
				dnil, bnil, has_proc, valid := mask & 1 != 0, mask & 2 != 0, mask & 4 != 0, mask & 8 != 0
				for alloc in 0 ..< 4 {
					r := pb.fixture_probe_read(meta, dnil, n, bnil, has_proc, alloc, valid)
					fmt.printfln(
						"ROW classify_read meta=%d dnil=%d n=%d bnil=%d proc=%d alloc=%d valid=%d | step=%d err=%d present=%d acq=%d freed=%d trans=%d",
						meta,
						b2i(dnil),
						n,
						b2i(bnil),
						b2i(has_proc),
						alloc,
						b2i(valid),
						r.step,
						int(r.err),
						b2i(r.present),
						r.acq,
						r.freed,
						r.trans,
					)
					rows += 1
				}
			}
		}
	}
	fmt.printfln("ROWS total=%d", rows)

	code := 0
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("compare fixture: memory error: %d leaks, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
