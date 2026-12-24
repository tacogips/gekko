#+test
#+build darwin
package accessibility

import "core:math"
import "core:testing"

@(test)
checkbox_geometry_and_name_validation :: proc(t: ^testing.T) {
 valid := Checkbox{name="Settings", x=-20, y=4, width=12, height=18}
 testing.expect(t, valid_checkbox(valid))
 invalid := valid
 invalid.name = ""
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.name = "\xff"
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.name = "Settings\x00Hidden"
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.width = 0
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.height = -1
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.x = math.inf_f64(1)
 testing.expect(t, !valid_checkbox(invalid))
 invalid = valid
 invalid.y = math.nan_f64()
 testing.expect(t, !valid_checkbox(invalid))
}

@(test)
checkbox_snapshot_equality :: proc(t: ^testing.T) {
 base := Checkbox{id=7, name="One", x=1, y=2, width=3, height=4, checked=true, enabled=true}
 testing.expect(t, same_checkbox(base, base))
 changed := base; changed.id += 1; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.name = "Two"; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.x += 1; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.y += 1; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.width += 1; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.height += 1; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.checked = false; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.enabled = false; testing.expect(t, !same_checkbox(base, changed))
}

@(test)
element_role_validation :: proc(t: ^testing.T) {
 row := Element{name="Row", width=12, height=18, role=.Menu_Item, selected=true, enabled=false}
 testing.expect(t, valid_checkbox(row))
 row.role = .Button
 testing.expect(t, valid_checkbox(row))
 bad := row; bad.checked = true
 testing.expect(t, !valid_checkbox(bad))
 bad = row; bad.role = .Menu_Item; bad.checked = true
 testing.expect(t, !valid_checkbox(bad))
 bad = row; bad.role = .Checkbox
 testing.expect(t, !valid_checkbox(bad))
 bad.selected = false; bad.checked = true
 testing.expect(t, valid_checkbox(bad))
 bad = row; bad.role = Role(3)
 testing.expect(t, !valid_checkbox(bad))
}

@(test)
element_snapshot_sees_role_and_selection :: proc(t: ^testing.T) {
 base := Element{id=7, name="One", width=3, height=4, enabled=true, role=.Menu_Item}
 changed := base; changed.role = .Button; testing.expect(t, !same_checkbox(base, changed))
 changed = base; changed.selected = true; testing.expect(t, !same_checkbox(base, changed))
}
