package window

// Facts about the process that an observation of an unattended session needs, and the pure
// decision over them. The reader is unattended_process_facts (unattended_observe.odin).

import "core:fmt"

UNATTENDED_FACT_CLASSES :: 4
UNATTENDED_CLASS_BYTES :: 48

// NSApplicationActivationPolicy as AppKit reports it. -1: the system has no answer.
UNATTENDED_POLICY_ACCESSORY :: 1
// May not create windows or be activated. A hidden session under load can read it for one sample,
// so an observation accepts it. Reusing an existing singleton requires Accessory.
UNATTENDED_POLICY_PROHIBITED :: 2

// Bounded copy of an Objective-C class name; longer names are cut.
Unattended_Class_Name :: struct {
	bytes: [UNATTENDED_CLASS_BYTES]u8,
	len:   int,
}

// Plain values from one reading; nothing in it is borrowed. The zero value is refused.
Unattended_Process_Facts :: struct {
	exists:          bool, // NSApp exists; false leaves every other field zero
	policy:          int,
	active:          bool,
	running:         bool,
	key_window:      bool,
	windows:         int,
	visible_windows: int, // all of them, also beyond the names kept
	visible_classes: [UNATTENDED_FACT_CLASSES]Unattended_Class_Name,
}

unattended_policy_inert :: proc(policy: int) -> bool {
	return policy == UNATTENDED_POLICY_ACCESSORY || policy == UNATTENDED_POLICY_PROHIBITED
}

unattended_created_ok :: proc(set_ok: bool, f: Unattended_Process_Facts) -> bool {
	return set_ok && unattended_facts_inert(f)
}

unattended_facts_inert :: proc(f: Unattended_Process_Facts) -> bool {
	return f.exists && unattended_policy_inert(f.policy) && !f.active && !f.running && !f.key_window && f.visible_windows == 0
}

unattended_singleton_probe :: proc(f: Unattended_Process_Facts) -> Singleton_Probe {
	return {
		exists         = f.exists,
		accessory      = f.policy == UNATTENDED_POLICY_ACCESSORY,
		active         = f.active,
		running        = f.running,
		key_window     = f.key_window,
		visible_window = f.visible_windows != 0,
	}
}

// One line for a failed check, written into buf and cut to fit. The result borrows buf.
unattended_facts_text :: proc(buf: []u8, f: Unattended_Process_Facts) -> string {
	f := f
	names: [UNATTENDED_FACT_CLASSES]string
	n := clamp(f.visible_windows, 0, UNATTENDED_FACT_CLASSES)
	for i in 0 ..< n {
		c := &f.visible_classes[i]
		names[i] = string(c.bytes[:clamp(c.len, 0, UNATTENDED_CLASS_BYTES)])
	}
	return fmt.bprintf(buf, "exists=%v policy=%d active=%v running=%v key=%v windows=%d visible=%d classes=%v",
		f.exists, f.policy, f.active, f.running, f.key_window, f.windows, f.visible_windows, names[:n])
}
