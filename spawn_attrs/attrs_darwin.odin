#+build darwin
package gekko_spawn_attrs

// A checked owner of one Darwin posix_spawnattr_t: set up for a child in its own process group,
// with only its declared descriptors, default signal actions and an unblocked mask. It imports no
// framework and starts no process. File actions, argv, environment, the launch, its PID, signals,
// cancellation and reaping stay with the adapter that borrows the attributes.

import "core:c"

foreign import libSystem "system:System"

@(private, default_calling_convention = "c")
foreign libSystem {
	posix_spawnattr_init :: proc(attr: ^rawptr) -> c.int ---
	posix_spawnattr_destroy :: proc(attr: ^rawptr) -> c.int ---
	posix_spawnattr_setflags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	posix_spawnattr_setpgroup :: proc(attr: ^rawptr, group: i32) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attr: ^rawptr, mask: ^u32) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attr: ^rawptr, mask: ^u32) -> c.int ---
}

// POSIX_SPAWN_SETPGROUP, SETSIGDEF, SETSIGMASK and CLOEXEC_DEFAULT from <spawn.h>.
@(private = "file")
FLAGS :: i16(0x0002 | 0x0004 | 0x0008 | 0x4000)
#assert(FLAGS == 0x400e)

// The native call a failure came from.
Operation :: enum u8 {
	None,
	Init,
	Set_Flags,
	Set_Process_Group,
	Set_Default_Signals,
	Set_Blocked_Signals,
	Destroy,
}

Status :: enum u8 {
	None,
	Nil_Owner,
	Copied_Owner, // the owner is not at the address it was initialized at
	Already_Initialized,
	Not_Initialized,
	Native, // `operation` returned `code`
}

// The zero value is success.
Error :: struct {
	status:    Status,
	operation: Operation,
	code:      i32, // the native return code of `operation`
	cleanup:   i32, // the native code of a destroy that failed while unwinding `operation`
}

Config :: struct {
	group:           i32, // process group of the child; zero makes it the leader of its own
	default_signals: u32, // signal set reset to the default action (a Darwin sigset_t)
	blocked_signals: u32, // signal mask the child starts with
}

DEFAULT_CONFIG :: Config{group = 0, default_signals = 0xffff_ffff, blocked_signals = 0}

// The zero value is an empty owner. An initialized one must stay at its address: a copy is
// refused. Its fields belong to the `attrs_*` procedures.
Attrs :: struct {
	native: rawptr, // the posix_spawnattr_t slot
	self:   ^Attrs,
}

// Native calls, replaceable by tests.
@(private)
Native_Ops :: struct {
	init:        proc(slot: ^rawptr) -> i32,
	set_flags:   proc(slot: ^rawptr, flags: i16) -> i32,
	set_group:   proc(slot: ^rawptr, group: i32) -> i32,
	set_default: proc(slot: ^rawptr, mask: u32) -> i32,
	set_blocked: proc(slot: ^rawptr, mask: u32) -> i32,
	destroy:     proc(slot: ^rawptr) -> i32,
}

@(private = "file")
native_ops := Native_Ops {
	init = proc(slot: ^rawptr) -> i32 {return posix_spawnattr_init(slot)},
	set_flags = proc(slot: ^rawptr, flags: i16) -> i32 {return posix_spawnattr_setflags(slot, flags)},
	set_group = proc(slot: ^rawptr, group: i32) -> i32 {return posix_spawnattr_setpgroup(slot, group)},
	set_default = proc(slot: ^rawptr, mask: u32) -> i32 {
		set := mask
		return posix_spawnattr_setsigdefault(slot, &set)
	},
	set_blocked = proc(slot: ^rawptr, mask: u32) -> i32 {
		set := mask
		return posix_spawnattr_setsigmask(slot, &set)
	},
	destroy = proc(slot: ^rawptr) -> i32 {return posix_spawnattr_destroy(slot)},
}

@(private, thread_local)
ops_seam: ^Native_Ops

@(private = "file")
ops :: proc() -> ^Native_Ops {
	return ops_seam if ops_seam != nil else &native_ops
}

// Creates and configures the attributes in an empty owner. On any failure the owner is left
// empty, the attributes are destroyed exactly once if they were created, and nothing may be
// spawned with them.
attrs_init :: proc(attrs: ^Attrs, config: Config) -> Error {
	if attrs == nil {
		return {status = .Nil_Owner}
	}
	if attrs.self != nil {
		return {status = .Already_Initialized if attrs.self == attrs else .Copied_Owner}
	}
	native := ops()
	if code := native.init(&attrs.native); code != 0 {
		attrs^ = {}
		return {status = .Native, operation = .Init, code = code}
	}
	failed := Operation.Set_Flags
	code := native.set_flags(&attrs.native, FLAGS)
	if code == 0 {
		failed, code = .Set_Process_Group, native.set_group(&attrs.native, config.group)
	}
	if code == 0 {
		failed, code = .Set_Default_Signals, native.set_default(&attrs.native, config.default_signals)
	}
	if code == 0 {
		failed, code = .Set_Blocked_Signals, native.set_blocked(&attrs.native, config.blocked_signals)
	}
	if code != 0 {
		cleanup := native.destroy(&attrs.native)
		attrs^ = {}
		return {.Native, failed, code, cleanup}
	}
	attrs.self = attrs
	return {}
}

// The posix_spawnattr_t address for one synchronous posix_spawn call. It is valid until that
// call returns, while `attrs` stays initialized at the same address. Nil on error.
attrs_borrow :: proc(attrs: ^Attrs) -> (^rawptr, Error) {
	if attrs == nil {
		return nil, {status = .Nil_Owner}
	}
	if attrs.self != attrs {
		return nil, {status = .Not_Initialized if attrs.self == nil else .Copied_Owner}
	}
	return &attrs.native, {}
}

// Destroys the attributes once and empties the owner, whether or not the launch succeeded. An
// empty owner is a no-op. A destroy failure is reported and the owner is emptied all the same: it
// says nothing about a child that was already spawned, which the adapter still has to reap.
attrs_destroy :: proc(attrs: ^Attrs) -> Error {
	if attrs == nil {
		return {status = .Nil_Owner}
	}
	if attrs.self == nil {
		return {}
	}
	if attrs.self != attrs {
		return {status = .Copied_Owner}
	}
	code := ops().destroy(&attrs.native)
	attrs^ = {}
	if code != 0 {
		return {status = .Native, operation = .Destroy, code = code}
	}
	return {}
}
