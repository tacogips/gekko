#+test
#+build darwin
package window

import "core:testing"
import NS "core:sys/darwin/Foundation"

@(test)
refocus_reuses_live_window :: proc(t: ^testing.T) {
	if !bool(NS.Thread.isMainThreadStatic()) { return }
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p: BProbe
	w: Window
	testing.expect(t,!request_focus(nil) && !request_focus(&w))
	if !testing.expect(t,window_begin(&w,b_config(&f,.Blurred,true),b_hooks(),&p,&f.b)) { return }
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t,window_enter_init(&w))
	testing.expect_value(t,f.counts[.Front],1)
	testing.expect(t,request_focus(&w))
	testing.expect_value(t,f.counts[.Front],2)
	testing.expect(t,w.phase == .Live && !w.stopped && w.acquired == SLOTS_ALL)
	w.depth += 1
	testing.expect(t,!request_focus(&w))
	w.depth -= 1
	request_close(&w)
	testing.expect(t,!request_focus(&w))
	testing.expect_value(t,f.counts[.Front],2)
	testing.expect(t,finish(&w))
	testing.expect_value(t,f.counts[.Close_Native],1)
}
