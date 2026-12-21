package main

// Non-test client of status_item.attach_unattended through public imports only. Finite:
// creates the accessory application, commits a detached graph, updates, polls, detaches and
// attaches again, checks stale handles and a worker-thread rejection, then exits. It never
// calls `attach`, so nothing is published to the system status bar, and it presents nothing.
// Exit code 0 only after every check passed and the tracking allocator is clean; the marker
// line `UNATTENDED_CONSUMER ok=1 checks=N` is printed only on that path.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:thread"
import si "../"

checks := 0
failures := 0

expect :: proc(ok: bool, what: string, loc := #caller_location) {
	checks += 1
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s (line %d)", what, loc.line)
	}
}

Worker :: struct {
	attach: si.Result,
	update: si.Result,
	detach: si.Result,
	poll:   si.Result,
	handle: si.Handle,
}

worker_main :: proc(w: ^thread.Thread) {
	p := (^Worker)(w.data)
	p.handle, p.attach = si.attach_unattended(si.Spec{title = "worker"})
	p.update = si.update(p.handle, si.Spec{})
	p.detach = si.detach(p.handle)
	_, p.poll = si.poll(p.handle)
}

run :: proc() {
	px: [16]u8
	for i in 0 ..< len(px) {
		px[i] = u8(i * 15 + 3)
	}
	rows_a := [2]si.Row{
		{kind = .Action, id = 1, title = "First ✓", enabled = true, checked = true},
		{kind = .Action, id = 2, title = "Disabled"},
	}
	rows_b := [1]si.Row{{kind = .Action, id = 3, title = "Last", enabled = true}}
	secs := [2]si.Section{{rows_a[:]}, {rows_b[:]}}
	spec := si.Spec{title = "Detached", tooltip = "No status item", icon = si.Icon{2, 2, 1, px[:], true}, sections = secs[:]}

	_, res := si.attach_unattended(spec)
	expect(res == .Missing_App, "attach before the application exists is Missing_App")
	expect(si.begin_accessory() == .Ok, "begin_accessory")

	h, r := si.attach_unattended(spec)
	expect(r == .Ok && h != {}, "attach_unattended")
	_, r = si.poll(h)
	expect(r == .Empty, "no event without a native action")
	px[0] = 0xEE // the graph copied the caller bytes
	expect(si.update(h, spec) == .Ok, "update")
	expect(si.update(h, si.Spec{}) == .Ok, "update to an empty graph")
	expect(si.update(h, spec) == .Ok, "update back")
	bad := spec
	bad.title = "x\x00y"
	expect(si.update(h, bad) == .Bad_Input, "invalid update is rejected")
	ov, r2 := si.take_overflow(h)
	expect(r2 == .Ok && !ov, "no overflow")
	expect(si.dispatch_one(h, nil, nil) == .Bad_Input, "nil callback")

	other, r3 := si.attach_unattended(si.Spec{title = "peer"})
	expect(r3 == .Ok && other != h, "second attachment")

	w := Worker{}
	t := thread.create(worker_main)
	if t != nil {
		t.data = &w
		thread.start(t)
		thread.join(t)
		thread.destroy(t)
	}
	expect(t != nil && w.attach == .Wrong_Thread && w.update == .Wrong_Thread && w.detach == .Wrong_Thread && w.poll == .Wrong_Thread && w.handle == {}, "worker calls are rejected")

	expect(si.detach(h) == .Ok, "detach")
	expect(si.detach(h) == .Invalid_Handle, "stale detach")
	expect(si.update(h, spec) == .Invalid_Handle, "stale update")
	_, r = si.poll(h)
	expect(r == .Invalid_Handle, "stale poll")
	again, r4 := si.attach_unattended(spec)
	expect(r4 == .Ok && again != h, "reattach")
	expect(si.detach(again) == .Ok, "detach reattached")
	expect(si.detach(other) == .Ok, "detach peer")
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	run()
	leaks, bad := len(track.allocation_map), len(track.bad_free_array)
	for _, a in track.allocation_map {
		fmt.eprintfln("leak: %d bytes at %v", a.size, a.location)
	}
	expect(leaks == 0 && bad == 0, "allocator tracking is clean")
	if failures != 0 {
		fmt.printfln("UNATTENDED_CONSUMER ok=0 checks=%d failures=%d", checks, failures)
		os.exit(1)
	}
	fmt.printfln("UNATTENDED_CONSUMER ok=1 checks=%d failures=0", checks)
}
