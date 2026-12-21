#+test
package ime_multiline_test

import "base:runtime"
import "core:testing"
import ime "../../ime"
import text "../../text"

// The test runner's allocator tracks outstanding allocations and invalid frees.
Fail_Alloc :: struct {
 inner: runtime.Allocator,
 remaining: int,
}

fail_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
 f := (^Fail_Alloc)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if f.remaining == 0 {return nil, .Out_Of_Memory}
  if f.remaining > 0 {f.remaining -= 1}
 }
 return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
multiline_table_and_init_fail_each_allocation :: proc(t: ^testing.T) {
 f := Fail_Alloc{inner = context.allocator, remaining = -1}
 a := runtime.Allocator{procedure = fail_allocator_proc, data = &f}
 succeeded := false
 for n in 0..<32 {
  tab: text.Index_Table
  f.remaining = n
  err := text.index_table_init_multiline(&tab, "a\n😀b", a)
  f.remaining = -1
  if err == .None {
   testing.expect_value(t, text.table_byte_to_utf16(&tab, 6), 4)
   text.index_table_destroy(&tab)
   succeeded = true
   break
  }
  testing.expect_value(t, err, text.Error.Allocation)
  // Retry on the same output after each rejection.
  testing.expect_value(t, text.index_table_init_multiline(&tab, "a\n😀b", a), text.Error.None)
  text.index_table_destroy(&tab)
 }
 testing.expect(t, succeeded)
 succeeded = false
 for n in 0..<32 {
  s: ime.Session
  f.remaining = n
  err := ime.session_init_with_options(&s, "a\n😀b", 2, 2, {}, nil, {multiline = true}, a)
  f.remaining = -1
  if err == .None {
   succeeded = true
   testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
   break
  }
  testing.expect_value(t, err, ime.Error.Allocation)
  testing.expect_value(t, ime.session_init_with_options(&s, "a\n😀b", 2, 2, {}, nil, {multiline = true}, a), ime.Error.None)
  check_view(t, ime.session_read(&s), {text = "a\n😀b", sel_lo = 2, sel_hi = 2})
  testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 }
 testing.expect(t, succeeded)
}

Fault_Hooks :: struct { accepts, changes: int }
fault_accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
 (^Fault_Hooks)(user).accepts += 1
 return true
}
fault_changed :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) {
 (^Fault_Hooks)(user).changes += 1
}

@(test)
multiline_edits_fail_each_allocation :: proc(t: ^testing.T) {
 for op in 0..<5 {
  succeeded := false
  for n in 0..<32 {
   f := Fail_Alloc{inner = context.allocator, remaining = -1}
   a := runtime.Allocator{procedure = fail_allocator_proc, data = &f}
   s: ime.Session
   hooks: Fault_Hooks
   testing.expect_value(t, ime.session_init_with_options(&s, "a\nb", 2, 2, {changed = fault_changed}, &hooks, {multiline = true, accept = fault_accept}, a), ime.Error.None)
   preedit := op == 2 || op == 4
   if preedit {testing.expect_value(t, ime.mark_text(&s, "😀\n", ime.MISSING, ime.MISSING), ime.Error.None)}
   old := ime.View{text = "a\nb", sel_lo = 2, sel_hi = 2}
   if preedit {old = {text = "a\n😀\nb", sel_lo = 7, sel_hi = 7, has_mark = true, mark_lo = 2, mark_hi = 7}}
   hooks = {}
   f.remaining = n
   err: ime.Error
   switch op {
   case 0: err = ime.session_reset(&s, "z\n😀", 2, 2)
   case 1, 2: err = ime.insert_text(&s, "犬\n", ime.MISSING)
   case 3, 4: err = ime.mark_text(&s, "犬\n", ime.MISSING, ime.MISSING)
   }
   f.remaining = -1
   if err == .None {
    succeeded = true
    testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
    break
   }
   testing.expect_value(t, err, ime.Error.Allocation)
   testing.expect_value(t, hooks.accepts, 0)
   testing.expect_value(t, hooks.changes, 0)
   check_view(t, ime.session_read(&s), old)
   saved, has_saved := ime.session_saved(&s)
   testing.expect_value(t, has_saved, preedit)
   if has_saved {check_view(t, saved, {text = "a\nb", sel_lo = 2, sel_hi = 2})}
   switch op {
   case 0: err = ime.session_reset(&s, "z\n😀", 2, 2)
   case 1, 2: err = ime.insert_text(&s, "犬\n", ime.MISSING)
   case 3, 4: err = ime.mark_text(&s, "犬\n", ime.MISSING, ime.MISSING)
   }
   testing.expect_value(t, err, ime.Error.None)
   testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
  }
  testing.expect(t, succeeded)
 }
}

Host_Fault :: struct {
 allocator: runtime.Allocator,
}

host_fault_accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
 host := (^Host_Fault)(user)
 memory, err := host.allocator.procedure(host.allocator.data, .Alloc, 32, 8, nil, 0, #location())
 if err != nil {return false}
 host.allocator.procedure(host.allocator.data, .Free, 0, 8, raw_data(memory), len(memory), #location())
 return true
}

@(test)
multiline_host_allocation_rejection :: proc(t: ^testing.T) {
 f := Fail_Alloc{inner = context.allocator, remaining = -1}
 host := Host_Fault{allocator = {procedure = fail_allocator_proc, data = &f}}
 s: ime.Session
 testing.expect_value(t, ime.session_init_with_options(&s, "a\nb", 2, 2, {}, &host, {multiline = true, accept = host_fault_accept}), ime.Error.None)
 defer ime.session_destroy(&s)
 testing.expect_value(t, ime.mark_text(&s, "😀\n", ime.MISSING, ime.MISSING), ime.Error.None)
 old := ime.View{text = "a\n😀\nb", sel_lo = 7, sel_hi = 7, has_mark = true, mark_lo = 2, mark_hi = 7}
 f.remaining = 0
 testing.expect_value(t, ime.insert_text(&s, "犬\n", ime.MISSING), ime.Error.Rejected)
 f.remaining = -1
 check_view(t, ime.session_read(&s), old)
 saved, ok := ime.session_saved(&s)
 testing.expect(t, ok)
 if ok {check_view(t, saved, {text = "a\nb", sel_lo = 2, sel_hi = 2})}
 testing.expect_value(t, ime.insert_text(&s, "犬\n", ime.MISSING), ime.Error.None)
 check_view(t, ime.session_read(&s), {text = "a\n犬\nb", sel_lo = 6, sel_hi = 6})
}

Reenter_Alloc :: struct {
 inner: runtime.Allocator,
 session: ^ime.Session,
 armed: bool,
 result: ime.Error,
 fail: bool,
}
reenter_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
 r := (^Reenter_Alloc)(data)
 if r.armed && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
  r.armed = false
  r.result = ime.mark_text(r.session, "😀", ime.MISSING, ime.MISSING)
  if r.fail {return nil, .Out_Of_Memory}
 }
 return r.inner.procedure(r.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
reset_guards_allocator_reentry :: proc(t: ^testing.T) {
 for iteration in 0..<2 {
  fail := iteration == 1
  s: ime.Session
  r := Reenter_Alloc{inner = context.allocator, session = &s, fail = fail}
  a := runtime.Allocator{procedure = reenter_allocator_proc, data = &r}
  hooks: Fault_Hooks
  testing.expect_value(t, ime.session_init_with_options(&s, "abc", 1, 1, {changed = fault_changed}, &hooks, {multiline = true, accept = fault_accept}, a), ime.Error.None)
  r.armed = true
  err := ime.session_reset(&s, "z", 0, 0)
  testing.expect_value(t, r.result, ime.Error.Busy)
  testing.expect_value(t, hooks.accepts, 0)
  testing.expect_value(t, hooks.changes, 0)
  if fail {
   testing.expect_value(t, err, ime.Error.Allocation)
   check_view(t, ime.session_read(&s), {text = "abc", sel_lo = 1, sel_hi = 1})
  } else {
   testing.expect_value(t, err, ime.Error.None)
   check_view(t, ime.session_read(&s), {text = "z", sel_lo = 0, sel_hi = 0})
  }
  _, saved := ime.session_saved(&s)
  testing.expect(t, !saved)
  testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 }
}
