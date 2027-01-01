#+build darwin
#+test
package gekko_text

import "base:runtime"
import "core:testing"
import NS "core:sys/darwin/Foundation"

@(private = "file")
Family_Allocations :: struct {
	backing: runtime.Allocator,
	calls, fail_at, live: int,
}

@(private = "file")
family_test_alloc :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	// lifetime: the enumeration test keeps its state alive through every call.
	state := (^Family_Allocations)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at {
			return nil, .Out_Of_Memory
		}
		bytes, err := state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			state.live += len(bytes)
		}
		return bytes, err
	case .Free:
		state.live -= old_size
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
font_families_every_allocation_failure_unwinds :: proc(tt: ^testing.T) {
	NS.scoped_autoreleasepool()
	state := Family_Allocations{backing = context.allocator}
	allocator := runtime.Allocator{family_test_alloc, &state}
	names, err := font_families(allocator)
	if !testing.expect_value(tt, err, Error.None) {return}
	testing.expect(tt, len(names) > 0)
	count := state.calls
	for name in names {
		if len(name) > 0 {delete(name, allocator)}
	}
	delete(names, allocator)
	testing.expect_value(tt, state.live, 0)
	for ordinal in 1 ..= count {
		state.calls, state.fail_at = 0, ordinal
		when TEXT_COUNT_WORK {
			made, released := font_cf_creates, font_cf_releases
			defer testing.expect_value(tt, font_cf_creates - made, font_cf_releases - released)
		}
		failed, fail_err := font_families(allocator)
		testing.expect(tt, failed == nil)
		testing.expect_value(tt, fail_err, Error.Allocation)
		testing.expect_value(tt, state.calls, ordinal)
		testing.expect_value(tt, state.live, 0)
	}
}
