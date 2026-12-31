#+test
package window

// Fake completion credits only a window a fake backend owns.

import "core:sync"
import "core:testing"

@(private = "file")
untouched :: proc(t: ^testing.T, s: ^Gpu_Stats, what: string) {
	diag: [DIAG_CAPACITY]u8
	snap := gpu_stats_snapshot(s)
	err := sync.atomic_load(&s.err_state)
	testing.expectf(t, snap.completed == 0 && snap.failed == 0 && snap.finished == 0 && err == 0 && gpu_error_text(s, diag[:]) == 0,
		"%s credited completed=%d failed=%d finished=%d err=%d", what, snap.completed, snap.failed, snap.finished, err)
}

@(test)
fake_completion_needs_a_fake_backend :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	// Never started: no backend, or one that is not a fake's.
	other: Backend
	for backend in ([2]^Backend{nil, &other}) {
		w: Window
		w.b = backend
		fake_complete(&w, true)
		fake_complete(&w, false)
		untouched(t, &w.gpu, "fake_complete")
		for outcome in 1 ..= 2 {
			f.complete_on_commit = outcome
			f.b.frame_commit(&f.b, &w)
			untouched(t, &w.gpu, "frame_commit")
		}
	}
	// A copy of a fake's backend, as hosts that override hooks make it, still counts.
	copied := f.b
	w: Window
	w.b = &copied
	fake_complete(&w, true)
	f.complete_on_commit = 2
	copied.frame_commit(&copied, &w)
	diag: [DIAG_CAPACITY]u8
	testing.expect_value(t, sync.atomic_load(&w.gpu.completed), u32(1))
	testing.expect_value(t, sync.atomic_load(&w.gpu.failed), u32(1))
	testing.expect_value(t, sync.atomic_load(&w.gpu.finished), u32(2))
	testing.expect_value(t, string(diag[:gpu_error_text(&w.gpu, diag[:])]), "fake GPU error")
}
