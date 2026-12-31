#+test
package window

import "core:testing"

@(private)
run_activation :: proc(f: ^Fake, nonactivating := false, wanted := true) -> Result {
	cfg := test_config(f)
	cfg.nonactivating = nonactivating
	cfg.activate = wanted
	probe: Probe
	return run_session(cfg, probe_hooks(), &probe)
}

@(private)
init_activation :: proc(f: ^Fake) {
	fake_init(f)
	fake_activation(f)
	f.policy = .Prohibited
	f.loop_script = script_close
}

@(test)
one_policy_and_one_request :: proc(t: ^testing.T) {
	f: Fake
	init_activation(&f)
	defer fake_destroy(&f)
	for nonactivating in ([4]bool{false, true, false, false}) {
		testing.expect(t, result_ok(run_activation(&f, nonactivating, !nonactivating)))
		testing.expect(t, f.policy == .Regular && f.counts[.Set_Policy] == 1, "progress preserves Regular")
	}
	testing.expect_value(t, f.counts[.Activate], 1)
	first_run := false
	for event in f.ledger {
		if event.op == .Run_Loop do first_run = true
		if event.op == .Activate do testing.expect(t, first_run, "activation starts in the running loop")
	}
}

@(test)
progress_first :: proc(t: ^testing.T) {
	f: Fake
	init_activation(&f)
	defer fake_destroy(&f)
	testing.expect(t, result_ok(run_activation(&f, true, false)))
	testing.expect_value(t, f.policy, Policy.Accessory)
	testing.expect_value(t, f.counts[.Set_Policy], 1)
	testing.expect_value(t, f.counts[.Activate], 0)
	testing.expect(t, result_ok(run_activation(&f)))
	testing.expect_value(t, f.policy, Policy.Regular)
	testing.expect_value(t, f.counts[.Set_Policy], 2)
	testing.expect_value(t, f.counts[.Activate], 1)
}

@(test)
refused_activation_is_final :: proc(t: ^testing.T) {
	f: Fake
	init_activation(&f)
	defer fake_destroy(&f)
	for _ in 0 ..< 3 {
		testing.expect(t, result_ok(run_activation(&f)))
		testing.expect(t, !f.active && f.counts[.Activate] == 1, "a refused activation is final")
	}
}

@(test)
refused_policy_acquires_nothing :: proc(t: ^testing.T) {
	f: Fake
	init_activation(&f)
	defer fake_destroy(&f)
	f.refuse_policy = true
	testing.expect_value(t, run_activation(&f).failure, Failure.Bad_Config)
	testing.expect_value(t, f.counts[.Acquire], 0)
	testing.expect_value(t, f.counts[.Set_Policy], 1)
	testing.expect_value(t, f.counts[.Activate], 0)
}

@(test)
activation_table :: proc(t: ^testing.T) {
	for bits in 0 ..< 16 {
		asked, wanted, running, active := bits & 8 != 0, bits & 4 != 0, bits & 2 != 0, bits & 1 != 0
		call, next := activation_step(asked, wanted, running, active)
		testing.expect(t, call == (bits == 6))
		testing.expect(t, next == (bits >= 8 || bits == 6 || bits == 7))
	}
	for policy in Policy {
		for nonactivating in ([2]bool{false, true}) {
			f: Fake
			init_activation(&f)
			defer fake_destroy(&f)
			f.policy = policy
			testing.expect_value(t, preflight_policy(&f.b, nonactivating), Failure.None)
			want := Policy.Regular
			if nonactivating && policy != .Regular do want = .Accessory
			testing.expect_value(t, f.policy, want)
			testing.expect_value(t, f.counts[.Set_Policy], int(policy != want))
		}
	}
}

@(test)
stop_before_first_turn :: proc(t: ^testing.T) {
	f: Fake
	init_activation(&f)
	defer fake_destroy(&f)
	f.front_script = script_close
	testing.expect(t, result_ok(run_activation(&f)))
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, f.counts[.Activate], 0)
	f.front_script = nil
	testing.expect(t, result_ok(run_activation(&f)))
	testing.expect_value(t, f.counts[.Activate], 1)
}
