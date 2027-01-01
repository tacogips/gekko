#+build darwin
#+test
package gekko_text

import "core:fmt"
import "core:testing"
import CT "core:sys/darwin/CoreText"
import NS "core:sys/darwin/Foundation"

@(test)
font_base_resolves_families_and_balances_references :: proc(tt: ^testing.T) {
	NS.scoped_autoreleasepool()
	system := CT.FontCreateUIFontForLanguage(.System, 16, nil)
	if !testing.expect(tt, system != nil) {return}
	defer release(rawptr(system))
	system_family := CT.FontCopyFamilyName(system)
	if !testing.expect(tt, system_family != nil) {return}
	defer release(rawptr(system_family))
	system_name, err := cf_to_string(system_family, context.allocator)
	if !testing.expect_value(tt, err, Error.None) {return}
	defer delete(system_name)

	missing :: "Gekko Test Missing Family 86E9D3"
	for request in ([?]struct{family, expected: string}{{"", system_name}, {"Menlo", "Menlo"}, {missing, ""}}) {
		when TEXT_COUNT_WORK {
			builds := work_fonts
			made, released := font_cf_creates, font_cf_releases
			defer testing.expect_value(tt, font_cf_creates - made, font_cf_releases - released)
		}
		font, status := font_base(request.family, 16)
		if !testing.expect_value(tt, status, Error.None) || !testing.expect(tt, font != nil) {return}
		defer font_cf_release(font)
		when TEXT_COUNT_WORK {
			testing.expect_value(tt, work_fonts - builds, 1)
			testing.expect_value(tt, font_cf_creates - made, font_cf_releases - released + 1)
		}
		ref := CT.FontCopyFamilyName(font)
		if !testing.expect(tt, ref != nil) {return}
		defer release(rawptr(ref))
		resolved, name_err := cf_to_string(ref, context.allocator)
		if !testing.expect_value(tt, name_err, Error.None) {return}
		defer delete(resolved)
		if request.family == missing {
			testing.expect(tt, len(resolved) > 0 && resolved != missing)
			fmt.printf("Core Text fallback family: %q\n", resolved)
		} else {
			testing.expect_value(tt, resolved, request.expected)
		}
	}
}
