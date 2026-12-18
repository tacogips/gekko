#+test
package gekko_pixel_buffer_decisions

import "core:testing"

// Select the first failing row from the design table. Only identity-checked
// integrity failures can change the latch. Check the whole record each time.
@(test)
test_pass_probe_grid :: proc(t: ^testing.T) {
	count := 0
	for phase in Pass_Phase {
		for prior in Status {
			for mask in 0 ..< 64 {
				p := Pass_Admission{
					mask&1 != 0, mask&2 != 0, mask&4 != 0,
					mask&8 != 0, mask&16 != 0, mask&32 != 0,
				}
				s := Pass_State{phase, max(u64), 42, prior, true}
				expected := s
				rows := [?]bool{
					p.main_thread, phase != .Idle, phase == .Body,
					p.cell_matches, p.id_matches, p.cell_intact,
					p.renderer_matches, p.renderer_intact,
				}
				errors := [len(rows)]Status{
					.Owner, .Closed, .Busy, .Owner, .Stale, .Stale, .Owner, .Owner,
				}
				result := prior
				for ok, row in rows {
					if ok {continue}
					result = errors[row]
					if prior == .Ok && (row == 5 || row == 7) {
						expected.first_error = result
					}
					break
				}
				got := pass_admit(&s, p)
				testing.expectf(t, got == result && s == expected,
				                "phase=%v prior=%v mask=%d result=%v state=%v", phase, prior, mask, got, s)
				count += 1
			}
		}
	}
	testing.expect(t, count == 6*23*64)
}
