#+build darwin
#+test
package window

import "base:intrinsics"
import "core:log"
import "core:slice"
import "core:sync"
import CF "core:sys/darwin/CoreFoundation"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Waker_Fake :: struct {
	off_main, fail_create:                         bool,
	creates, adds, signals, wakes, invalidations: int,
	drops:                                         int,
	common:                                        bool,
	info:                                          ^Waker,
	handle:                                        int,
}

@(private = "file", thread_local)
waker_fake: Waker_Fake

@(private = "file")
waker_fake_ops := Waker_Ops {
	main_thread = proc() -> bool {return !waker_fake.off_main},
	create = proc(owner: ^Waker) -> CF.RunLoopSourceRef {
		if waker_fake.fail_create {return nil}
		waker_fake.creates += 1
		waker_fake.info = owner
		return CF.RunLoopSourceRef(&waker_fake.handle)
	},
	add = proc(source: CF.RunLoopSourceRef, common: bool) {
		waker_fake.adds += 1
		waker_fake.common = common
	},
	signal = proc(source: CF.RunLoopSourceRef) {waker_fake.signals += 1},
	wake = proc() {waker_fake.wakes += 1},
	invalidate = proc(source: CF.RunLoopSourceRef) {waker_fake.invalidations += 1},
	drop = proc(source: CF.RunLoopSourceRef) {waker_fake.drops += 1},
}

@(private = "file")
Waker_Probe :: struct {
	calls, depth, max_depth: int,
	signal_inside:           bool, // signal and run a nested delivery from the call
	release_inside:          bool,
	released:                Waker_Error,
}

@(private = "file")
waker_probe_call :: proc(k: ^Waker, user: rawptr) {
	probe := (^Waker_Probe)(user)
	probe.calls += 1
	probe.depth += 1
	probe.max_depth = max(probe.max_depth, probe.depth)
	if probe.signal_inside {
		probe.signal_inside = false
		waker_signal(k)
		waker_perform(k) // a nested run loop performs the source
		waker_poll(k)
	}
	if probe.release_inside {
		probe.release_inside = false
		probe.released = waker_release(k)
	}
	probe.depth -= 1
}

@(test)
waker_owner_refusals_coalescing_and_release :: proc(t: ^testing.T) {
	waker_fake = {}
	waker_ops_seam = &waker_fake_ops
	defer waker_ops_seam = nil
	owner: Waker
	probe: Waker_Probe

	// Refusals acquire nothing.
	testing.expect_value(t, waker_start(nil, waker_probe_call, &probe), Waker_Error.Invalid_Owner)
	testing.expect_value(t, waker_start(&owner, nil, &probe), Waker_Error.Invalid_Argument)
	waker_fake.off_main = true
	testing.expect_value(t, waker_start(&owner, waker_probe_call, &probe), Waker_Error.Not_Main_Thread)
	testing.expect_value(t, waker_release(&owner), Waker_Error.Not_Main_Thread)
	testing.expect_value(t, waker_fake.creates, 0)
	waker_fake.off_main = false
	waker_signal(&owner) // an empty owner: nothing to signal
	testing.expect(t, !waker_poll(&owner))
	testing.expect_value(t, waker_release(&owner), Waker_Error.None)
	waker_fake.fail_create = true
	testing.expect_value(t, waker_start(&owner, waker_probe_call, &probe), Waker_Error.Native)
	testing.expect(t, owner == {}, "a failed start left state behind")
	testing.expect_value(t, waker_fake.adds + waker_fake.signals + waker_fake.drops, 0)
	waker_fake.fail_create = false

	// One source, however often it is started.
	testing.expect_value(t, waker_start(&owner, waker_probe_call, &probe), Waker_Error.None)
	testing.expect_value(t, waker_start(&owner, waker_probe_call, &probe), Waker_Error.Already_Started)
	testing.expect_value(t, waker_fake.adds, 1)
	testing.expect(t, !waker_fake.common)

	// Signals are coalesced into one call.
	testing.expect(t, !waker_poll(&owner), "a call without a signal")
	for _ in 0 ..< 3 {waker_signal(&owner)}
	testing.expect_value(t, waker_fake.signals, 3)
	testing.expect_value(t, waker_fake.wakes, 3)
	waker_perform(&owner)
	waker_perform(&owner)
	testing.expect_value(t, probe.calls, 1)

	// A signal during the call gives one more call, after it, never nested.
	probe.signal_inside = true
	waker_signal(&owner)
	signals := waker_fake.signals
	testing.expect(t, waker_poll(&owner))
	testing.expect_value(t, probe.calls, 2)
	testing.expect_value(t, probe.max_depth, 1)
	testing.expect_value(t, waker_fake.signals, signals + 2) // the signal and the one after the call
	testing.expect(t, waker_poll(&owner), "the signal sent during the call was lost")
	testing.expect_value(t, probe.calls, 3)

	// A copied owner and another thread are refused.
	copied := owner
	testing.expect_value(t, waker_release(&copied), Waker_Error.Invalid_Owner)
	testing.expect_value(t, waker_start(&copied, waker_probe_call, &probe), Waker_Error.Invalid_Owner)
	waker_signal(&owner)
	waker_perform(&copied)
	testing.expect(t, !waker_poll(&copied))
	waker_fake.off_main = true
	testing.expect(t, !waker_poll(&owner))
	testing.expect_value(t, waker_release(&owner), Waker_Error.Not_Main_Thread)
	waker_fake.off_main = false
	testing.expect_value(t, probe.calls, 3)

	// Release from the call is refused, stops delivery, and succeeds afterwards.
	probe.release_inside = true
	testing.expect(t, waker_poll(&owner))
	testing.expect_value(t, probe.released, Waker_Error.Busy)
	testing.expect_value(t, waker_fake.invalidations, 1)
	testing.expect_value(t, waker_fake.drops, 0)
	waker_signal(&owner) // still held: harmless, and no call follows
	testing.expect(t, !waker_poll(&owner))
	testing.expect_value(t, waker_release(&owner), Waker_Error.None)
	testing.expect_value(t, waker_release(&owner), Waker_Error.None)
	testing.expect_value(t, waker_fake.invalidations, 1)
	testing.expect_value(t, waker_fake.drops, 1)
	testing.expect(t, owner == {})
	testing.expect_value(t, probe.calls, 4)

	// The released owner starts again, here in the common modes.
	testing.expect_value(t, waker_start(&owner, waker_probe_call, &probe, true), Waker_Error.None)
	testing.expect(t, waker_fake.common)
	testing.expect_value(t, waker_release(&owner), Waker_Error.None)
	testing.expect_value(t, waker_fake.drops, 2)
}

WAKER_ROUNDS :: 1000
WAKER_BURST :: 100_000
// Hang guard: 88 runs took 23–523 ms, and one burst exceeded 1 s during eleven parallel check tasks.
WAKER_BURST_BOUND :: 30 * time.Second

@(private = "file")
Waker_Native :: struct {
	waker:     Waker,
	go_:       sync.Sema,
	signalled: time.Tick, // published by sent before the wake
	sent:      bool, // atomic
	calls:     int, // main thread
	called_at: time.Tick, // main thread
	burst_sent: bool, // atomic
	stop:       bool, // atomic: a round failed, so the signaller leaves
}

@(private = "file")
waker_run_until :: proc(n: ^Waker_Native, calls: int, start: time.Tick, bound: time.Duration) -> bool {
	for n.calls < calls {
		left := bound - time.tick_since(start)
		if left <= 0 {return false}
		CF.RunLoopRunInMode(CF.kRunLoopDefaultMode, time.duration_seconds(left), true)
	}
	return true
}

// The real source, without a window or an application object. `waker_start` succeeding shows
// that the runner calls the test on the main thread.
@(test)
waker_native_delivers_across_threads :: proc(t: ^testing.T) {
	n, alloc_err := new(Waker_Native)
	if !testing.expect_value(t, alloc_err, nil) {return}
	defer free(n)
	call :: proc(k: ^Waker, user: rawptr) {
		// lifetime: the test owns state until the waker is released.
		state := (^Waker_Native)(user)
		state.calls += 1
		state.called_at = time.tick_now()
	}
	if !testing.expect_value(t, waker_start(&n.waker, call, n), Waker_Error.None) {return}
	defer waker_release(&n.waker)

	// (a) One signal per round, sent while the loop sleeps, so the wake itself is needed.
	// lifetime: `n` is freed after both signallers are joined.
	single := thread.create_and_start_with_poly_data(n, proc(n: ^Waker_Native) {
		for _ in 0 ..< WAKER_ROUNDS {
			sync.sema_wait(&n.go_)
			if intrinsics.atomic_load(&n.stop) {break}
			start := time.tick_now()
			for !bool(CF.RunLoopIsWaiting(CF.RunLoopGetMain())) && time.tick_since(start) < time.Second {
				intrinsics.cpu_relax()
			}
			n.signalled = time.tick_now()
			intrinsics.atomic_store_explicit(&n.sent, true, .Release)
			waker_signal(&n.waker)
		}
	})
	if !testing.expect(t, single != nil) {return}
	latency: [WAKER_ROUNDS]time.Duration
	delivered := 0
	for round in 0 ..< WAKER_ROUNDS {
		intrinsics.atomic_store(&n.sent, false)
		posted := time.tick_now()
		sync.sema_post(&n.go_)
		// One run, ended only by the delivery or the bound: a slice that ends earlier would
		// serve the source on the next entry and hide a missing wake.
		got := waker_run_until(n, round + 1, posted, 2 * time.Second)
		sent := intrinsics.atomic_load_explicit(&n.sent, .Acquire)
		if !testing.expectf(t, sent && time.tick_diff(posted, n.signalled) <= time.Second,
			"round %d: signaller missed its deadline", round + 1) {break}
		elapsed := time.tick_diff(n.signalled, n.called_at) if got else max(time.Duration)
		if !testing.expectf(t, elapsed <= time.Second,
			"round %d: no delivery within one second of signal", round + 1) {break}
		latency[round] = elapsed
		delivered += 1
	}
	if delivered < WAKER_ROUNDS {
		intrinsics.atomic_store(&n.stop, true)
		sync.sema_post(&n.go_) // let the signaller finish
	}
	thread.destroy(single)
	testing.expect_value(t, delivered, WAKER_ROUNDS)
	if delivered < WAKER_ROUNDS {return}
	slice.sort(latency[:])
	log.infof("waker latency over %d rounds: median %v, worst %v", WAKER_ROUNDS, latency[WAKER_ROUNDS / 2], latency[WAKER_ROUNDS - 1])

	// (b) A burst while the loop runs.
	n.calls = 0
	// lifetime: joined before the source is released and before `n` is freed.
	burst := thread.create_and_start_with_poly_data(n, proc(n: ^Waker_Native) {
		for _ in 0 ..< WAKER_BURST {
			waker_signal(&n.waker)
		}
		intrinsics.atomic_store(&n.burst_sent, true)
	})
	if !testing.expect(t, burst != nil) {return}
	burst_start := time.tick_now()
	for !intrinsics.atomic_load(&n.burst_sent) && time.tick_since(burst_start) < WAKER_BURST_BOUND {
		CF.RunLoopRunInMode(CF.kRunLoopDefaultMode, 0.001, true)
	}
	burst_duration := time.tick_since(burst_start)
	finished := intrinsics.atomic_load(&n.burst_sent)
	thread.destroy(burst)
	if !testing.expectf(t, finished, "signaller did not finish the burst within %v (waited %v)",
		WAKER_BURST_BOUND, burst_duration) {return}
	CF.RunLoopRunInMode(CF.kRunLoopDefaultMode, 0.05, false)
	testing.expect(t, n.calls >= 1 && n.calls <= WAKER_BURST)
	testing.expect(t, !waker_poll(&n.waker), "the burst left a signal undelivered")
	log.infof("waker burst of %d signals: %v, %d calls", WAKER_BURST, burst_duration, n.calls)
	seen := n.calls
	waker_signal(&n.waker)
	testing.expect(t, waker_run_until(n, seen + 1, time.tick_now(), time.Second), "no delivery after the burst")

	// (c) Nothing is delivered after the release, also not a signal that was pending.
	waker_signal(&n.waker)
	seen = n.calls
	testing.expect_value(t, waker_release(&n.waker), Waker_Error.None)
	CF.RunLoopRunInMode(CF.kRunLoopDefaultMode, 0.05, false)
	testing.expect_value(t, n.calls, seen)
}
