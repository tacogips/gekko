#+build darwin
#+test
package window

// Fourth-round Darwin tests from the test step: token-stack edges
// not covered by the third round — removal and release on an empty
// stack, duplicate tokens (removal takes the first occurrence), and
// a repeated bd_release_tokens as a no-op. Pure bookkeeping on a
// zero Window: no native objects are created or released. The last test runs a fake session.

import "core:testing"

@(test)
backdrop_verify4_darwin_token_stack_empty_duplicate_and_double_release :: proc(t: ^testing.T) {
	w: Window
	// Empty stack: removal is a no-op and pops report nothing.
	bd_token_remove(&w, .Window)
	testing.expect_value(t, bd_held_count(&w), 0)
	empty_tok, empty_ok := bd_token_pop(&w)
	testing.expect(t, !empty_ok && empty_tok == .Window, "empty pop reports the zero token")
	// Duplicate tokens: removing .Window takes the first occurrence,
	// leaving [.Metal, .Window] to pop in reverse.
	bd_token_push(&w, .Window)
	bd_token_push(&w, .Metal)
	bd_token_push(&w, .Window)
	testing.expect_value(t, bd_held_count(&w), 3)
	bd_token_remove(&w, .Window)
	testing.expect_value(t, bd_held_count(&w), 2)
	testing.expect(t, bd_has_token(&w, .Window) && bd_has_token(&w, .Metal), "one duplicate of each remains")
	top_dup, top_dup_ok := bd_token_pop(&w)
	testing.expect(t, top_dup_ok && top_dup == .Window, "remaining duplicate pops first")
	next_tok, next_ok := bd_token_pop(&w)
	testing.expect(t, next_ok && next_tok == .Metal, "metal pops last")
	// Releasing twice: the first drains, the second touches nothing.
	bd_token_push(&w, .Root)
	bd_token_push(&w, .Effect)
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
	testing.expect(t, w.native_state.window == nil && w.native_state.view == nil && w.native_state.root == nil && w.native_state.effect == nil)
	// The drained stack is reusable from empty.
	bd_token_push(&w, .Content)
	testing.expect_value(t, bd_held_count(&w), 1)
	reused_tok, reused_ok := bd_token_pop(&w)
	testing.expect(t, reused_ok && reused_tok == .Content, "drained stack accepts new tokens")
	testing.expect_value(t, bd_held_count(&w), 0)
}

// A detach that already removed the content token leaves every other token to be released
// exactly once, in reverse.
@(test)
backdrop_detached_content_is_released_once :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p: BProbe
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect_value(t, bd_held_count(&w), 7)
	bd_token_remove(&w, .Content) // as the native detach does before the unwind
	testing.expect_value(t, bd_held_count(&w), 6)
	testing.expect(t, finish(&w))
	testing.expect_value(t, f.phys_disconnects, 2) // the two parent links
	testing.expect_value(t, f.phys_releases, 4) // window, metal view, root, effect
	testing.expect_value(t, f.phys_closes, 0) // Close_Native closed the window already
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.native_state.n_tokens, 0)
}
