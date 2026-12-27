#+build darwin
#+test
package gekko_surface

// The shared pass-shape matrix through `check_pass`, which never opens an encoder. Surface
// ignores a resolve texture on an otherwise unused attachment.

import "core:testing"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
pass_shapes :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gpu.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	dest := m.pass_case_texture(r.device, 16, 12)
	extra := m.pass_case_texture(r.device, 16, 12)
	source := m.pass_case_texture(r.device, 16, 12)
	if !testing.expect(t, dest != nil && extra != nil && source != nil) {return}
	defer dest->release()
	defer extra->release()
	defer source->release()
	comp := Compositor{renderer = &r, queue = r.queue}
	target := Target{tex = source, size = {16, 12}}
	for c in m.Pass_Case {
		pass := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := pass->colorAttachments()->object(0)
		att->setTexture(dest)
		att->setLoadAction(.Load)
		att->setStoreAction(.Store)
		m.pass_case_apply(pass, c, extra, 16, 12)
		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		err := check_pass(&comp, &target, cmd, pass, {16, 12})
		accepted := m.pass_case_accepted(c, true)
		testing.expectf(t, (err == .None) == accepted, "%v: %v", c, err)
		testing.expectf(t, att->loadAction() == .Load && cmd->status() == .NotEnqueued, "%v touched the pass", c)
	}
}
