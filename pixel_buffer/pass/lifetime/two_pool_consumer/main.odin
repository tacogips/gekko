// External production-decisions consumer for the two-pool directed witness.
package main

import "core:fmt"
import "core:os"
import dec "../../../decisions"

states: [2]dec.State
totals: [2]dec.Effects
epoch: u64
count: int

step :: proc(i: int, a: dec.Step, expected: dec.Status) -> dec.Result {
	if a.op == .Init && states[i].active_owner == 0 {states[i].last_epoch = epoch}
	r := dec.apply(&states[i], a)
	epoch += r.fx.epoch
	dec.effects_add(&totals[i], r.fx)
	count += 1
	if r.status != expected {
		fmt.eprintfln("step %d: expected %v got %v", count, expected, r.status)
		os.exit(1)
	}
	for j in 0 ..< 2 {
		if !dec.ledger_balanced(&states[j], totals[j]) {
			fmt.eprintfln("step %d: pool %d unbalanced", count, j)
			os.exit(1)
		}
	}
	return r
}

main :: proc() {
	step(0, {op = .Init, capacity_arg = 1, renderer_ready = true}, .Ok)
	step(1, {op = .Init, capacity_arg = 2, renderer_ready = true}, .Ok)
	a := step(0, {op = .Acquire, layout_path = .Direct}, .Ok).ticket
	b := step(1, {op = .Acquire, layout_path = .Copy}, .Ok).ticket
	if a != (dec.Ticket{1, 1, 0}) || b != (dec.Ticket{2, 1, 0}) {os.exit(1)}
	step(0, {op = .Draw, ticket = a}, .Ok)
	before := states
	if step(1, {op = .Draw, ticket = a}, .Owner).fx != (dec.Effects{}) || states != before {os.exit(1)}
	if step(0, {op = .Poll, ticket = b, cmd = .Completed}, .Owner).fx != (dec.Effects{}) || states != before {os.exit(1)}
	if step(1, {op = .Cancel, ticket = a}, .Owner).fx != (dec.Effects{}) || states != before {os.exit(1)}
	step(1, {op = .Draw, ticket = b}, .Ok)
	step(1, {op = .Poll, ticket = b, cmd = .Completed}, .Ok)
	step(0, {op = .Poll, ticket = a, cmd = .Error}, .GPU_Error)
	step(0, {op = .Destroy}, .Ok)
	step(1, {op = .Destroy}, .Ok)
	step(0, {op = .Init, capacity_arg = 1, renderer_ready = true}, .Ok)
	c := step(0, {op = .Acquire, layout_path = .Direct}, .Ok).ticket
	if c != (dec.Ticket{3, 1, 0}) {os.exit(1)}
	step(0, {op = .Draw, ticket = a}, .Owner)
	step(0, {op = .Cancel, ticket = c}, .Ok)
	step(0, {op = .Destroy}, .Ok)
	fmt.printfln("two-pool directed production witness: %d transitions", count)
}
