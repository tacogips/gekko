#+build darwin
#+test
package gekko_scene_paint

// The shared pass-shape matrix through `native_check`, which never encodes.

import "core:testing"
import metal "../metal"
import window "../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
pass_shapes :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: metal.Renderer
	if reason := metal.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer metal.renderer_destroy(&r)
	tex := metal.pass_case_texture(r.device, 16, 12)
	extra := metal.pass_case_texture(r.device, 16, 12)
	if !testing.expect(t, tex != nil && extra != nil) {return}
	defer tex->release()
	defer extra->release()
	st: State
	for c in metal.Pass_Case {
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Load)
		metal.pass_case_apply(rpd, c, extra, 16, 12)
		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		f := window.Frame{renderer = &r, command_buffer = cmd, pass = rpd, metrics = {pixel_w = 16, pixel_h = 12}}
		err := native_check(&st, &f)
		accepted := metal.pass_case_accepted(c, false)
		testing.expectf(t, (err == .None) == accepted, "%v: %v", c, err)
		testing.expectf(t, att->loadAction() == .Load && cmd->status() == .NotEnqueued, "%v touched the pass", c)
	}
}
