#+build darwin
package gekko_text

import CF "core:sys/darwin/CoreFoundation"
import CT "core:sys/darwin/CoreText"

// font_families copies the installed family names in Core Text's order. The
// caller deletes each nonempty string and then the slice with allocator.
font_families :: proc(allocator := context.allocator) -> ([]string, Error) {
	array := font_cf_made(CT.FontManagerCopyAvailableFontFamilyNames())
	if array == nil {
		return nil, .Native
	}
	defer font_cf_release(array)
	count := int(CF.ArrayGetCount(array))
	if count < 0 {
		return nil, .Native
	}
	if count == 0 {
		return nil, .None
	}
	names, alloc_err := make([]string, count, allocator)
	if alloc_err != nil {
		return nil, .Allocation
	}
	for index in 0 ..< count {
		// lifetime: array owns the borrowed name through cf_to_string.
		name := CF.StringRef(CF.ArrayGetValueAtIndex(array, CF.Index(index)))
		copied, err := cf_to_string(name, allocator)
		if err != .None {
			for previous in names[:index] {
				if len(previous) > 0 {
					delete(previous, allocator)
				}
			}
			delete(names, allocator)
			return nil, err
		}
		names[index] = copied
	}
	return names, .None
}
