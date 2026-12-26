#+build darwin
package window

// A repeating main-thread timer that a host owns, independent of any window session, and the
// native steps it shares with the session health timer.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import NS "core:sys/darwin/Foundation"

Timer_Error :: enum u8 {
	None,
	Not_Main_Thread,
	Invalid_Argument, // interval, delay or callback
	Invalid_Owner, // nil, or a copy of an owner that holds a timer
	Already_Started, // the owner holds a timer until `timer_release` succeeds
	Not_Active, // never started, or invalidated
	Busy, // called from the tick: release again after it returned
	Native, // the block, timer or date could not be created
}

Timer_Tick :: #type proc(timer: ^Service_Timer, user: rawptr)

// Opaque: its fields belong to the `timer_*` procedures. The zero value is an empty owner. A
// started owner must stay at the same address until `timer_release` returns `.None`.
Service_Timer :: struct {
	self:  ^Service_Timer, // set while the owner holds a timer, so a copy is recognized
	timer: ^NS.Timer, // +1, scheduled on the main run loop
	block: ^NS.Block, // +1
	tick:  Timer_Tick,
	user:  rawptr, // lifetime: borrowed from the host until `timer_release` returns `.None`
	live:  bool, // false once invalidated: no further delivery
	depth: int, // callbacks on the stack
}

// Native steps, replaceable by tests.
@(private)
Timer_Ops :: struct {
	main_thread: proc() -> bool,
	block:       proc(owner: ^Service_Timer) -> ^NS.Block,
	schedule:    proc(seconds: f64, block: ^NS.Block, common: bool) -> ^NS.Timer,
	date:        proc(delay: f64) -> ^NS.Date,
	move:        proc(timer: ^NS.Timer, date: ^NS.Date),
	invalidate:  proc(timer: ^NS.Timer),
	drop_timer:  proc(timer: ^NS.Timer),
	drop_block:  proc(block: ^NS.Block),
}

@(private)
native_timer_ops := Timer_Ops {
	main_thread = proc() -> bool {return bool(NS.Thread.isMainThreadStatic())},
	block = proc(owner: ^Service_Timer) -> ^NS.Block {
		return NS.Block_createLocalWithParam(owner, service_timer_fire)
	},
	// Scheduled in the default mode of the calling (main) thread; `common` adds the same timer
	// to the common modes, so it also fires while a menu or a resize tracks events.
	schedule = proc(seconds: f64, block: ^NS.Block, common: bool) -> ^NS.Timer {
		timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(NS.TimeInterval(seconds), true, auto_cast block)
		if timer == nil {
			return nil
		}
		timer->retain() // kept beyond the pool that scheduled it
		if common {
			loop := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSRunLoop")), "mainRunLoop")
			intrinsics.objc_send(nil, loop, "addTimer:forMode:", timer, NS.RunLoopCommonModes)
		}
		return timer
	},
	date = proc(delay: f64) -> ^NS.Date { // autoreleased
		class := (^NS.Object)(intrinsics.objc_find_class("NSDate"))
		return intrinsics.objc_send(^NS.Date, class, "dateWithTimeIntervalSinceNow:", delay)
	},
	move = proc(timer: ^NS.Timer, date: ^NS.Date) {timer->setFireDate(date)},
	invalidate = proc(timer: ^NS.Timer) {timer->invalidate()},
	drop_timer = proc(timer: ^NS.Timer) {timer->release()},
	drop_block = proc(block: ^NS.Block) {block->release()},
}

@(private, thread_local)
timer_ops_seam: ^Timer_Ops

@(private = "file")
timer_ops :: proc() -> ^Timer_Ops {
	return timer_ops_seam if timer_ops_seam != nil else &native_timer_ops
}

// Releases an invalidated timer, then the block it ran, once each. Nil handles are skipped.
@(private)
timer_drop :: proc(ops: ^Timer_Ops, timer: ^^NS.Timer, block: ^^NS.Block) {
	if timer^ != nil {
		ops.drop_timer(timer^)
		timer^ = nil
	}
	if block^ != nil {
		ops.drop_block(block^)
		block^ = nil
	}
}

// Schedules `tick(t, user)` every `interval_seconds` on the main run loop, in the default mode
// and, with `common_modes`, in the common modes too. On any error `t` is left as it was; an
// empty owner stays empty. A live owner never gets a second timer.
timer_start :: proc(t: ^Service_Timer, interval_seconds: f64, tick: Timer_Tick, user: rawptr, common_modes := false) -> Timer_Error {
	ops := timer_ops()
	if !ops.main_thread() {return .Not_Main_Thread}
	if t == nil || (t.self != nil && t.self != t) {return .Invalid_Owner}
	if t.self == t {return .Already_Started}
	if !(interval_seconds > 0) || math.is_inf(interval_seconds) || tick == nil {return .Invalid_Argument}
	NS.scoped_autoreleasepool()
	block := ops.block(t)
	if block == nil {return .Native}
	timer := ops.schedule(interval_seconds, block, common_modes)
	if timer == nil {
		ops.drop_block(block)
		return .Native
	}
	t^ = {self = t, timer = timer, block = block, tick = tick, user = user, live = true}
	return .None
}

// Whether ticks can still be delivered. False off the main thread.
timer_active :: proc(t: ^Service_Timer) -> bool {
	return timer_ops().main_thread() && t != nil && t.self == t && t.live
}

// Moves the next fire to `delay_seconds` from now; the repeating interval is unchanged. A large
// delay parks the timer. On error the schedule is left as it was.
timer_set_next :: proc(t: ^Service_Timer, delay_seconds: f64) -> Timer_Error {
	ops := timer_ops()
	if !ops.main_thread() {return .Not_Main_Thread}
	if t == nil || (t.self != nil && t.self != t) {return .Invalid_Owner}
	if t.self == nil || !t.live {return .Not_Active}
	if !(delay_seconds >= 0) || math.is_inf(delay_seconds) {return .Invalid_Argument}
	NS.scoped_autoreleasepool()
	date := ops.date(delay_seconds)
	if date == nil {return .Native}
	ops.move(t.timer, date)
	return .None
}

// Stops delivery at once. Safe to repeat and to call from the tick. Ignored off the main thread
// and for anything but a started owner. The handles stay owned until `timer_release`.
timer_invalidate :: proc(t: ^Service_Timer) {
	ops := timer_ops()
	if !ops.main_thread() || t == nil || t.self != t || !t.live {return}
	t.live = false
	ops.invalidate(t.timer)
}

// Invalidates, then releases the timer and its block and empties `t`. From the tick it returns
// `.Busy` and keeps both handles and `user` borrowed; call it again after the tick returned. An
// empty owner is `.None`.
timer_release :: proc(t: ^Service_Timer) -> Timer_Error {
	ops := timer_ops()
	if !ops.main_thread() {return .Not_Main_Thread}
	if t == nil || (t.self != nil && t.self != t) {return .Invalid_Owner}
	if t.self == nil {return .None}
	timer_invalidate(t)
	if t.depth > 0 {return .Busy}
	timer_drop(ops, &t.timer, &t.block)
	t^ = {}
	return .None
}

// lifetime: `user_data` is the owner that created the block. The block is released only by
// `timer_release`, which refuses while a callback is on the stack.
@(private)
service_timer_fire :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	t := (^Service_Timer)(user_data)
	if t == nil || t.self != t || !t.live || timer == nil || t.timer != timer {
		return
	}
	NS.scoped_autoreleasepool()
	t.depth += 1
	t.tick(t, t.user)
	t.depth -= 1
}
