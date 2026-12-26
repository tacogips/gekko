#+build darwin
package gekko_metal

// Test seams for failures that a healthy device never produces. They are thread local and
// unarmed by default, in which state they change nothing.

// Which native step of the teardown fence reports failure.
Drain_Fault :: enum {
	None,
	No_Fence,     // no command buffer for the fence
	Failed_Fence, // the fence ends in a status other than Completed
}

@(private, thread_local)
armed_drain: Drain_Fault
@(private, thread_local)
armed_init: Init_Trace
@(private, thread_local)
released_refs: int

// Stays armed until `.None` is armed.
drain_fault_arm :: proc(fault: Drain_Fault) {
	armed_drain = fault
}

// Arms the teardown fault a tool's environment names, `no_fence` or `failed_fence`. Any other
// text, including the empty string, leaves the state unchanged.
drain_fault_arm_named :: proc(name: string) {
	switch name {
	case "no_fence":
		armed_drain = .No_Fence
	case "failed_fence":
		armed_drain = .Failed_Fence
	}
}

// Makes `stage` report a failed acquisition in `renderer_init_checked` and in the string-only
// `renderer_init` until `.Not_Run` is armed. Arming restarts the reference counts.
init_fault_arm :: proc(stage: Init_Status) {
	armed_init = {fail = stage}
}

// References taken and given back by initialization attempts since the fault was armed.
init_fault_counts :: proc() -> (acquired, released: int) {
	return armed_init.acquired, armed_init.released
}

// Renderer references this thread has released through teardown.
released_references :: proc() -> int {
	return released_refs
}
