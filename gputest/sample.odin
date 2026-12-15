#+build darwin
package gputest

// Device name, device memory and Mach task memory samples for benchmark reporting. These
// are diagnostic queries only: no sampling happens inside any encode path.

import "core:strings"
import NS "core:sys/darwin/Foundation"
import lc "lifecycle"

foreign import sys_lib "system:System.framework"

@(private = "file")
MACH_TASK_BASIC_INFO :: 20

@(private = "file")
Mach_Time_Value :: struct {
	seconds:      i32,
	microseconds: i32,
}

@(private = "file")
Mach_Task_Basic_Info :: struct {
	virtual_size:      u64,
	resident_size:     u64,
	resident_size_max: u64,
	user_time:         Mach_Time_Value,
	system_time:       Mach_Time_Value,
	policy:            i32,
	suspend_count:     i32,
}
#assert(size_of(Mach_Task_Basic_Info) == 48)

@(default_calling_convention = "c", private = "file")
foreign sys_lib {
	mach_task_self_: u32
	task_info :: proc(target_task: u32, flavor: u32, info: rawptr, count: ^u32) -> i32 ---
}

// Both resident values require a nonzero task port, a zero task_info result and an
// information count of at least 12 u32 words.
@(private)
task_memory :: proc() -> (resident, resident_max: u64, ok: bool) {
	info: Mach_Task_Basic_Info
	count := u32(size_of(Mach_Task_Basic_Info) / size_of(u32))
	task := mach_task_self_
	if task == 0 {return 0, 0, false}
	if task_info(task, MACH_TASK_BASIC_INFO, &info, &count) != 0 {return 0, 0, false}
	if count < 12 {return 0, 0, false}
	return info.resident_size, info.resident_size_max, true
}

// Sampled at the caller's chosen points: device allocated bytes, Mach resident and resident
// maximum bytes, each with its own validity.
memory :: proc(f: ^Fixture) -> (s: Memory_Sample) {
	if r := renderer(f); r != nil && r.device != nil {
		s.device_allocated = u64(r.device->currentAllocatedSize())
		s.device_valid = true
	}
	res, mx, ok := task_memory()
	if ok {
		s.resident, s.resident_max = res, mx
		s.resident_valid = true
		s.resident_max_valid = true
	}
	return
}

// Clones the device name with the supplied allocator before the pool drains. Delete the
// result with the same allocator. Allocation failure reports .Allocation.
device_name :: proc(f: ^Fixture, allocator := context.allocator) -> (string, Status) {
	if f == nil {return "", .Owner}
	inp := lc.Input {
		op                = .Renderer,
		expected_gen      = f.rec.gen,
		identity_mismatch = owner_bad(f.self, f, f.thread),
	}
	if st, _ := lc.transition(lc.Records{f = &f.rec}, inp); st != .Ok {return "", st}
	// An active scope refuses before the output fault, allocation and any Metal call.
	if f.rec.scope != .None {return "", .Busy}
	if should_fail(&f.fault.output) {return "", .Allocation}
	NS.scoped_autoreleasepool()
	name := f.renderer.device->name()->odinString()
	clone, err := strings.clone(name, allocator)
	if err != nil {return "", .Allocation}
	return clone, .Ok
}
