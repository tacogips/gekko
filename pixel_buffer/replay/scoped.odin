package main

import "core:fmt"
import "core:mem"
import q "../../vendor/raven/quint-odin"
import dec "../decisions"

Scoped_Action :: struct {
 kind, op: string,
 pool: Action,
 who, raw: u8,
 visible, encoding_fail: bool,
 ticket: dec.Ticket,
}
Scoped_Snapshot :: struct {
 pool: dec.State,
 pass: dec.Pass_State,
 totals: dec.Effects,
 opened, ended, issued: u64,
 command: dec.Cmd_Obs,
 status: dec.Status,
}
Scoped_Sut :: struct { using value: Scoped_Snapshot, started: bool }
scoped_steps, scoped_traces: int

scoped_action :: proc(row: q.Record, allocator: mem.Allocator) -> (a: Scoped_Action, err: q.Decode_Error) {
 if e := q.require_exact_fields(row, {"request", "pool", "pass", "totals", "status", "issued", "command"}); e != nil {return {}, e}
 r := get_record(row, "request", {"kind", "poolInput", "scopeInput", "who", "visible", "slot", "owner", "gen", "encodingFail"}) or_return
 a.kind = q.expect_string(q.require_field(r, "kind") or_return) or_return
 a.pool = decode_input(r, "poolInput") or_return
 c := get_record(r, "scopeInput", {"op", "who", "raw"}) or_return
 a.op = q.expect_string(q.require_field(c, "op") or_return) or_return
 a.who = get_int(c, "who", u8) or_return
 a.raw = get_int(c, "raw", u8) or_return
 if a.kind == "draw" {a.who = get_int(r, "who", u8) or_return}
 a.visible = get_bool(r, "visible") or_return
 a.encoding_fail = get_bool(r, "encodingFail") or_return
 a.ticket.slot = get_int(r, "slot", u32) or_return
 a.ticket.owner = get_int(r, "owner", u64) or_return
 a.ticket.generation = get_int(r, "gen", u64) or_return
 if a.who > 7 || a.ticket.slot > 1 {return {}, fault("invalid scoped request")}
 switch a.kind {
 case "init", "pool", "sharedPool", "command", "scope", "draw":
 case: return {}, fault("unknown scoped request")
 }
 return a, nil
}
scoped_expected :: proc(row: q.Record, allocator: mem.Allocator) -> (e: Scoped_Snapshot, err: q.Decode_Error) {
 p := get_record(row, "pool", {"last", "owner", "cap", "sl"}) or_return
 e.pool = decode_state(p) or_return
 e.totals = decode_effects(row, "totals") or_return
 c := get_record(row, "pass", {"ph", "serial", "active", "error", "opened", "ended"}) or_return
 ph := get_int(c, "ph", u8) or_return
 st := get_int(c, "error", u8) or_return
 status := get_int(row, "status", u8) or_return
 if ph > 5 || st > 22 || status > 22 {return {}, fault("invalid scope state")}
 e.pass.phase = dec.Pass_Phase(ph)
 e.pass.first_error = dec.Status(st)
 e.pass.last_serial = get_int(c, "serial", u64) or_return
 e.pass.active_serial = get_int(c, "active", u64) or_return
 e.opened = get_int(c, "opened", u64) or_return
 e.ended = get_int(c, "ended", u64) or_return
 if e.ended > e.opened {return {}, fault("invalid encoder ledger")}
 e.pass.end_owed = e.opened > e.ended
 e.issued = get_int(row, "issued", u64) or_return
 command := get_int(row, "command", u8) or_return
 if command > 3 {return {}, fault("invalid command disposition")}
 e.command = dec.Cmd_Obs(command)
 e.status = dec.Status(status)
 return e, nil
}
scoped_init :: proc(s: ^Scoped_Sut, a: Scoped_Action) -> bool {
 if a.kind != "init" || !a.pool.start || a.pool.scenario != 0 {return false}
 s^ = {started = true}
 scoped_traces += 1
 return true
}
scoped_admission :: proc(who: u8) -> dec.Pass_Admission {
 return {main_thread = who != 1, cell_matches = who != 2, id_matches = who != 3,
  cell_intact = who != 4, renderer_matches = who != 5 && who != 6, renderer_intact = who != 7}
}
scoped_step :: proc(s: ^Scoped_Sut, a: Scoped_Action) -> bool {
 if !s.started {return false}
 p := &s.pass
 switch a.kind {
 case "command":
  next := a.pool.step.cmd
  if (s.command == .Not_Enqueued && next == .Submitted) ||
     (s.command == .Submitted && (next == .Completed || next == .Error)) {
   s.command = next
   s.status = .Ok
  } else {s.status = .Phase}
 case "pool", "sharedPool":
  if a.pool.start {return false}
  step := a.pool.step
  if a.kind == "sharedPool" {step.cmd = s.command}
  r := dec.apply(&s.pool, step)
  s.status = r.status
  dec.effects_add(&s.totals, r.fx)
 case "scope":
  switch a.op {
  case "reserve": s.status = dec.pass_reserve(p)
  case "open":
   if p.phase == .Opening && a.who == 1 {s.opened += 1}
   s.status = dec.pass_open_result(p, a.who == 1, dec.Status(a.raw))
  case "draw", "paint":
   kind: dec.Pass_Phase = .Drawing if a.op == "draw" else .Painting
   s.status = dec.pass_child_enter(p, scoped_admission(a.who), kind)
  case "return": s.status = dec.pass_child_exit(p, a.raw)
  case "leave": s.status = dec.pass_body_exit(p, a.who & 1 == 0, a.who & 2 == 0, a.raw)
  case "end":
   s.status = .Ok
   if dec.pass_take_end(p) {s.ended += 1}
  case "finish": s.status = dec.pass_finish_close(p)
  case: return false
  }
 case "draw":
  s.status = dec.pass_child_enter(p, scoped_admission(a.who), .Drawing)
  if s.status == .Ok {
   rect := dec.Pixel_Rect{0, 0, 4, 4}
   parent := dec.Pixel_Box{0, 0, 4, 4} if a.visible else dec.Pixel_Box{4, 4, 4, 4}
   request := dec.prepare_scoped_region(&s.pool, a.ticket, .None, 4, 4, rect, rect, 0, parent)
   failure: dec.Draw_Fail = .Encoding if a.encoding_fail else .None
   result, encoded := dec.finish_region(&s.pool, request, failure)
   if encoded {s.issued += 1}
   dec.effects_add(&s.totals, result.fx)
   s.status = dec.pass_child_exit(p, u8(result.status))
  }
 case: return false
 }
 scoped_steps += 1
 return dec.ledger_balanced(&s.pool, s.totals)
}
scoped_compare :: proc(s: ^Scoped_Sut, e: Scoped_Snapshot, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := true
 cmp(diffs, &ok, "pool", e.pool, s.pool)
 cmp(diffs, &ok, "pass", e.pass, s.pass)
 compare_effects(diffs, &ok, "totals", e.totals, s.totals)
 cmp(diffs, &ok, "opened", e.opened, s.opened)
 cmp(diffs, &ok, "ended", e.ended, s.ended)
 cmp(diffs, &ok, "issued", e.issued, s.issued)
 cmp(diffs, &ok, "status", e.status, s.status)
 cmp(diffs, &ok, "command", e.command, s.command)
 return ok
}
scoped_name :: proc(a: Scoped_Action) -> string {return a.kind}
run_scoped :: proc() -> int {
 d := q.Driver(Scoped_Sut, Scoped_Snapshot, Scoped_Action){name = "scoped-pool", decode_action = scoped_action,
  decode_expected = scoped_expected, apply_init = scoped_init, apply_step = scoped_step,
  compare = scoped_compare, action_name = scoped_name}
 code := q.run_cli(d)
 if code == 0 {
  fmt.printfln("COVERAGE traces=%d steps=%d", scoped_traces, scoped_steps)
  if scoped_traces == 0 || scoped_steps == 0 {return 1}
 }
 return code
}
