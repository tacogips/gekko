#+build darwin
#+test
package window

// Sixth-round Darwin tests from the test step.
//
// - `backdrop_verify6_darwin_hit_test_clear_region`: shrinking the
//   MTK view so the root centre is no longer over it makes
//   `bd_hit_reaches_view` (and therefore `bd_verify`) fail on the
//   blurred hierarchy; restoring the frame verifies again. The
//   earlier negative-branch suite covers material, hidden effect,
//   layer opacity, titlebar and content view, but not the
//   hit-test geometry branch.
// - `backdrop_verify6_darwin_release_one_zero_window_all_tokens`:
//   releasing any single token on a zero Window (no native objects,
//   as on early acquisition-failure paths) is a no-op for every
//   token kind.

import "base:intrinsics"
import "core:testing"
import bd "backdrop"
import gm "../metal"
import NS "core:sys/darwin/Foundation"

@(test)
backdrop_verify6_darwin_hit_test_clear_region :: proc(t: ^testing.T) {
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
	testing.expect(t, v2_make_blurred(&w, &f, alpha, &r), "blurred hierarchy installed")
	eff := w.appearance
	testing.expect(t, bd_hit_reaches_view(&w), "centre hit reaches MTK view at full frame")
	testing.expect(t, bd_verify(&w, eff), "blurred hierarchy verifies at full frame")
	// Shrink the MTK view to a small corner: the root centre now
	// hits the effect view instead, so the hit-test branch fails
	// verification.
	intrinsics.objc_send(nil, Id(w.native_state.view), "setFrame:", NS.Rect{{0, 0}, {NS.Float(10), NS.Float(10)}})
	testing.expect(t, !bd_hit_reaches_view(&w), "centre hit misses shrunken MTK view")
	testing.expect(t, !bd_verify(&w, eff), "hit-test geometry failure fails verify")
	// Restoring the full frame makes the centre hit the MTK view
	// (topmost subview) again.
	intrinsics.objc_send(nil, Id(w.native_state.view), "setFrame:", BDT_FRAME)
	testing.expect(t, bd_hit_reaches_view(&w), "restored frame hit reaches MTK view")
	testing.expect(t, bd_verify(&w, eff), "restored frame verifies again")
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
}

@(test)
backdrop_verify6_darwin_release_one_zero_window_all_tokens :: proc(t: ^testing.T) {
	w: Window
	for tok in ([7]bd.Token{.Window, .Metal, .Root, .Effect, .Effect_Parent, .Metal_Parent, .Content}) {
		bd_release_one(&w, tok)
		testing.expect_value(t, bd_held_count(&w), 0)
		testing.expect(t, w.native_state.window == nil && w.native_state.view == nil && w.native_state.root == nil && w.native_state.effect == nil)
		testing.expect(t, !w.native_state.vis_seeded && !w.native_state.vis_cached)
	}
}
