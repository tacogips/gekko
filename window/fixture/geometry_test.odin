#+test
package fixture

// The begin preflight and the coherence resample judge the same native
// sizes. These drive both through the fake ops and pin the bits each
// one reports.

import "core:math"
import "core:testing"
import win "../"

Geometry_Case :: struct {
	name:      string,
	begin_bit: i64,
	sample_bit: i64,
	spoil:     proc(w: ^Fake_World),
}

geometry_cases :: proc() -> [10]Geometry_Case {
	return {
		{"backing scale not 1 or 2", 1, 2, proc(w: ^Fake_World) {w.snap.backing = 1.5}},
		{"backing scale not finite", 1, 2, proc(w: ^Fake_World) {w.snap.backing = math.nan_f64()}},
		{"bounds width not finite", 2, 4, proc(w: ^Fake_World) {w.snap.bounds.w = math.nan_f64()}},
		{"bounds height past the point limit", 2, 4, proc(w: ^Fake_World) {w.snap.bounds.h = 8193}},
		{"drawable width fractional", 4, 8, proc(w: ^Fake_World) {w.snap.drawable_w += 0.5}},
		{"drawable height infinite", 4, 8, proc(w: ^Fake_World) {w.snap.drawable_h = math.inf_f64(1)}},
		{"backing width not finite", 256, 16, proc(w: ^Fake_World) {w.backing_w = math.nan_f64()}},
		{"backing height not finite", 256, 16, proc(w: ^Fake_World) {w.backing_h = math.nan_f64()}},
		{"backing height off by one", 256, 16, proc(w: ^Fake_World) {w.backing_h += 1}},
		{"auto-resize turned off", 1024, 64, proc(w: ^Fake_World) {w.snap.auto_resize = false}},
	}
}

@(test)
geometry_refusal_moves_and_spends_nothing :: proc(t: ^testing.T) {
	for c in geometry_cases() {
		for occluded in ([2]bool{false, true}) {
			host: win.Window
			fw: Fake_World
			f: Fixture
			fw_setup(&f, &fw)
			c.spoil(&fw)
			fw.snap.occluded = occluded
			// Scale 2 would move the window if the preflight accepted.
			rep := begin(&f, &host, 2)
			want := c.begin_bit + (32 if occluded else 0)
			testing.expectf(t, rep.status == .Unsupported && rep.begin_diag == want, "%s: status %v diag %d want %d", c.name, rep.status, rep.begin_diag, want)
			testing.expectf(t, !rep.active && !f.active && f.generation == 0 && fw.set_frames == 0 && fw.make_keys == 0 && fw.retains == 0, "%s: a refused begin spent something", c.name)
		}
	}
}

@(test)
geometry_sample_reports_each_size :: proc(t: ^testing.T) {
	for c in geometry_cases() {
		host: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		rep := begin(&f, &host, 1)
		testing.expect(t, rep.status == .Pending && rep.active)
		fw_present_draw(&f, &host, &fw, 1, 1, 1)
		c.spoil(&fw)
		rep = poll(&f, &host)
		testing.expectf(t, rep.status != .Ready && rep.sample_diag == c.sample_bit, "%s: status %v diag %d want %d", c.name, rep.status, rep.sample_diag, c.sample_bit)
		testing.expectf(t, fw.set_frames == 0, "%s: moved", c.name)
		_ = close(&f, &host)
	}
}

@(test)
geometry_held_and_restoring_report_each_size :: proc(t: ^testing.T) {
	for c in geometry_cases() {
		// Held: finish resamples the witness.
		{
			host: win.Window
			fw: Fake_World
			f: Fixture
			fw_setup(&f, &fw)
			_ = begin(&f, &host, 1)
			fw_to_ready(t, &f, &host, &fw, 1, 1, 1)
			c.spoil(&fw)
			rep := finish(&f, &host)
			testing.expectf(t, rep.cause == .Fault && f.sample_diag == c.sample_bit, "%s held: cause %v diag %d want %d", c.name, rep.cause, f.sample_diag, c.sample_bit)
			_ = close(&f, &host)
		}
		// Restoring: a spoiled size must not verify the restore.
		{
			host: win.Window
			fw: Fake_World
			f: Fixture
			fw_setup(&f, &fw)
			_ = begin(&f, &host, 1)
			fw_to_ready(t, &f, &host, &fw, 1, 1, 1)
			_ = finish(&f, &host)
			fw_present_draw(&f, &host, &fw, 2, 1, 1)
			c.spoil(&fw)
			rep := poll(&f, &host)
			testing.expectf(t, rep.status != .Restored && !rep.verified && rep.sample_diag == c.sample_bit, "%s restoring: status %v diag %d want %d", c.name, rep.status, rep.sample_diag, c.sample_bit)
			_ = close(&f, &host)
		}
	}
}

@(test)
geometry_occlusion_only_diagnoses :: proc(t: ^testing.T) {
	host: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	fw.snap.occluded = true
	rep := begin(&f, &host, 2)
	testing.expect(t, rep.status == .Pending && rep.active && rep.begin_diag == 32 && fw.set_frames == 1)
	fw_to_ready(t, &f, &host, &fw, 1, 2, 2)
	testing.expect(t, f.sample_diag == 0, "occlusion is not a coherence condition")
	_ = finish(&f, &host)
	fw_present_draw(&f, &host, &fw, 2, 1, 3)
	rep = poll(&f, &host)
	testing.expect(t, rep.status == .Restored && rep.verified && rep.begin_diag == 32 && rep.sample_diag == 0)
	_ = close(&f, &host)
}
