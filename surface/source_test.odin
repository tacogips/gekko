#+test
#+build darwin
#+vet !unused-imports
package gekko_surface

import "core:testing"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"

when SURFACE_TEST_HOOKS {

	@(test)
	source_tokens_name_one_allocation :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		r: gpu.Renderer
		if reason := m.renderer_init(&r); reason != "" {
			defer delete(reason)
			testing.expectf(t, false, "renderer: %s", reason)
			return
		}
		defer m.renderer_destroy(&r)
		c: Compositor
		if !testing.expect_value(t, init(&c, &r), Error.None) {return}
		defer destroy(&c)
		target: Target
		defer release(&target)

		_, err := source(&c, nil)
		testing.expect_value(t, err, Error.Invalid_Argument)
		_, err = source(nil, &target)
		testing.expect_value(t, err, Error.Invalid_Argument)
		_, err = source(&c, &target)
		testing.expect_value(t, err, Error.Invalid_Use)
		_, err = borrow({})
		testing.expect_value(t, err, Error.Invalid_Argument)

		testing.expect_value(t, ensure(&c, &target, {4, 3}), Error.None)
		token, terr := source(&c, &target)
		testing.expect_value(t, terr, Error.None)
		view, verr := borrow(token)
		testing.expect_value(t, verr, Error.None)
		testing.expect(t, view.renderer == &r && view.texture == target.tex && view.size == (Size{4, 3}))

		// Reuse keeps the serial; a resize replaces it.
		testing.expect_value(t, ensure(&c, &target, {4, 3}), Error.None)
		_, verr = borrow(token)
		testing.expect_value(t, verr, Error.None)
		testing.expect_value(t, ensure(&c, &target, {5, 3}), Error.None)
		_, verr = borrow(token)
		testing.expect_value(t, verr, Error.Incompatible)

		token, _ = source(&c, &target)
		release(&target)
		_, verr = borrow(token)
		testing.expect_value(t, verr, Error.Incompatible)

		testing.expect_value(t, ensure(&c, &target, {4, 3}), Error.None)
		token, _ = source(&c, &target)
		destroy(&c)
		_, verr = borrow(token)
		testing.expect_value(t, verr, Error.Invalid_Use)
		testing.expect_value(t, init(&c, &r), Error.None)
		_, verr = borrow(token)
		testing.expect_value(t, verr, Error.Incompatible)
	}
}
