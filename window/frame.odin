package window

// GPU completion accounting, metrics validation and frame decisions. All
// procedures here are platform independent so windowless tests exercise them.

import "base:intrinsics"
import "core:math"
import "core:sync"

// Written by Metal completion threads, read on the main thread. Fixed address; no
// borrowed frame memory, AppKit object or user pointer is ever captured.
Gpu_Stats :: struct {
	submitted: u32, // incremented on the main thread before commit
	finished:  u32, // incremented last by the completion handler
	completed: u32, // finished with status Completed
	failed:    u32, // finished with any other status
	err_state: u32, // 0 none, 1 writing, 2 text valid (published)
	err_len:   int,
	err_text:  [DIAG_CAPACITY]u8,
}

// Checked, nonwrapping increment. False when the counter is saturated.
counter_inc :: proc(p: ^u32) -> bool {
	for {
		old := sync.atomic_load(p)
		if old == max(u32) {
			return false
		}
		if _, ok := sync.atomic_compare_exchange_weak(p, old, old + 1); ok {
			return true
		}
	}
}

// Records one finished command buffer. Completed counts as success; any other status
// is a failure whose first diagnostic is claimed atomically. `finished` is the last
// shared access, which teardown waits for. Safe from any thread.
@(private)
gpu_record :: proc "contextless" (s: ^Gpu_Stats, ok: bool, text: string) {
	if ok {
		intrinsics.atomic_add(&s.completed, 1)
	} else {
		if _, won := intrinsics.atomic_compare_exchange_strong(&s.err_state, 0, 1); won {
			n := min(len(text), len(s.err_text))
			for i in 0 ..< n {
				s.err_text[i] = text[i]
			}
			s.err_len = n
			intrinsics.atomic_store_explicit(&s.err_state, 2, .Release)
		}
		intrinsics.atomic_add(&s.failed, 1)
	}
	intrinsics.atomic_add_explicit(&s.finished, 1, .Release)
}

// Consistent view of the counters. Reads `finished` with acquire semantics before the
// results. A total count alone cannot identify one frame while later submissions
// remain outstanding.
gpu_stats_snapshot :: proc(s: ^Gpu_Stats) -> Gpu_Snapshot {
	sub1 := sync.atomic_load(&s.submitted)
	fin := intrinsics.atomic_load_explicit(&s.finished, .Acquire)
	comp := sync.atomic_load(&s.completed)
	fail := sync.atomic_load(&s.failed)
	sub2 := sync.atomic_load(&s.submitted)
	snap := Gpu_Snapshot{submitted = sub2, finished = fin, completed = comp, failed = fail}
	snap.settled = sub1 == sub2 && fin == sub2 && comp == sub2 && fail == 0
	return snap
}

// First published diagnostic, copied out of the shared area.
gpu_error_text :: proc(s: ^Gpu_Stats, out: []u8) -> int {
	if intrinsics.atomic_load_explicit(&s.err_state, .Acquire) != 2 {
		return 0
	}
	n := min(s.err_len, len(out))
	copy(out[:n], s.err_text[:n])
	return n
}

gpu_outstanding :: proc(s: ^Gpu_Stats) -> bool {
	fin := intrinsics.atomic_load_explicit(&s.finished, .Acquire)
	return fin < sync.atomic_load(&s.submitted)
}

// ---- metrics ----------------------------------------------------------------

finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// Finite positive logical size and scale and representable positive pixel extent.
metrics_valid :: proc(m: Metrics) -> bool {
	return(
		finite(m.width) &&
		finite(m.height) &&
		finite(m.scale) &&
		m.width > 0 &&
		m.height > 0 &&
		m.scale > 0 &&
		m.pixel_w > 0 &&
		m.pixel_h > 0 \
	)
}

metrics_same :: proc(a, b: Metrics) -> bool {
	return a.width == b.width && a.height == b.height && a.scale == b.scale && a.pixel_w == b.pixel_w && a.pixel_h == b.pixel_h
}

// Pixel extent from a native drawable size, rejecting values that do not fit.
pixel_extent :: proc(w, h: f64) -> (pw, ph: int, ok: bool) {
	if !finite(w) || !finite(h) || !(w >= 1) || !(h >= 1) || w > 1.0e9 || h > 1.0e9 {
		return 0, 0, false
	}
	return int(w), int(h), true
}

// ---- frame validation --------------------------------------------------------

// What the native draw procedure found in one view cycle.
Frame_Probe :: struct {
	has_pass:       bool,
	has_drawable:   bool,
	has_texture:    bool,
	attach_matches: bool, // attachment 0 texture is the drawable's texture
	tex_w, tex_h:   int,
	device_ok:      bool,
	format_ok:      bool,
	samples_ok:     bool,
	logical_ok:     bool, // finite positive logical size
	stale:          bool, // texture extent differs from the sampled drawable size
}

// Skips are transient and retain the dirty request; contract violations fail the run.
frame_decide :: proc(p: Frame_Probe) -> Frame_Decision {
	if !p.has_pass || !p.has_drawable || !p.has_texture {
		return .Skip
	}
	if !p.attach_matches {
		return .Skip
	}
	if p.tex_w <= 0 || p.tex_h <= 0 {
		return .Skip
	}
	if !p.logical_ok || p.stale {
		return .Skip
	}
	if !p.device_ok || !p.format_ok || !p.samples_ok {
		return .Fail
	}
	return .Draw
}
