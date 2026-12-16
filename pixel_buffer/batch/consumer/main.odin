package main

// External public-API Metal readback consumer for ordered multi-layer video batching.
// Verifies byte-exact parity against sequential draw_region AND independent CPU pixel
// oracle under MTL_DEBUG_LAYER=1, with exact counter conservation and zero allocator leaks.
// Zero Metal, CoreVideo, Objective-C, or foreign declarations here.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "../../../gpu"
import gt "../../../gputest"
import pb "../../"

Env :: struct {
	f:    gt.Fixture,
	r:    ^gpu.Renderer,
	pool: pb.Pool,
}

cases_passed: int
current_case: string

req_ok :: proc(ok: bool, action: string, status: any = nil) {
	if !ok {
		fmt.eprintfln("FAIL case=%s action=%s status=%v counts=%v", current_case, action, status, pb.counters())
		os.exit(1)
	}
}

clear_color_of_bgra :: proc(bgra: [4]u8) -> gpu.Clear_Color {
	return gpu.Clear_Color{
		f64(bgra[2]) / 255.0,
		f64(bgra[1]) / 255.0,
		f64(bgra[0]) / 255.0,
		f64(bgra[3]) / 255.0,
	}
}

acquire_from_source :: proc(e: ^Env, s: ^Source, drop_copy_ref: bool) -> pb.Ticket {
	policy: pb.Policy = .Direct_Only if s.path == .Direct else .Allow_Copy
	img, st := pb.acquire(&e.pool, pb.Buffer(s.buf), policy)
	req_ok(st == .Ok && img.path == s.path && img.size == ({s.w, s.h}), "acquire", st)
	if drop_copy_ref && s.path == .Copy {
		drop_producer_ref(s)
		req_ok(s.releases == 0, "early_release")
	}
	return img.ticket
}

expected_alpha_runs :: proc(specs: []Layer_Spec, size: [2]int) -> (vis_count: int, binds: int) {
	has_last := false
	last_a: pb.Alpha
	for sp in specs {
		if layer_is_visible(sp.region, size) {
			vis_count += 1
			if !has_last || last_a != sp.alpha {
				binds += 1
				last_a = sp.alpha
				has_last = true
			}
		}
	}
	return
}

// Render identical layers through BOTH sequential draw_region and batched draw_layers on
// twin initialized targets, verify 0-byte sequential parity, CPU oracle parity, exact
// counter deltas, reverse retirement, and producer lifetime/padding integrity.
render_dual_parity :: proc(
	e: ^Env,
	name: string,
	size: [2]int,
	bg_bgra: [4]u8,
	specs: []Layer_Spec,
	emit_readback := false,
	rb_x := 0,
	rb_y := 0,
	rb_ch := 2,
) -> []u8 {
	current_case = name
	n := len(specs)
	req_ok(n >= 1 && n <= pb.MAX_LAYERS, "layer_count")

	sources: [pb.MAX_LAYERS]Source
	for sp, i in specs {
		req_ok(produce_source(&sources[i], sp.src_size.x, sp.src_size.y, sp.seed, sp.chart, sp.alpha, sp.path, sp.solid_bgra), "produce")
	}
	defer {
		for i in 0 ..< n {
			req_ok(release_source(&sources[i]), "release_source")
		}
	}

	vis_expected, binds_expected := expected_alpha_runs(specs, size)
	clear := clear_color_of_bgra(bg_bgra)

	// ---- 1. Sequential twin-target reference (N calls to draw_region) ----
	seq_color: gt.Color
	req_ok(gt.make_color(&e.f, &seq_color, size, .Shared) == .Ok, "seq_target")
	defer gt.release_color(&seq_color)
	seq_k: gt.Command
	req_ok(gt.begin(&e.f, &seq_k, &seq_color, size) == .Ok, "seq_begin")
	seq_cmd, seq_target := gt.handle(&seq_k), gt.target(&seq_color)
	if cases_passed == 0 {
		dev_cls := class_name(rawptr(gpu.borrow_device(e.r)))
		cmd_cls := class_name(rawptr(seq_cmd))
		fmt.printfln("VALIDATION device_class=%s command_class=%s", dev_cls, cmd_cls)
		req_ok(strings.has_prefix(dev_cls, "MTLDebug") && strings.has_prefix(cmd_cls, "MTLDebug"), "validation")
	}
	_, ost := gt.open(&seq_k, .Clear, clear)
	req_ok(ost == .Ok && gt.end(&seq_k) == .Ok, "seq_clear")

	seq_tickets: [pb.MAX_LAYERS]pb.Ticket
	seq_vis: [pb.MAX_LAYERS]bool
	for sp, i in specs {
		seq_tickets[i] = acquire_from_source(e, &sources[i], false)
		st, enc := pb.draw_region(&e.pool, seq_tickets[i], e.r, seq_cmd, seq_target, sp.alpha, sp.region)
		req_ok(st == .Ok && enc == layer_is_visible(sp.region, size), "seq_draw", st)
		seq_vis[i] = enc
	}
	req_ok(gt.stage_bgra(&seq_k, size) == .Ok && gt.commit(&seq_k) == .Ok && gt.wait(&seq_k) == .Ok, "seq_submit")
	seq_bytes, seq_rst := gt.take_bgra(&seq_k)
	req_ok(seq_rst == .Ok && gt.close(&seq_k) == .Ok, "seq_readback", seq_rst)
	defer delete(seq_bytes)

	for k in 0 ..< n {
		i := n - 1 - k
		if seq_vis[i] {
			req_ok(pb.poll(&e.pool, seq_tickets[i]) == .Ok, "seq_poll")
		} else {
			req_ok(pb.cancel(&e.pool, seq_tickets[i]) == .Ok, "seq_cancel")
		}
	}

	// ---- 2. Batched draw_layers on identical twin target ----
	bat_color: gt.Color
	req_ok(gt.make_color(&e.f, &bat_color, size, .Shared) == .Ok, "bat_target")
	defer gt.release_color(&bat_color)
	bat_k: gt.Command
	req_ok(gt.begin(&e.f, &bat_k, &bat_color, size) == .Ok, "bat_begin")
	bat_cmd, bat_target := gt.handle(&bat_k), gt.target(&bat_color)
	_, bost := gt.open(&bat_k, .Clear, clear)
	req_ok(bost == .Ok && gt.end(&bat_k) == .Ok, "bat_clear")

	bat_tickets: [pb.MAX_LAYERS]pb.Ticket
	layers: [pb.MAX_LAYERS]pb.Layer
	for sp, i in specs {
		// Drop Copy producer ref on the batched pass so we prove the pool retains CVPixelBufferRef until retirement.
		bat_tickets[i] = acquire_from_source(e, &sources[i], true)
		layers[i] = pb.Layer{ticket = bat_tickets[i], alpha = sp.alpha, region = sp.region}
	}

	before := pb.counters()
	bst, bres := pb.draw_layers(&e.pool, e.r, bat_cmd, bat_target, layers[:n])
	after := pb.counters()
	req_ok(bst == .Ok && bres.encoded == vis_expected, "batch_draw", bst)
	for i in 0 ..< pb.MAX_LAYERS {
		want_v := layer_is_visible(specs[i].region, size) if i < n else false
		req_ok(bres.visible[i] == want_v, "batch_visible_mask")
	}

	want_enc := u64(1) if vis_expected > 0 else u64(0)
	got_enc_b := after.encoder_begins - before.encoder_begins
	got_enc_e := after.encoder_ends - before.encoder_ends
	got_binds := after.pipeline_binds - before.pipeline_binds
	got_draws := after.draw_calls - before.draw_calls
	got_reqs := after.draw_requests - before.draw_requests
	got_cmd_r := after.command_retained - before.command_retained

	req_ok(got_enc_b == want_enc && got_enc_e == want_enc, "batch_encoder_delta")
	req_ok(got_draws == u64(vis_expected) && got_reqs == u64(vis_expected), "batch_draw_delta")
	req_ok(got_cmd_r == u64(vis_expected), "batch_cmd_retain_delta")

	req_ok(gt.stage_bgra(&bat_k, size) == .Ok && gt.commit(&bat_k) == .Ok && gt.wait(&bat_k) == .Ok, "bat_submit")
	bat_bytes, bat_rst := gt.take_bgra(&bat_k)
	req_ok(bat_rst == .Ok && gt.close(&bat_k) == .Ok, "bat_readback", bat_rst)

	if emit_readback {
		actual := bat_bytes[(rb_y * size.x + rb_x) * 4 + rb_ch]
		fmt.printfln("READBACK %s completed x=%d y=%d channel=%d actual=%d", name, rb_x, rb_y, rb_ch, actual)
	}

	// Verify BOTH byte-exact sequential parity AND independent CPU pixel oracle before counter bind check,
	// so rendering/blending regressions always report the real GPU pixel divergence first.
	if !compare_sequential_exact(name, size, seq_bytes, bat_bytes) {
		delete(bat_bytes)
		os.exit(1)
	}
	if !compare_cpu_oracle(name, size, bg_bgra, specs, sources[:n], bat_bytes) {
		delete(bat_bytes)
		os.exit(1)
	}
	if got_binds != u64(binds_expected) {
		fmt.eprintfln("MISMATCH case=%s pipeline_binds actual=%d expected=%d", name, got_binds, binds_expected)
		delete(bat_bytes)
		os.exit(1)
	}

	// Reverse-order retirement (N-1 .. 0): visible via poll, hidden via cancel.
	// While any ticket is live, destroy must return .Busy.
	req_ok(pb.destroy(&e.pool) == .Busy, "destroy_busy")
	for k in 0 ..< n {
		i := n - 1 - k
		if bres.visible[i] {
			req_ok(pb.poll(&e.pool, bat_tickets[i]) == .Ok, "bat_poll")
		} else {
			// Hidden ticket remained Ready: poll must return .Phase, cancel returns .Ok.
			req_ok(pb.poll(&e.pool, bat_tickets[i]) == .Phase, "hidden_poll_phase")
			req_ok(pb.cancel(&e.pool, bat_tickets[i]) == .Ok, "hidden_cancel")
		}
	}

	cases_passed += 1
	fmt.printfln("CASE %s PASS size=%v layers=%d visible=%d encoders=%d binds=%d draws=%d",
		name, size, n, vis_expected, want_enc, binds_expected, vis_expected)
	return bat_bytes
}

case_overlap_order :: proc(e: ^Env) {
	// Deterministic 1:1 overlap at (2, 2):
	// L0 opaque BGRA=(20, 40, 220, 255), L1 semi-transparent Straight BGRA=(40, 200, 30, 128).
	// Forward [L0, L1] at (2,2): R = round(30*(128/255) + 220*(127/255)) = round(15.06 + 109.57) = 125.
	// Reversed [L1, L0] at (2,2): L0 overwrites opaque -> R = 220!
	bg := [4]u8{10, 20, 30, 255}
	size := [2]int{6, 6}
	l0 := Layer_Spec {
		region     = {{0, 0, 4, 4}, {0, 0, 4, 4}, .Identity},
		alpha      = .Straight,
		path       = .Direct,
		src_size   = {4, 4},
		chart      = .Solid,
		solid_bgra = {20, 40, 220, 255},
		exact_1to1 = true,
	}
	l1 := Layer_Spec {
		region     = {{2, 2, 4, 4}, {2, 2, 4, 4}, .Identity},
		alpha      = .Straight,
		path       = .Copy,
		src_size   = {4, 4},
		chart      = .Solid,
		solid_bgra = {40, 200, 30, 128},
		exact_1to1 = true,
	}
	l2 := Layer_Spec {
		region     = {{1, 1, 4, 4}, {1, 1, 4, 4}, .Identity},
		alpha      = .Premultiplied,
		path       = .Direct,
		src_size   = {4, 4},
		chart      = .Solid,
		solid_bgra = {0, 0, 0, 0}, // alpha=0 preserves underlying pixels
		exact_1to1 = true,
	}
	fwd := render_dual_parity(e, "overlap_order", size, bg, []Layer_Spec{l0, l1, l2}, true, 2, 2, 2)
	defer delete(fwd)
	rev := render_dual_parity(e, "overlap_order_rev", size, bg, []Layer_Spec{l1, l0, l2})
	defer delete(rev)
	// Confirm forward != reversed on the overlap pixel (2, 2).
	off := (2 * size.x + 2) * 4
	req_ok(!slice.equal(fwd[off:][:4], rev[off:][:4]), "order_sensitivity")
}

case_alpha_switch :: proc(e: ^Env) {
	// Exact §8.1 Mutation #6 discriminator:
	// Background B = (R=40, G=80, B=120, A=255) -> BGRA={120, 80, 40, 255}.
	// Layer 0 (Straight) occupies x in 0..2; Layer 1 (Premultiplied) occupies x in 2..4
	// with S = (R=120, G=60, B=100, A=128) -> BGRA={100, 60, 120, 128}.
	// Premultiplied at (2, 0): R ≈ 140, G ≈ 100, B ≈ 160.
	// If Straight pipeline wrongly stays bound: R ≈ 80, G ≈ 70, B ≈ 110 (60 R / 50 B error!).
	bg := [4]u8{120, 80, 40, 255}
	size := [2]int{4, 4}
	specs := [2]Layer_Spec{
		{
			region     = {{0, 0, 2, 4}, {0, 0, 2, 4}, .Identity},
			alpha      = .Straight,
			path       = .Direct,
			src_size   = {2, 4},
			chart      = .Solid,
			solid_bgra = {200, 100, 50, 128},
			exact_1to1 = true,
		},
		{
			region     = {{2, 0, 2, 4}, {2, 0, 2, 4}, .Identity},
			alpha      = .Premultiplied,
			path       = .Direct,
			src_size   = {2, 4},
			chart      = .Solid,
			solid_bgra = {100, 60, 120, 128},
			exact_1to1 = true,
		},
	}
	bytes := render_dual_parity(e, "alpha_switch", size, bg, specs[:], true, 2, 0, 2)
	delete(bytes)
}

case_coalesce_binds :: proc(e: ^Env) {
	bg := [4]u8{15, 25, 35, 255}
	size := [2]int{16, 8}
	mk := proc(i: int, a: pb.Alpha, hid := false) -> Layer_Spec {
		dx := i64(i * 4)
		clip := pb.Pixel_Rect{16, 0, 4, 4} if hid else pb.Pixel_Rect{dx, 0, 4, 8}
		return Layer_Spec{
			region   = {{dx, 0, 4, 8}, clip, Orientation_from(i)},
			alpha    = a,
			path     = .Direct if i % 2 == 0 else .Copy,
			src_size = {5, 7},
			chart    = .Ramp,
			seed     = 10 + i,
		}
	}
	// S,S,S,S -> 1 bind (Mutation #7 batch-redundant-bind discriminator: gets 4 vs 1!)
	ssss := [4]Layer_Spec{mk(0, .Straight), mk(1, .Straight), mk(2, .Straight), mk(3, .Straight)}
	delete(render_dual_parity(e, "coalesce_binds", size, bg, ssss[:]))

	// P,P,P,P -> 1 bind
	pppp := [4]Layer_Spec{mk(0, .Premultiplied), mk(1, .Premultiplied), mk(2, .Premultiplied), mk(3, .Premultiplied)}
	delete(render_dual_parity(e, "coalesce_pppp", size, bg, pppp[:]))

	// S,P,S,P -> 4 binds
	spsp := [4]Layer_Spec{mk(0, .Straight), mk(1, .Premultiplied), mk(2, .Straight), mk(3, .Premultiplied)}
	delete(render_dual_parity(e, "coalesce_spsp", size, bg, spsp[:]))

	// S,S,P,P -> 2 binds
	sspp := [4]Layer_Spec{mk(0, .Straight), mk(1, .Straight), mk(2, .Premultiplied), mk(3, .Premultiplied)}
	delete(render_dual_parity(e, "coalesce_sspp", size, bg, sspp[:]))

	// S(vis), P(hid), S(vis) -> 1 bind
	shs := [3]Layer_Spec{mk(0, .Straight), mk(1, .Premultiplied, true), mk(2, .Straight)}
	delete(render_dual_parity(e, "coalesce_shs", size, bg, shs[:]))
}

Orientation_from :: proc(i: int) -> pb.Orientation {
	return pb.Orientation(i % 8)
}

case_invalid_later_layers :: proc(e: ^Env) {
	current_case = "invalid_later_layers"
	size := [2]int{8, 8}
	bg := [4]u8{44, 88, 132, 255}
	clear := clear_color_of_bgra(bg)

	// Second pool for foreign-owner ticket test.
	other_pool: pb.Pool
	req_ok(pb.init(&other_pool, e.r, 1) == .Ok, "other_pool_init")
	defer req_ok(pb.destroy(&other_pool) == .Ok, "other_pool_destroy")

	s0, s1, s2, sf: Source
	req_ok(produce_source(&s0, 7, 5, 1, .Ramp, .Straight, .Direct), "prod_s0")
	req_ok(produce_source(&s1, 7, 5, 2, .Ramp, .Straight, .Copy), "prod_s1")
	req_ok(produce_source(&s2, 7, 5, 3, .Ramp, .Straight, .Direct), "prod_s2")
	req_ok(produce_source(&sf, 7, 5, 4, .Ramp, .Straight, .Direct), "prod_sf")
	defer {
		req_ok(release_source(&s0), "rel_s0")
		req_ok(release_source(&s1), "rel_s1")
		req_ok(release_source(&s2), "rel_s2")
		req_ok(release_source(&sf), "rel_sf")
	}

	t0 := acquire_from_source(e, &s0, false)
	t1 := acquire_from_source(e, &s1, true)
	t2 := acquire_from_source(e, &s2, false)
	other_img, ost := pb.acquire(&other_pool, pb.Buffer(sf.buf), .Direct_Only)
	req_ok(ost == .Ok, "other_acq", ost)
	defer req_ok(pb.cancel(&other_pool, other_img.ticket) == .Ok, "other_cancel")

	// Bind t2 onto a separate command so we can test an already-Bound ticket in a later layer.
	c_bound: gt.Color
	req_ok(gt.make_color(&e.f, &c_bound, size, .Shared) == .Ok, "bound_color")
	defer gt.release_color(&c_bound)
	k_bound: gt.Command
	req_ok(gt.begin(&e.f, &k_bound, &c_bound, size) == .Ok, "bound_begin")
	_, bcl := gt.open(&k_bound, .Clear, clear)
	req_ok(bcl == .Ok && gt.end(&k_bound) == .Ok, "bound_clear")
	req_ok(pb.draw(&e.pool, t2, e.r, gt.handle(&k_bound), gt.target(&c_bound), .Straight) == .Ok, "bind_t2")

	// Main target for rejection tests.
	color: gt.Color
	req_ok(gt.make_color(&e.f, &color, size, .Shared) == .Ok, "rej_color")
	defer gt.release_color(&color)
	k: gt.Command
	req_ok(gt.begin(&e.f, &k, &color, size) == .Ok, "rej_begin")
	cmd, target := gt.handle(&k), gt.target(&color)
	_, clst := gt.open(&k, .Clear, clear)
	req_ok(clst == .Ok && gt.end(&k) == .Ok, "rej_clear")

	full := pb.Region{{0, 0, 8, 8}, {0, 0, 8, 8}, .Identity}
	hid := pb.Region{{0, 0, 8, 8}, {8, 0, 4, 4}, .Identity}
	v0 := pb.Layer{ticket = t0, alpha = .Straight, region = full}
	h0 := pb.Layer{ticket = t0, alpha = .Straight, region = hid}

	expect_rej :: proc(e: ^Env, cmd: ^gpu.Command, target: ^gpu.Target, ls: []pb.Layer, want: pb.Status, label: string) {
		before := pb.counters()
		st, res := pb.draw_layers(&e.pool, e.r, cmd, target, ls)
		after := pb.counters()
		req_ok(st == want && res == (pb.Batch_Result{}), label, st)
		req_ok(after.encoder_begins == before.encoder_begins && after.draw_calls == before.draw_calls &&
		       after.command_retained == before.command_retained && after.pipeline_binds == before.pipeline_binds, label)
	}

	// Count 0 and capacity + 1 (pool capacity is 16 -> 17 layers)
	expect_rej(e, cmd, target, nil, .Input, "count_0")
	too_many: [pb.MAX_LAYERS + 1]pb.Layer
	for i in 0 ..< len(too_many) {too_many[i] = v0}
	expect_rej(e, cmd, target, too_many[:], .Input, "count_over_cap")

	// Valid visible layer 0 followed by every invalid later layer class:
	expect_rej(e, cmd, target, []pb.Layer{v0, {t1, .Straight, {{0, 0, 0, 4}, {0, 0, 8, 8}, .Identity}}}, .Dimensions, "bad_dims")
	expect_rej(e, cmd, target, []pb.Layer{v0, {t1, .Straight, {{max(i64), 0, 1, 1}, {0, 0, 8, 8}, .Identity}}}, .Overflow, "overflow")
	expect_rej(e, cmd, target, []pb.Layer{v0, {t1, .Straight, {{0, 0, 4, 4}, {0, 0, 8, 8}, pb.Orientation(8)}}}, .Input, "bad_orient")
	expect_rej(e, cmd, target, []pb.Layer{v0, {t1, pb.Alpha(2), full}}, .Input, "bad_alpha")
	expect_rej(e, cmd, target, []pb.Layer{v0, v0}, .Duplicate, "dup_vis")
	expect_rej(e, cmd, target, []pb.Layer{h0, v0}, .Duplicate, "dup_hid_vis")
	expect_rej(e, cmd, target, []pb.Layer{h0, h0}, .Duplicate, "dup_hid_hid")
	stale := pb.Ticket{owner = t1.owner, generation = t1.generation + 1, slot = t1.slot}
	expect_rej(e, cmd, target, []pb.Layer{v0, {stale, .Straight, full}}, .Stale, "stale_gen")
	expect_rej(e, cmd, target, []pb.Layer{v0, {other_img.ticket, .Straight, full}}, .Owner, "foreign_owner")
	expect_rej(e, cmd, target, []pb.Layer{v0, {t2, .Straight, full}}, .Phase, "already_bound")

	// Submit command and verify target pixels are strictly unchanged (still exact clear color).
	req_ok(gt.stage_bgra(&k, size) == .Ok && gt.commit(&k) == .Ok && gt.wait(&k) == .Ok, "rej_submit")
	bytes, rst := gt.take_bgra(&k)
	req_ok(rst == .Ok && gt.close(&k) == .Ok, "rej_readback", rst)
	defer delete(bytes)
	for p in 0 ..< size.x * size.y {
		for c in 0 ..< 4 {
			req_ok(bytes[p * 4 + c] == bg[c], "target_untouched")
		}
	}

	// Valid tickets t0 and t1 remain Ready and succeed on retry!
	k_retry: gt.Command
	req_ok(gt.begin(&e.f, &k_retry, &color, size) == .Ok, "retry_begin")
	st_r, res_r := pb.draw_layers(&e.pool, e.r, gt.handle(&k_retry), target, []pb.Layer{v0, {t1, .Straight, full}})
	req_ok(st_r == .Ok && res_r.encoded == 2 && res_r.visible[0] && res_r.visible[1], "retry_ok", st_r)
	req_ok(gt.commit(&k_retry) == .Ok && gt.wait(&k_retry) == .Ok && gt.close(&k_retry) == .Ok, "retry_submit")
	req_ok(pb.poll(&e.pool, t1) == .Ok, "retry_poll_1")
	req_ok(pb.poll(&e.pool, t0) == .Ok, "retry_poll_0")

	// Discard bound command for t2 and cancel.
	req_ok(gt.discard(&k_bound) == .Ok, "discard_bound")
	req_ok(pb.cancel(&e.pool, t2) == .Ok, "cancel_t2")

	cases_passed += 1
	fmt.printfln("CASE %s PASS size=%v checks=12", current_case, size)
}

case_precommit_discard_and_hidden_retry :: proc(e: ^Env) {
	current_case = "precommit_discard_and_hidden_retry"
	size := [2]int{8, 8}
	bg := [4]u8{20, 40, 60, 255}
	clear := clear_color_of_bgra(bg)

	s0, s1, s2: Source
	req_ok(produce_source(&s0, 7, 5, 21, .Ramp, .Straight, .Direct), "p0")
	req_ok(produce_source(&s1, 7, 5, 22, .Ramp, .Premultiplied, .Copy), "p1")
	req_ok(produce_source(&s2, 7, 5, 23, .Ramp, .Straight, .Direct), "p2")
	defer {
		req_ok(release_source(&s0), "r0")
		req_ok(release_source(&s1), "r1")
		req_ok(release_source(&s2), "r2")
	}

	t0 := acquire_from_source(e, &s0, false)
	t1 := acquire_from_source(e, &s1, true)
	t2 := acquire_from_source(e, &s2, false)

	color: gt.Color
	req_ok(gt.make_color(&e.f, &color, size, .Shared) == .Ok, "color")
	defer gt.release_color(&color)
	k: gt.Command
	req_ok(gt.begin(&e.f, &k, &color, size) == .Ok, "begin")
	_, cl := gt.open(&k, .Clear, clear)
	req_ok(cl == .Ok && gt.end(&k) == .Ok, "clear")

	// Mixed visible (t0, t2) + hidden touching-edge (t1) -> 2 bound, 1 Ready.
	ls := [3]pb.Layer{
		{t0, .Straight, {{0, 0, 8, 8}, {0, 0, 4, 8}, .Identity}},
		{t1, .Premultiplied, {{0, 0, 8, 8}, {8, 0, 4, 8}, .CW90}}, // touching half-open edge -> hidden
		{t2, .Straight, {{0, 0, 8, 8}, {4, 0, 4, 8}, .Mirror}},
	}
	st, res := pb.draw_layers(&e.pool, e.r, gt.handle(&k), gt.target(&color), ls[:])
	req_ok(st == .Ok && res.encoded == 2 && res.visible[0] && !res.visible[1] && res.visible[2], "mixed_draw", st)

	// Precommit discard + reverse cancel of bound tickets (t2 then t0).
	req_ok(gt.discard(&k) == .Ok, "discard")
	req_ok(pb.cancel(&e.pool, t2) == .Ok, "cancel_t2")
	req_ok(pb.cancel(&e.pool, t0) == .Ok, "cancel_t0")

	// Hidden ticket t1 stayed Ready: retry drawing it visibly and retire via poll.
	k2: gt.Command
	req_ok(gt.begin(&e.f, &k2, &color, size) == .Ok, "retry_begin")
	_, cl2 := gt.open(&k2, .Clear, clear)
	req_ok(cl2 == .Ok && gt.end(&k2) == .Ok, "retry_clear")
	retry_l := [1]pb.Layer{{t1, .Premultiplied, {{0, 0, 8, 8}, {0, 0, 8, 8}, .CW90}}}
	st2, res2 := pb.draw_layers(&e.pool, e.r, gt.handle(&k2), gt.target(&color), retry_l[:])
	req_ok(st2 == .Ok && res2.encoded == 1 && res2.visible[0], "hidden_retry_draw", st2)
	req_ok(gt.commit(&k2) == .Ok && gt.wait(&k2) == .Ok && gt.close(&k2) == .Ok, "retry_submit")
	req_ok(pb.poll(&e.pool, t1) == .Ok, "retry_poll")

	cases_passed += 1
	fmt.printfln("CASE %s PASS size=%v", current_case, size)
}

run_suite :: proc(e: ^Env, select_case: string) {
	if select_case == "overlap_order" {
		case_overlap_order(e)
		return
	}
	if select_case == "alpha_switch" {
		case_alpha_switch(e)
		return
	}
	if select_case == "coalesce_binds" {
		case_coalesce_binds(e)
		return
	}

	bg := [4]u8{18, 34, 52, 255}

	// 1. Single-layer Direct and Copy parity (Straight & Premultiplied, clipped & oriented).
	for path in ([2]pb.Path{.Direct, .Copy}) {
		for alpha in ([2]pb.Alpha{.Straight, .Premultiplied}) {
			pname := "direct" if path == .Direct else "copy"
			aname := "straight" if alpha == .Straight else "premul"
			sp := Layer_Spec{
				region   = {{-2, 1, 13, 11}, {1, 2, 9, 7}, .Mirror_CW90},
				alpha    = alpha,
				path     = path,
				src_size = {7, 5},
				chart    = .Ramp,
				seed     = 3,
			}
			delete(render_dual_parity(e, fmt.tprintf("single_%s_%s", pname, aname), {14, 12}, bg, []Layer_Spec{sp}))
		}
	}

	// 2. Heterogeneous 4-layer batch: Direct + Copy, odd widths, differing source dimensions.
	hetero := [4]Layer_Spec{
		{region = {{0, 0, 12, 10}, {1, 1, 10, 8}, .Identity}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 1},
		{region = {{4, 2, 14, 10}, {5, 3, 11, 8}, .CW90}, alpha = .Premultiplied, path = .Copy, src_size = {11, 9}, chart = .Ramp, seed = 2},
		{region = {{2, 5, 10, 9}, {3, 6, 8, 7}, .CW180}, alpha = .Straight, path = .Direct, src_size = {5, 7}, chart = .Ramp, seed = 3},
		{region = {{6, 1, 12, 11}, {7, 2, 9, 9}, .Mirror_CW270}, alpha = .Premultiplied, path = .Copy, src_size = {13, 3}, chart = .Ramp, seed = 4},
	}
	delete(render_dual_parity(e, "hetero_4", {20, 16}, bg, hetero[:]))

	// 3. All 8 orientations in one 8-layer batch.
	ori8: [8]Layer_Spec
	for i in 0 ..< 8 {
		dx := i64((i % 4) * 7)
		dy := i64((i / 4) * 7)
		ori8[i] = Layer_Spec{
			region   = {{dx - 1, dy - 1, 9, 9}, {dx, dy, 7, 7}, pb.Orientation(i)},
			alpha    = .Straight if i < 4 else .Premultiplied,
			path     = .Direct if i % 2 == 0 else .Copy,
			src_size = {7, 5},
			chart    = .Ramp,
			seed     = 30 + i,
		}
	}
	delete(render_dual_parity(e, "all_8_orientations", {28, 14}, bg, ori8[:]))

	// 4. Overlapping translucent draw-order sensitivity (+ mutation #5 discriminator).
	case_overlap_order(e)

	// 5. Alpha pipeline switch (+ mutation #6 discriminator).
	case_alpha_switch(e)

	// 6. Pipeline-bind coalescing & switching (+ mutation #7 discriminator).
	case_coalesce_binds(e)

	// 7. Mixed visible + hidden clips (empty clip, out-of-bounds clip, touching half-open edge).
	mixed_hid := [5]Layer_Spec{
		{region = {{0, 0, 8, 8}, {0, 0, 8, 8}, .Identity}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 41},
		{region = {{0, 0, 8, 8}, {0, 0, 0, 8}, .CW90}, alpha = .Premultiplied, path = .Copy, src_size = {7, 5}, chart = .Ramp, seed = 42},      // empty clip
		{region = {{0, 0, 8, 8}, {100, 100, 4, 4}, .CW180}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 43},    // out-of-bounds clip
		{region = {{0, 0, 8, 8}, {8, 0, 4, 8}, .CW270}, alpha = .Premultiplied, path = .Copy, src_size = {7, 5}, chart = .Ramp, seed = 44},     // touching edge
		{region = {{4, 2, 8, 8}, {4, 2, 6, 6}, .Mirror}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 45},
	}
	delete(render_dual_parity(e, "mixed_hidden", {12, 10}, bg, mixed_hid[:]))

	// 8. All-hidden batch -> Ok, 0 encoded, 0 encoders, target unchanged.
	all_hid := [3]Layer_Spec{
		{region = {{0, 0, 8, 8}, {0, 0, 0, 8}, .Identity}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 51},
		{region = {{0, 0, 8, 8}, {8, 0, 4, 8}, .CW90}, alpha = .Premultiplied, path = .Copy, src_size = {7, 5}, chart = .Ramp, seed = 52},
		{region = {{-10, -10, 4, 4}, {0, 0, 8, 8}, .Mirror}, alpha = .Straight, path = .Direct, src_size = {7, 5}, chart = .Ramp, seed = 53},
	}
	delete(render_dual_parity(e, "all_hidden", {8, 8}, bg, all_hid[:]))

	// 9. Capacity 8 and Capacity 16 full batches (on the 16-slot pool).
	cap16: [16]Layer_Spec
	for i in 0 ..< 16 {
		dx := i64((i % 4) * 6)
		dy := i64((i / 4) * 6)
		cap16[i] = Layer_Spec{
			region   = {{dx, dy, 8, 8}, {dx, dy, 6, 6}, pb.Orientation(i % 8)},
			alpha    = .Straight if (i / 4) % 2 == 0 else .Premultiplied,
			path     = .Direct if i % 2 == 0 else .Copy,
			src_size = {5 + (i % 3) * 2, 5 + ((i + 1) % 3) * 2},
			chart    = .Ramp,
			seed     = 60 + i,
		}
	}
	delete(render_dual_parity(e, "capacity_8", {24, 12}, bg, cap16[:8]))
	delete(render_dual_parity(e, "capacity_16", {24, 24}, bg, cap16[:16]))

	// 10. Invalid later layers after valid visible layers.
	case_invalid_later_layers(e)

	// 11. Precommit discard + reverse cancel + hidden ticket retry.
	case_precommit_discard_and_hidden_retry(e)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	select_case := ""
	if len(os.args) == 2 {select_case = os.args[1]}
	req_ok(len(os.args) <= 2 && (select_case == "" || select_case == "overlap_order" || select_case == "alpha_switch" || select_case == "coalesce_binds"), "arguments")

	e: Env
	pb.reset_counters()
	fst := gt.init(&e.f)
	req_ok(fst == .Ok, "fixture_init", fst)
	e.r = gt.renderer(&e.f)
	device, dst := gt.device_name(&e.f)
	req_ok(dst == .Ok, "device_name", dst)
	fmt.printfln("DEVICE %s", device)
	delete(device)

	req_ok(pb.init(&e.pool, e.r, pb.MAX_LAYERS) == .Ok, "pool_init")
	run_suite(&e, select_case)
	req_ok(pb.destroy(&e.pool) == .Ok, "pool_destroy")
	gt.destroy(&e.f)

	c := pb.counters()
	req_ok(
		c.input_retained == c.input_released &&
		c.wrapper_made == c.wrapper_released &&
		c.upload_made == c.upload_released &&
		c.command_retained == c.command_released &&
		c.cache_made == c.cache_released &&
		c.device_retained == c.device_released &&
		c.pipelines_made == c.pipelines_released &&
		c.state_made == c.state_released &&
		c.locks == c.unlocks &&
		c.encoder_begins == c.encoder_ends &&
		c.staging_alloc == c.staging_release &&
		c.staging_bytes_allocated == c.staging_bytes_released,
		"counter_balance",
	)
	free_all(context.temp_allocator)
	req_ok(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "allocator_leaks")
	fmt.printfln("BATCH_CONSUMER cases=%d draws=%d encoders=%d binds=%d leaks=0 bad_frees=0",
		cases_passed, c.draw_calls, c.encoder_ends, c.pipeline_binds)
}
