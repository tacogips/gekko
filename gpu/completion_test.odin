#+test
#+build darwin
package gekko_gpu

import "core:testing"
import m "../metal"
import NS "core:sys/darwin/Foundation"

@(test)
latch_reports_completion_and_tolerates_repeats :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	testing.expect(t, !latch_init(nil))
	testing.expect(t, latch_block(nil) == nil)
	testing.expect_value(t, latch_state(nil), Latch_State.Pending)
	latch_destroy(nil)

	l: Latch
	testing.expect(t, latch_block(&l) == nil)
	if !testing.expect(t, latch_init(&l)) {return}
	testing.expect(t, !latch_init(&l))
	testing.expect(t, latch_block(&l) != nil)
	testing.expect_value(t, latch_state(&l), Latch_State.Pending)
	cmd := r.queue->commandBuffer()
	testing.expect(t, on_complete(cmd, latch_block(&l)))
	cmd->commit()
	cmd->waitUntilCompleted()
	for _ in 0 ..< 1000000 {
		if latch_state(&l) != .Pending {break}
		NS.scoped_autoreleasepool()
	}
	testing.expect_value(t, latch_state(&l), Latch_State.Completed)
	latch_destroy(&l)
	latch_destroy(&l)
	testing.expect(t, latch_block(&l) == nil)
}

// The alias must keep the deferred drain of the Foundation procedure.
@(test)
scoped_pool_alias_drains_at_scope_exit :: proc(t: ^testing.T) {
	obj := NS.Object.alloc()->init()
	defer obj->release()
	obj->retain()
	{
		scoped_pool()
		obj->autorelease()
	}
	testing.expect_value(t, obj->retainCount(), NS.UInteger(1))
}
