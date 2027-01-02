#+build darwin
package pasteboard

// Synchronous PNG write and UTF-8 text read/write on the AppKit general pasteboard.
// See pasteboard/design.md and pasteboard/implementation.md.
//
// Contract in one paragraph. All operations run only on the process main thread
// (`pthread_main_np() == 1`), each inside its own autorelease pool, and finish before
// returning. No Objective-C object and no borrowed byte pointer escapes. `read_text`
// returns three distinct observations: absent (`nil, false, .None`), present but empty
// (`nil, true, .None`) and failure (`nil, false, err`). A nonempty success transfers one
// independent allocation made with the caller's allocator; free it exactly once with
// `delete(data, allocator)`. `write_text` validates before it clears, but clear and
// publication are two separate native messages: if publication fails after the clear, the
// previous contents are already gone and `.Native` is returned. There is no rollback, no
// retry and no atomicity, and other processes may change the board between any two
// messages. Bytes are preserved exactly, including embedded NUL.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import "../text_index"

Error :: enum {
	None,
	Wrong_Thread, // not the process main thread (or the thread query failed)
	Invalid_UTF8, // input or native bytes are not strictly valid UTF-8
	Too_Large, // more than text_index.MAX_TEXT_BYTES bytes (the bound is inclusive)
	Allocation, // the supplied allocator is missing or returned unusable storage
	Native, // AppKit returned nil or false where a value was required
	Invalid_PNG, // missing PNG signature or header/trailer framing
}

// Returns the UTF-8 text on the general pasteboard.
//   absent  : data == nil, present == false, err == .None
//   empty   : data == nil, present == true,  err == .None
//   text    : owned exact copy, present == true, err == .None
//   failure : data == nil, present == false, err != .None
// `allocator` must outlive the result; it is consulted only for nonempty text.
read_text :: proc(allocator: runtime.Allocator) -> (data: []u8, present: bool, err: Error) {
	if !thread_ok(pthread_main_np()) {
		return nil, false, .Wrong_Thread
	}
	NS.scoped_autoreleasepool()
	board := acquire_board()
	if board == nil {
		return nil, false, .Native
	}
	return read_from(board, allocator)
}

// Replaces the pasteboard text with exactly `value`. `value` is only borrowed for the
// call. Invalid or oversized input is rejected before anything is cleared. After the
// clear, a failed publication returns `.Native` with the old contents already removed.
write_text :: proc(value: string) -> Error {
	return write_payload(value,false)
}

// Borrow an already encoded PNG for this call. Reject incomplete framing
// before touching AppKit. The producer owns decoding and CRC validation.
write_png :: proc(bytes: []u8) -> Error {
	return write_payload(string(bytes),true)
}

@(private)
png_framed :: proc(s: string) -> bool {
	return len(s) >= 57 && s[:16] == "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" &&
	       s[len(s)-12:] == "\x00\x00\x00\x00IEND\xae\x42\x60\x82"
}

@(private)
write_payload :: proc(value: string, png: bool) -> Error {
	main_ok := thread_ok(pthread_main_np())
	if !main_ok {
		return .Wrong_Thread
	}
	bounded := cap_ok(u64(len(value)))
	if !bounded {
		return .Too_Large
	}
	valid := png_framed(value) if png else text_index.utf8_strict_valid(value)
	if !valid {
		return .Invalid_PNG if png else .Invalid_UTF8
	}
	NS.scoped_autoreleasepool()
	board := acquire_board()
	if board == nil {
		return .Native
	}
	typ := make_type("public.png" if png else UTF8_TYPE)
	if typ == nil {
		return .Native
	}
	defer release(typ)
	data := make_data(value)
	if data == nil {
		return .Native
	}
	defer release(data)
	if !clear_permitted(Write_Gate{main_ok, bounded, valid, board != nil, typ != nil, data != nil}) {
		return .Native
	}
	intrinsics.objc_send(NS.Integer, board, "clearContents")
	if !pb_set_data(board, data, typ) {
		return .Native
	}
	return .None
}

// ---------------------------------------------------------------------------------
// Private decisions. These pure classifiers control the production returns; Lean
// (Bounds.lean) models them and the staged probes compare the two.

@(private)
UTF8_TYPE :: "public.utf8-plain-text"

@(private)
BOARD_CLASS :: AK.Pasteboard

@(private)
Step :: enum u8 {
	Go,
	Absent,
	Empty,
	Native,
	Too_Large,
	Allocation,
	Invalid_UTF8,
}

@(private)
Meta :: enum u8 {
	Failed,
	Absent,
	Present,
}

@(private)
Write_Gate :: struct {
	main, bounded, valid, board, type_ok, data_ready: bool,
}

@(private)
thread_ok :: proc "contextless" (r: c.int) -> bool {
	return r == 1
}

@(private)
cap_ok :: proc "contextless" (n: u64) -> bool {
	return n <= u64(text_index.MAX_TEXT_BYTES)
}

@(private)
clear_permitted :: proc "contextless" (g: Write_Gate) -> bool {
	return g.main && g.bounded && g.valid && g.board && g.type_ok && g.data_ready
}

@(private)
step_error :: proc "contextless" (s: Step) -> Error {
	#partial switch s {
	case .Native:
		return .Native
	case .Too_Large:
		return .Too_Large
	case .Allocation:
		return .Allocation
	case .Invalid_UTF8:
		return .Invalid_UTF8
	}
	return .None
}

@(private)
meta_step :: proc "contextless" (m: Meta) -> Step {
	switch m {
	case .Failed:
		return .Native
	case .Absent:
		return .Absent
	case .Present:
		return .Go
	}
	return .Native
}

@(private)
data_step :: proc "contextless" (data_nil: bool) -> Step {
	return .Native if data_nil else .Go
}

@(private)
size_step :: proc "contextless" (n: u64) -> Step {
	if !cap_ok(n) {
		return .Too_Large
	}
	return .Empty if n == 0 else .Go
}

@(private)
bytes_step :: proc "contextless" (bytes_nil: bool) -> Step {
	return .Native if bytes_nil else .Go
}

@(private)
alloc_pre_step :: proc "contextless" (has_proc: bool) -> Step {
	return .Go if has_proc else .Allocation
}

@(private)
alloc_post_step :: proc "contextless" (no_error, len_ok, ptr_ok: bool) -> Step {
	return .Go if no_error && len_ok && ptr_ok else .Allocation
}

@(private)
copy_step :: proc "contextless" (valid: bool) -> Step {
	return .Go if valid else .Invalid_UTF8
}

// ---------------------------------------------------------------------------------
// Native operations on a borrowed board. Every reference below is borrowed from the
// caller's autorelease pool unless the code releases it itself.

foreign import libsystem "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem {
	// 1 on the process main thread, 0 elsewhere, -1 when the query fails.
	@(private)
	pthread_main_np :: proc() -> c.int ---
}

@(private)
acquire_board :: proc() -> ^NS.Object {
	return (^NS.Object)(AK.Pasteboard.generalPasteboard())
}

@(private)
pb_set_data :: proc(board: ^NS.Object, data, type: ^NS.Object) -> bool {
	return intrinsics.objc_send(bool, board, "setData:forType:", data, type)
}

@(private)
release :: proc(obj: ^NS.Object) {
	intrinsics.objc_send(nil, obj, "release")
}

// Owned (+1) NSString for the constant type name, or nil.
@(private)
make_type :: proc(name := string(UTF8_TYPE)) -> ^NS.Object {
	s := NS.String.alloc()->initWithBytes(raw_data(name), NS.UInteger(len(name)), NS.UTF8StringEncoding)
	return (^NS.Object)(s)
}

// Owned (+1) NSData holding a copy of `value`, or nil. Zero bytes use alloc/init.
@(private)
make_data :: proc(value: string) -> ^NS.Object {
	cls := cast(^NS.Object)intrinsics.objc_find_class("NSData")
	obj := intrinsics.objc_send(^NS.Object, cls, "alloc")
	if obj == nil {
		return nil
	}
	if len(value) == 0 {
		return intrinsics.objc_send(^NS.Object, obj, "init")
	}
	return intrinsics.objc_send(^NS.Object, obj, "initWithBytes:length:", raw_data(value), NS.UInteger(len(value)))
}

// Pure metadata decision. A nil `types` answer is trusted as absence only when
// `pasteboardItems` is non-nil and confirmed empty; anything else is a failure.
@(private)
classify_meta :: proc "contextless" (types_nil, has_type, items_nil: bool, item_count: u64) -> Meta {
	if types_nil {
		if !items_nil && item_count == 0 {
			return .Absent
		}
		return .Failed
	}
	return .Present if has_type else .Absent
}

// Queries only what the decision needs: items when types is nil, count when items exist.
@(private)
observe_meta :: proc(board, typ: ^NS.Object) -> Meta {
	types := intrinsics.objc_send(^NS.Object, board, "types")
	if types == nil {
		items := intrinsics.objc_send(^NS.Object, board, "pasteboardItems")
		count: u64
		if items != nil {
			count = u64(intrinsics.objc_send(NS.UInteger, items, "count"))
		}
		return classify_meta(true, false, items == nil, count)
	}
	return classify_meta(false, intrinsics.objc_send(bool, types, "containsObject:", typ), true, 0)
}

@(private)
read_from :: proc(board: ^NS.Object, allocator: runtime.Allocator) -> (data: []u8, present: bool, err: Error) {
	typ := make_type()
	if typ == nil {
		return nil, false, .Native
	}
	defer release(typ)

	if s := meta_step(observe_meta(board, typ)); s != .Go {
		return nil, false, step_error(s)
	}
	nsdata := intrinsics.objc_send(^NS.Object, board, "dataForType:", typ)
	if s := data_step(nsdata == nil); s != .Go {
		return nil, false, step_error(s)
	}
	// Keep the data alive across the allocation and copy.
	intrinsics.objc_send(^NS.Object, nsdata, "retain")
	defer release(nsdata)

	n := u64(intrinsics.objc_send(NS.UInteger, nsdata, "length"))
	#partial switch s := size_step(n); s {
	case .Empty:
		return nil, true, .None
	case .Go:
	case:
		return nil, false, step_error(s)
	}
	bytes := intrinsics.objc_send(rawptr, nsdata, "bytes")
	if s := bytes_step(bytes == nil); s != .Go {
		return nil, false, step_error(s)
	}
	if s := alloc_pre_step(allocator.procedure != nil); s != .Go {
		return nil, false, step_error(s)
	}
	count := int(n)
	buf, aerr := runtime.mem_alloc_bytes(count, align_of(u8), allocator)
	if s := alloc_post_step(aerr == nil, len(buf) == count, raw_data(buf) != nil); s != .Go {
		if raw_data(buf) != nil {
			runtime.mem_free_with_size(raw_data(buf), len(buf), allocator)
		}
		return nil, false, step_error(s)
	}
	intrinsics.mem_copy_non_overlapping(raw_data(buf), bytes, count)
	if s := copy_step(text_index.utf8_strict_valid(string(buf))); s != .Go {
		runtime.mem_free_with_size(raw_data(buf), len(buf), allocator)
		return nil, false, step_error(s)
	}
	return buf, true, .None
}
