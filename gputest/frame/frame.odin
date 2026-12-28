#+build darwin
package frame

// Shared setup for windowless GPU tests.
// lifetime: The caller keeps the frame and fixture at stable addresses until release.
// The frame owns its color and work; pass, cmd and target borrow those handles.
import gt ".."
import gpu "../../gpu"

Frame :: struct {
	color:     gt.Color,
	work:      gt.Command,
	size:      [2]int,
	pass:      ^gpu.Pass,
	cmd:       ^gpu.Command,
	target:    ^gpu.Target,
	submitted: bool,
}

begin :: proc(f: ^Frame, fixture: ^gt.Fixture, pixels: [2]int) -> gt.Status {
	if st := gt.make_color(fixture, &f.color, pixels, .Private); st != .Ok {return st}
	if st := gt.begin(fixture, &f.work, &f.color, pixels); st != .Ok {
		release_color_status := gt.release_color(&f.color)
		assert(release_color_status == .Ok)
		return st
	}
	pass, st := gt.pass(&f.work, .Clear)
	if st != .Ok {
		discard_status := gt.discard(&f.work)
		assert(discard_status == .Ok)
		release_color_status := gt.release_color(&f.color)
		assert(release_color_status == .Ok)
		return st
	}
	f.pass, f.cmd, f.target = pass, gt.handle(&f.work), gt.target(&f.color)
	f.size, f.submitted = pixels, false
	return .Ok
}

finish :: proc(f: ^Frame, capture := false) -> gt.Status {
	if capture {
		if st := gt.stage_bgra(&f.work, f.size); st != .Ok {return st}
	}
	if st := gt.commit(&f.work); st != .Ok {return st}
	f.submitted = true
	return gt.wait(&f.work)
}

// The pixels of a finished, captured command as packed top-down RGBA. gputest.finish_image
// also commits and waits, which a caller that checks its own frame lifecycle cannot use.
take_rgba :: proc(k: ^gt.Command, allocator := context.allocator) -> (bytes: []u8, st: gt.Status) {
	bytes, st = gt.take_bgra(k, allocator)
	for i := 0; i < len(bytes); i += 4 {bytes[i], bytes[i + 2] = bytes[i + 2], bytes[i]}
	return
}

release :: proc(f: ^Frame) {
	if f.submitted {
		close_status := gt.close(&f.work)
		assert(close_status == .Ok)
	} else {
		discard_status := gt.discard(&f.work)
		assert(discard_status == .Ok)
	}
	release_color_status := gt.release_color(&f.color)
	assert(release_color_status == .Ok)
	f.cmd, f.pass, f.target = nil, nil, nil
}
