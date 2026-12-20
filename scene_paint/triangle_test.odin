#+test
package gekko_scene_paint

import "core:testing"
import metal "../metal"
import txt "../text"

@(test)
triangle_storage_and_admission :: proc(t: ^testing.T) {
	plan, ok := plan_storage(size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot), 3, 0)
	testing.expect(t, ok)
	testing.expect(t, plan.triangles >= plan.staged)
	testing.expect(t, plan.total >= plan.triangles + 3 * size_of(metal.Triangle))
	testing.expect_value(t, first_failure(Facts{project_triangle_bad = true}), Error.Bad_Input)
	testing.expect_value(t, first_failure(Facts{project_short = true}), Error.Capacity)
}
