#+build darwin
#+test
package window

// Third-round Darwin tests from the test step: the token stack
// helpers behind ak_close_native's content-token consumption
// (middle removal, absence, overflow at the fixed capacity), the
// in-appearance reentrancy guard and unpublished recheck no-ops,
// and the non-rising health-recheck branch on a real hierarchy.
// Bounded test-owned windows/views, no activation or run loop;
// every +1 is balanced through bd_release_tokens.

import "base:intrinsics"
import "core:testing"
import bd "backdrop"
import gm "../metal"
import NS "core:sys/darwin/Foundation"

@(test)
backdrop_verify3_darwin_token_stack_remove_and_overflow :: proc(t: ^testing.T) {
	// Pure stack bookkeeping on a zero Window: no native objects.
	w: Window
	for tok in ([4]bd.Token{.Window, .Metal, .Root, .Effect}) {
		bd_token_push(&w, tok)
	}
	testing.expect_value(t, bd_held_count(&w), 4)
	testing.expect(t, bd_has_token(&w, .Root) && bd_has_token(&w, .Window))
	testing.expect(t, !bd_has_token(&w, .Content) && !bd_has_token(&w, .Effect_Parent))
	// Removing a middle token (the ak_close_native .Content case)
	// shifts the tail down and preserves the remaining order.
	bd_token_remove(&w, .Root)
	testing.expect_value(t, bd_held_count(&w), 3)
	testing.expect(t, !bd_has_token(&w, .Root))
	// Removing an absent token is a no-op.
	bd_token_remove(&w, .Content)
	testing.expect_value(t, bd_held_count(&w), 3)
	for tok in ([3]bd.Token{.Effect, .Metal, .Window}) {
		got, ok := bd_token_pop(&w)
		testing.expect(t, ok && got == tok, "remaining stack pops in reverse order")
	}
	_, ok := bd_token_pop(&w)
	testing.expect(t, !ok, "empty stack pops nothing")
	// The fixed [7] capacity drops pushes past the seventh token.
	for tok in ([8]bd.Token{.Window, .Metal, .Root, .Effect, .Effect_Parent, .Metal_Parent, .Content, .Content}) {
		bd_token_push(&w, tok)
	}
	testing.expect_value(t, bd_held_count(&w), 7)
	top, top_ok := bd_token_pop(&w)
	testing.expect(t, top_ok && top == .Content, "seventh token is the stack top")
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
	testing.expect(t, w.native_state.window == nil && w.native_state.view == nil)
}

@(test)
backdrop_verify3_darwin_recheck_reentrancy_and_unpublished_guards :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
	eff := w.appearance
	// Inside an appearance recheck, a nested recheck is a no-op:
	// success, no reported change, snapshots and failure untouched.
	w.native_state.in_appearance = true
	changed := true
	testing.expect(t, bd_recheck_ex(&w, &changed), "nested recheck passes trivially")
	testing.expect(t, !changed, "nested recheck reports no change")
	testing.expect(t, w.appearance == eff && w.last_appearance == eff, "nested recheck moves no snapshot")
	testing.expect_value(t, w.failure, Failure.None)
	w.native_state.in_appearance = false
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
	// Unpublished zero window: geometry/front rechecks and the
	// visibility sampler are no-ops that record no failure.
	{
		w2: Window
		bd_geometry_recheck(&w2)
		testing.expect(t, bd_front_recheck(&w2), "unpublished front recheck passes trivially")
		testing.expect(t, !bd_sample_visible(&w2), "windowless sampler reads not visible")
		testing.expect_value(t, w2.failure, Failure.None)
		testing.expect(t, !w2.appearance.valid && !w2.last_appearance.valid)
	}
	// Nil windows are safe no-ops for the recheck entry points.
	bd_geometry_recheck(nil)
	testing.expect(t, bd_front_recheck(nil), "nil front recheck passes trivially")
}

@(test)
backdrop_verify3_darwin_health_recheck_falling_branch :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
	eff := w.appearance
	w.phase = .Live
	w.native_state.bound = true
	window_seed_visibility(&w, true)
	// A never-fronted window samples not-visible: the falling edge
	// updates the cache before the (still failing-free) recheck,
	// marks nothing stale and moves no snapshot.
	bd_health_recheck(&w)
	testing.expect(t, w.native_state.vis_seeded && !w.native_state.vis_cached, "falling edge cached by health recheck")
	testing.expect(t, !w.metrics_stale, "falling edge marks nothing stale")
	testing.expect(t, w.appearance == eff && w.last_appearance == eff, "health recheck moves no snapshot")
	testing.expect_value(t, w.failure, Failure.None)
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
}

@(test)
backdrop_verify3_darwin_order_front_out_occlusion_consistency :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
	eff := w.appearance
	w.phase = .Live
	w.native_state.bound = true
	window_seed_visibility(&w, false)
	// Order the test-owned window front without activation, then let
	// the occlusion path sample it: the cached bit must afterwards
	// equal a fresh sampler read, stale marking happens iff that
	// read is a rising edge, and no failure is recorded either way
	// (the sampled result depends on the host display setup).
	intrinsics.objc_send(nil, Id(w.native_state.window), "orderFront:", Id(nil))
	now := bd_sample_visible(&w)
	bd_occlusion(&w)
	testing.expect_value(t, w.native_state.vis_cached, now)
	if now {
		testing.expect(t, w.metrics_stale, "rising edge from orderFront marks metrics stale")
	} else {
		testing.expect(t, !w.metrics_stale, "not-visible orderFront sample marks nothing stale")
	}
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect(t, w.appearance == eff && w.last_appearance == eff, "orderFront sample moves no snapshot")
	// Ordering back out is a falling (or still-hidden) edge: the
	// cache follows the sampler, nothing is scheduled or failed.
	intrinsics.objc_send(nil, Id(w.native_state.window), "orderOut:", Id(nil))
	bd_occlusion(&w)
	testing.expect(t, !w.native_state.vis_cached, "orderOut caches not-visible")
	testing.expect_value(t, w.failure, Failure.None)
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
}
