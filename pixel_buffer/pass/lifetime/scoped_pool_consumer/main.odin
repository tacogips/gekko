// External consumer of the same directed scope/pool composition witness.
package main

import "core:fmt"
import "core:os"
import d "../../../decisions"

pool: d.State
scope: d.Pass_State
total: d.Effects
checks: int

require :: proc(ok: bool, message: string) {
 checks += 1
 if !ok {fmt.eprintfln("check %d: %s", checks, message); os.exit(1)}
}
step :: proc(input: d.Step) -> d.Result {
 r := d.apply(&pool, input)
 d.effects_add(&total, r.fx)
 require(d.ledger_balanced(&pool, total), "pool ledger")
 return r
}
draw :: proc(ticket: d.Ticket, admission: d.Pass_Admission, visible: bool) -> d.Status {
 st := d.pass_child_enter(&scope, admission, .Drawing)
 if st != .Ok {return st}
 rect := d.Pixel_Rect{0, 0, 4, 4}
 parent := d.Pixel_Box{0, 0, 4, 4} if visible else d.Pixel_Box{4, 4, 4, 4}
 request := d.prepare_scoped_region(&pool, ticket, .None, 4, 4, rect, rect, 0, parent)
 result, encoded := d.finish_region(&pool, request, .None)
 require(encoded == (visible && result.status == .Ok), "visible draw issuance")
 d.effects_add(&total, result.fx)
 require(d.ledger_balanced(&pool, total), "draw ledger")
 return d.pass_child_exit(&scope, u8(result.status))
}
main :: proc() {
 good := d.Pass_Admission{true, true, true, true, true, true}
 copied := good
 copied.cell_matches = false
 require(step({op = .Init, capacity_arg = 2, renderer_ready = true}).status == .Ok, "init")
 a := step({op = .Acquire, layout_path = .Direct}).ticket
 b := step({op = .Acquire, layout_path = .Copy}).ticket
 require(draw(a, good, true) == .Closed && total.cmd_acq == 0, "closed admission")
 require(d.pass_reserve(&scope) == .Ok && d.pass_open_result(&scope, true, .Ok) == .Ok, "open")
 require(draw(a, copied, true) == .Owner && total.cmd_acq == 0, "copied admission")
 require(draw(a, good, false) == .Ok && total.cmd_acq == 0, "empty draw")
 require(draw(a, good, true) == .Ok && total.cmd_acq == 1, "direct draw")
 require(d.pass_child_enter(&scope, good, .Painting) == .Ok, "paint")
 require(draw(b, good, true) == .Busy && total.cmd_acq == 1, "nested draw")
 require(d.pass_child_exit(&scope, 0) == .Ok, "paint exit")
 require(draw(b, good, true) == .Ok && total.cmd_acq == 2, "copy draw")
 require(d.pass_body_exit(&scope, true, true, 0) == .Ok, "leave")
 require(d.pass_take_end(&scope) && d.pass_finish_close(&scope) == .Ok, "end")
 require(draw(b, good, true) == .Closed && total.cmd_acq == 2, "closed reuse")
 require(step({op = .Poll, ticket = b, cmd = .Completed}).status == .Ok, "retire copy")
 require(step({op = .Poll, ticket = a, cmd = .Completed}).status == .Ok, "retire direct")
 require(step({op = .Destroy}).status == .Ok && total.cmd_acq == total.cmd_rel, "destroy")
 // A bad ticket must fail even when the parent clip is empty. Its failure
 // latches in the pass, without binding the sibling or releasing the first.
 require(step({op = .Init, capacity_arg = 2, renderer_ready = true}).status == .Ok, "reinit")
 a = step({op = .Acquire, layout_path = .Direct}).ticket
 b = step({op = .Acquire, layout_path = .Copy}).ticket
 require(d.pass_reserve(&scope) == .Ok && d.pass_open_result(&scope, true, .Ok) == .Ok, "reopen")
 before := total.cmd_acq
 require(draw(a, good, true) == .Ok && total.cmd_acq == before+1, "first sibling bound")
 stale := b
 stale.generation = 0
 require(draw(stale, good, false) == .Stale && scope.first_error == .Stale, "empty stale ticket")
 require(draw(b, good, true) == .Stale && total.cmd_acq == before+1, "latched failure preserves sibling")
 require(pool.slots[b.slot].phase == .Ready, "unbound sibling remains ready")
 require(d.pass_body_exit(&scope, true, true, 0) == .Stale, "latched exit")
 require(d.pass_take_end(&scope) && d.pass_finish_close(&scope) == .Stale, "latched close")
 require(step({op = .Cancel, ticket = b}).status == .Ok, "cancel ready sibling")
 require(step({op = .Poll, ticket = a, cmd = .Completed}).status == .Ok, "retire bound sibling")
 require(step({op = .Destroy}).status == .Ok && total.cmd_acq == total.cmd_rel, "second destroy")
 // Retirement and rollback while an encoder scope remains open.
 require(step({op = .Init, capacity_arg = 2, renderer_ready = true, init_fail_at = 3}).status == .Mapping, "failed init")
 require(step({op = .Init, capacity_arg = 2, renderer_ready = true}).status == .Ok, "init after rollback")
 require(step({op = .Acquire, layout_path = .Direct, acquire_fail = .Mapping, partial_image = true}).status == .Mapping, "partial import rollback")
 a = step({op = .Acquire, layout_path = .Direct}).ticket
 b = step({op = .Acquire, layout_path = .Copy}).ticket
 require(d.pass_reserve(&scope) == .Ok && d.pass_open_result(&scope, true, .Ok) == .Ok, "open for retirement")
 before = total.cmd_rel
 require(draw(a, good, true) == .Ok && draw(b, good, true) == .Ok, "bind siblings")
 require(step({op = .Poll, ticket = a, cmd = .Submitted}).status == .Pending, "observe submission")
 require(step({op = .Cancel, ticket = a}).status == .Phase, "refuse submitted cancellation")
 require(step({op = .Destroy}).status == .Busy, "busy teardown")
 require(step({op = .Poll, ticket = b, cmd = .Error}).status == .GPU_Error && total.cmd_rel == before+1, "error retirement")
 require(step({op = .Poll, ticket = a, cmd = .Completed}).status == .Ok && total.cmd_rel == before+2, "reverse retirement")
 require(d.pass_body_exit(&scope, true, true, 0) == .Ok, "leave retirement scope")
 require(d.pass_take_end(&scope) && d.pass_finish_close(&scope) == .Ok, "close retirement scope")
 require(step({op = .Destroy}).status == .Ok && total.cmd_acq == total.cmd_rel, "retirement destroy")
 fmt.printfln("scoped pool production witness: %d checks", checks)
}
