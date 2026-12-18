package main

// Lean differential vector feeder. Reads rows of 14 space-delimited
// input columns (Sample fields in declaration order, then frameEqual)
// and prints the same 17-column rows as `lean --run
// window/fixture/proofs/Fixture.lean`, computing only the verdicts
// (fresh, ready, restored with the fixed saved tuple 2,320,180) through
// the production policy procedures. Expected verdicts are never read.
// Exit 0 ok, 1 malformed input, 2 usage.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import pol "../policy"

parse_u64 :: proc(s: string) -> (u64, bool) {
	v, ok := strconv.parse_u64(s, 10)
	if !ok || fmt.tprintf("%d", v) != s {
		return 0, false
	}
	return v, true
}

bit :: proc(b: bool) -> u64 {
	return 1 if b else 0
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintfln("usage: %s INPUT_FILE", os.args[0])
		os.exit(2)
	}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil {
		fmt.eprintfln("vectors: cannot read %s: %v", os.args[1], err)
		os.exit(1)
	}
	defer delete(data)
	saved := pol.Saved{backing = 2, width = 320, height = 180}
	for line in strings.split(string(data), "\n", context.temp_allocator) {
		if len(line) == 0 {
			continue
		}
		fields := strings.fields(line)
		if len(fields) != 14 {
			fmt.eprintfln("vectors: want 14 columns, got %d in %q", len(fields), line)
			os.exit(1)
		}
		nums: [14]u64
		for f, i in fields {
			v, ok := parse_u64(f)
			if !ok {
				fmt.eprintfln("vectors: bad unsigned integer %q", f)
				os.exit(1)
			}
			nums[i] = v
		}
		for i in ([?]int{8, 11, 12, 13}) {
			if nums[i] > 1 {
				fmt.eprintfln("vectors: bit column %d must be 0 or 1, got %d", i, nums[i])
				os.exit(1)
			}
		}
		s := pol.Sample {
			target = nums[0], backing = nums[1], width = nums[2], height = nums[3],
			px = nums[4], py = nums[5], base_rev = nums[6], rev = nums[7],
			changed = nums[8] == 1, floor_seq = nums[9], seq = nums[10],
			presented = nums[11] == 1, coherent = nums[12] == 1,
		}
		frame_eq := nums[13] == 1
		fmt.printfln("%d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d",
			s.target, s.backing, s.width, s.height, s.px, s.py, s.base_rev, s.rev,
			bit(s.changed), s.floor_seq, s.seq, bit(s.presented), bit(s.coherent), bit(frame_eq),
			bit(pol.fresh(s)), bit(pol.ready(s)), bit(pol.restored(saved, s, frame_eq)))
	}
}
