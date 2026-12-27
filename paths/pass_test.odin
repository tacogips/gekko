#+build darwin
#+test
package gekko_paths

// The shared pass-shape matrix through `encode_paths`: rejections leave the descriptor and
// command stream untouched.

import "core:testing"
import metal "../metal"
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
	p: Painter
	if !testing.expect_value(t, painter_init(&p, &r), Error.None) {return}
	defer painter_destroy(&p)
	tex := metal.pass_case_texture(r.device, 16, 12)
	extra := metal.pass_case_texture(r.device, 16, 12)
	if !testing.expect(t, tex != nil && extra != nil) {return}
	defer tex->release()
	defer extra->release()
	for c in metal.Pass_Case {
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Load)
		att->setClearColor(MTL.ClearColor{1, 0, 1, 1})
		metal.pass_case_apply(rpd, c, extra, 16, 12)
		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		err := encode_paths(&p, cmd, rpd, Target{logical = {16, 12}, pixels = {16, 12}}, nil, MTL.ClearColor{0, 0, 0, 1})
		accepted := metal.pass_case_accepted(c, false)
		testing.expectf(t, (err == .None) == accepted, "%v: %v", c, err)
		if !accepted {
			testing.expectf(t, att->loadAction() == .Load && att->clearColor() == MTL.ClearColor{1, 0, 1, 1} && cmd->status() == .NotEnqueued, "%v touched the pass", c)
		}
	}
}
