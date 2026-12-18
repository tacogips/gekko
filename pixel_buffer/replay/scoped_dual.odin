package main

import "core:fmt"
import "core:mem"
import q "../../vendor/raven/quint-odin"
import dec "../decisions"

Scoped_Dual_Action :: struct {
 kind, op: string,
 pool: Action,
 index: int,
 who, raw: u8,
 visible, encoding_fail: bool,
 ticket: dec.Ticket,
}
Scoped_Dual_Snapshot :: struct {
 pools: [2]dec.State,
 epoch: u64,
 pass: dec.Pass_State,
 totals: [2]dec.Effects,
 opened, ended, issued: u64,
 command: u8,
 occupancy: [2]int,
 status: dec.Status,
}
Scoped_Dual_Sut :: struct { using value: Scoped_Dual_Snapshot, started: bool }
scoped_dual_steps, scoped_dual_traces: int

scoped_dual_action :: proc(row: q.Record, allocator: mem.Allocator) -> (a: Scoped_Dual_Action, err: q.Decode_Error) {
 if e := q.require_exact_fields(row, {"request", "pools", "epoch", "pass", "totals", "status", "issued", "command", "occupancy"}); e != nil {return {}, e}
 r := get_record(row, "request", {"kind", "pool", "input", "scopeInput", "visible", "who", "encodingFail"}) or_return
 a.kind = q.expect_string(q.require_field(r, "kind") or_return) or_return
 a.index = get_int(r, "pool", int) or_return
 if a.index < 0 || a.index > 1 {return {}, fault("invalid pool")}
 a.pool = decode_input(r, "input") or_return
 c := get_record(r, "scopeInput", {"op", "who", "raw"}) or_return
 a.op = q.expect_string(q.require_field(c, "op") or_return) or_return
 a.who = get_int(c, "who", u8) or_return
 a.raw = get_int(c, "raw", u8) or_return
 a.visible = get_bool(r, "visible") or_return
 if a.kind == "draw" {a.who = get_int(r, "who", u8) or_return}
 a.encoding_fail = get_bool(r, "encodingFail") or_return
 a.ticket = a.pool.step.ticket
 switch a.kind {
 case "init", "pool", "command", "scope", "draw":
 case: return {}, fault("unknown scoped request")
 }
 return a, nil
}
scoped_dual_expected :: proc(row: q.Record, allocator: mem.Allocator) -> (e: Scoped_Dual_Snapshot, err: q.Decode_Error) {
 occupancy := q.expect_list(q.require_field(row, "occupancy") or_return) or_return
 if len(occupancy) != 2 {return {}, fault("expected two occupancy values")}
 for i in 0 ..< 2 {e.occupancy[i] = q.expect_int(occupancy[i], int) or_return}
 e.epoch = get_int(row, "epoch", u64) or_return
 pools := q.expect_list(q.require_field(row, "pools") or_return) or_return
 totals := q.expect_list(q.require_field(row, "totals") or_return) or_return
 if len(pools) != 2 || len(totals) != 2 {return {}, fault("expected two ledgers")}
 for i in 0 ..< 2 {
  p := q.expect_record(pools[i]) or_return
  if problem := q.require_exact_fields(p, {"last", "owner", "cap", "sl"}); problem != nil {return {}, problem}
  e.pools[i] = decode_state(p) or_return
  e.totals[i] = effects_value(totals[i]) or_return
 }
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
 if command > 4 {return {}, fault("invalid command disposition")}
 e.command = command
 e.status = dec.Status(status)
 return e, nil
}
scoped_dual_init :: proc(s: ^Scoped_Dual_Sut, a: Scoped_Dual_Action) -> bool {
 if a.kind != "init" || !a.pool.start || a.pool.scenario != 0 {return false}
 s^ = {started = true}
 scoped_dual_traces += 1
 return true
}
scoped_dual_admission :: proc(who: u8) -> dec.Pass_Admission {
 return {main_thread = who != 1, cell_matches = who != 2, id_matches = who != 3,
  cell_intact = who != 4, renderer_matches = who != 5 && who != 6, renderer_intact = who != 7}
}
scoped_dual_step :: proc(s: ^Scoped_Dual_Sut, a: Scoped_Dual_Action) -> bool {
 if !s.started {return false}
 p := &s.pass
 switch a.kind {
 case "command":
  next := u8(a.pool.step.cmd)
  retired := s.totals[0].cmd_acq == s.totals[0].cmd_rel && s.totals[1].cmd_acq == s.totals[1].cmd_rel
  if (next == 0 && s.command >= 2 && p.phase == .Idle && retired) ||
     (s.command == 0 && (next == 1 || next == 2 || next == 3 || next == 4)) ||
     (s.command == 1 && (next == 2 || next == 3)) {
   s.command = next
   s.status = .Ok
  } else {s.status = .Phase}
 case "pool":
  if a.pool.start {return false}
  step := a.pool.step
  // Model the public entry guard before calling the production ledger.
  if p.phase != .Idle {step.reentrant = true}
  if step.op == .Poll || step.op == .Cancel {step.cmd = dec.Cmd_Obs(s.command) if s.command != 4 else .Not_Enqueued}
  pool := &s.pools[a.index]
  old := pool.last_epoch
  opening := step.op == .Init && pool.active_owner == 0
  if opening {pool.last_epoch = s.epoch}
  // Reject traces that violate the host's definite-abandonment obligation.
  // Probe a value copy so an invalid trace cannot mutate the production ledger.
  probe := pool^
  candidate := dec.apply(&probe, step)
  if step.op == .Cancel && s.command == 0 && candidate.fx.cmd_rel != 0 {return false}
  r := dec.apply(pool, step)
  if opening && r.fx.epoch == 0 {pool.last_epoch = old}
  s.epoch += r.fx.epoch
  s.status = r.status
  dec.effects_add(&s.totals[a.index], r.fx)
 case "scope":
  switch a.op {
  case "reserve": s.status = dec.pass_reserve(p)
  case "open":
   if p.phase == .Opening && a.who == 1 {s.opened += 1}
   s.status = dec.pass_open_result(p, a.who == 1, dec.Status(a.raw))
  case "draw", "paint":
   kind: dec.Pass_Phase = .Drawing if a.op == "draw" else .Painting
   s.status = dec.pass_child_enter(p, scoped_dual_admission(a.who), kind)
  case "return": s.status = dec.pass_child_exit(p, a.raw)
  case "leave": s.status = dec.pass_body_exit(p, a.who & 1 == 0, a.who & 2 == 0, a.raw)
  case "end":
   s.status = .Ok
   if dec.pass_take_end(p) {s.ended += 1}
  case "finish": s.status = dec.pass_finish_close(p)
  case: return false
  }
 case "draw":
  s.status = dec.pass_child_enter(p, scoped_dual_admission(a.who), .Drawing)
  if s.status == .Ok {
   rect := dec.Pixel_Rect{0, 0, 4, 4}
   parent := dec.Pixel_Box{0, 0, 4, 4} if a.visible else dec.Pixel_Box{4, 4, 4, 4}
   preflight: dec.Draw_Fail = .Phase if s.command != 0 else .None
   request := dec.prepare_scoped_region(&s.pools[a.index], a.ticket, preflight, 4, 4, rect, rect, 0, parent)
   failure: dec.Draw_Fail = .Encoding if a.encoding_fail else .None
   result, encoded := dec.finish_region(&s.pools[a.index], request, failure)
   if encoded {s.issued += 1}
   dec.effects_add(&s.totals[a.index], result.fx)
   s.status = dec.pass_child_exit(p, u8(result.status))
  }
 case: return false
 }
 for i in 0 ..< 2 {
  s.occupancy[i] = 0
  for slot in s.pools[i].slots {
   if slot.phase != .Vacant && slot.path == .Copy {s.occupancy[i] += 1}
  }
 }
 scoped_dual_steps += 1
 return dec.ledger_balanced(&s.pools[0], s.totals[0]) && dec.ledger_balanced(&s.pools[1], s.totals[1])
}
scoped_dual_compare :: proc(s: ^Scoped_Dual_Sut, e: Scoped_Dual_Snapshot, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := true
 cmp(diffs, &ok, "pools", e.pools, s.pools)
 cmp(diffs, &ok, "epoch", e.epoch, s.epoch)
 cmp(diffs, &ok, "pass", e.pass, s.pass)
 for i in 0 ..< 2 {compare_effects(diffs, &ok, "totals0" if i == 0 else "totals1", e.totals[i], s.totals[i])}
 cmp(diffs, &ok, "opened", e.opened, s.opened)
 cmp(diffs, &ok, "ended", e.ended, s.ended)
 cmp(diffs, &ok, "issued", e.issued, s.issued)
 cmp(diffs, &ok, "occupancy", e.occupancy, s.occupancy)
 cmp(diffs, &ok, "status", e.status, s.status)
 cmp(diffs, &ok, "command", e.command, s.command)
 return ok
}
scoped_dual_name :: proc(a: Scoped_Dual_Action) -> string {return a.kind}
run_scoped_dual :: proc() -> int {
 d := q.Driver(Scoped_Dual_Sut, Scoped_Dual_Snapshot, Scoped_Dual_Action){name = "scoped-two-pool", decode_action = scoped_dual_action,
  decode_expected = scoped_dual_expected, apply_init = scoped_dual_init, apply_step = scoped_dual_step,
  compare = scoped_dual_compare, action_name = scoped_dual_name}
 code := q.run_cli(d)
 if code == 0 {
  fmt.printfln("COVERAGE traces=%d steps=%d", scoped_dual_traces, scoped_dual_steps)
  if scoped_dual_traces == 0 || scoped_dual_steps == 0 {return 1}
 }
 return code
}
