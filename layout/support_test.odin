#+test
package layout

// Allocation, concurrency and bounded-work evidence.

import "core:mem"
import "core:testing"
import "core:thread"

Alloc_Count :: struct {
	calls: int,
}

counting_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	c := (^Alloc_Count)(data)
	c.calls += 1
	return nil, .Out_Of_Memory
}

// A tree touching every algorithm: wrapping, growth with caps, alignment, nesting.
mixed_tree :: proc() -> [8]Node {
	ns := [8]Node {
		root_node(.Column),
		box_node(.Row, 0),
		leaf_node(1, 20, 5),
		leaf_node(1, 0, 6),
		leaf_node(1, 30, 7),
		box_node(.Column, 0),
		leaf_node(5, 4, 4),
		leaf_node(5, 6, 0),
	}
	ns[0].align = .Stretch
	ns[1].wrap = true
	ns[1].gap = 2
	ns[3].grow = 3
	ns[3].x.has_max = true
	ns[3].x.max = 9
	ns[4].grow = 1
	ns[5].grow = 1
	ns[5].align = .Center
	return ns
}

@(test)
update_never_allocates :: proc(tt: ^testing.T) {
	e := env_make(8)
	defer env_free(&e)
	nodes := mixed_tree()
	counter: Alloc_Count
	counting := mem.Allocator {
		procedure = counting_allocator_proc,
		data      = &counter,
	}
	// the control: an allocation under the same allocators is counted
	{
		saved, saved_temp := context.allocator, context.temp_allocator
		context.allocator = counting
		context.temp_allocator = counting
		s, err := make([]int, 4)
		_ = s
		_ = err
		context.allocator = saved
		context.temp_allocator = saved_temp
	}
	testing.expect_value(tt, counter.calls, 1)
	counter.calls = 0
	// success, then failures of several kinds, all under counting allocators
	good := nodes[:]
	bad := nodes
	bad[2].x.min = -1
	{
		saved, saved_temp := context.allocator, context.temp_allocator
		context.allocator = counting
		context.temp_allocator = counting
		d1 := run(&e, good, vp_of(50, 40))
		d2 := run(&e, bad[:], vp_of(50, 40))
		d3 := run(&e, good, vp_of(50, 40), 3)
		d4 := run(&e, good, vp_of(8388608.5, 40), 2)
		d5 := run(&e, good[:0], vp_of(50, 40))
		context.allocator = saved
		context.temp_allocator = saved_temp
		testing.expect_value(tt, d1.code, Code.None)
		testing.expect_value(tt, d2.code, Code.Negative_Extent)
		testing.expect_value(tt, d3.code, Code.Invalid_Scale)
		testing.expect_value(tt, d4.code, Code.Precision_Range)
		testing.expect_value(tt, d5.code, Code.Empty_Tree)
	}
	testing.expect_value(tt, counter.calls, 0)
}

Worker :: struct {
	nodes:  []Node,
	env:    Env,
	result: [8]Result,
	diag:   Diagnostic,
	scale:  int,
}

worker_proc :: proc(th: ^thread.Thread) {
	w := (^Worker)(th.data)
	for _ in 0 ..< 300 {
		w.diag = update(
			Request{nodes = w.nodes, viewport = vp_of(50, 40), scale = w.scale, primary = .X},
			w.env.work,
			&w.env.pub,
		)
		if w.diag.code != .None {
			return
		}
	}
	copy(w.result[:], view(w.env.pub))
}

@(test)
concurrent_independent_calls :: proc(tt: ^testing.T) {
	when LAYOUT_COUNTERS {
		counters = {}
	}
	nodes := mixed_tree()
	shared := nodes[:] // immutable input shared by every thread
	workers: [4]Worker
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		workers[i].nodes = shared
		workers[i].env = env_make(8)
		workers[i].scale = 1 + i % 2
		threads[i] = thread.create(worker_proc)
		threads[i].data = &workers[i]
		thread.start(threads[i])
	}
	for i in 0 ..< 4 {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	when LAYOUT_COUNTERS {
		testing.expectf(tt, counters.visits == 0, "worker updated caller counters: %d visits", counters.visits)
	}
	// reference on this thread
	for sc in 1 ..= 2 {
		ref := env_make(8)
		testing.expect_value(tt, run(&ref, shared, vp_of(50, 40), sc).code, Code.None)
		for i in 0 ..< 4 {
			if workers[i].scale != sc {
				continue
			}
			testing.expect_value(tt, workers[i].diag.code, Code.None)
			for k in 0 ..< 8 {
				testing.expect_value(tt, workers[i].result[k], view(ref.pub)[k])
			}
		}
		env_free(&ref)
	}
	for i in 0 ..< 4 {
		env_free(&workers[i].env)
	}
}

when LAYOUT_COUNTERS {
	// Work is bounded by counters, independent of timing noise: node visits are linear with a
	// small constant and a growing line probes at most 49 times plus one breakpoint probe.
	@(test)
	counters_bound_work :: proc(tt: ^testing.T) {
		for n in ([4]int{10, 100, 1000, 20000}) {
			nodes := make([]Node, n + 1)
			defer delete(nodes)
			nodes[0] = root_node(.Row)
			for i in 1 ..= n {
				nodes[i] = leaf_node(0, f64(i % 7), 1)
				nodes[i].grow = 1 + i % 5
				if i % 3 == 0 {
					nodes[i].x.has_max = true
					nodes[i].x.max = f64(i % 7) + f64(i % 11)
				}
			}
			e := env_make(n + 1)
			defer env_free(&e)
			counters = {}
			d := run(&e, nodes, vp_of(f64(n) * 10 + 100, 10))
			c := counters
			testing.expect_value(tt, d.code, Code.None)
			testing.expectf(tt, c.visits <= 40 * (n + 1), "n=%d visits=%d", n, c.visits)
			testing.expectf(tt, c.grow_lines == 1, "n=%d grow_lines=%d", n, c.grow_lines)
			testing.expectf(tt, c.probes <= 50 * c.grow_lines, "n=%d probes=%d", n, c.probes)
			testing.expectf(tt, c.probe_steps <= 50 * (n + 1), "n=%d probe_steps=%d", n, c.probe_steps)
		}
		// many wrapped lines: probes scale with growing lines, never with line length
		n := 3000
		nodes := make([]Node, n + 1)
		defer delete(nodes)
		nodes[0] = root_node(.Row)
		nodes[0].wrap = true
		for i in 1 ..= n {
			nodes[i] = leaf_node(0, 10, 1)
			nodes[i].grow = 1 + i % 3
		}
		e := env_make(n + 1)
		defer env_free(&e)
		counters = {}
		testing.expect_value(tt, run(&e, nodes, vp_of(105, 10)).code, Code.None)
		c := counters
		testing.expectf(tt, c.probes <= 50 * c.grow_lines, "probes=%d lines=%d", c.probes, c.grow_lines)
		testing.expectf(tt, c.probe_steps <= 50 * (n + 1), "probe_steps=%d", c.probe_steps)
		testing.expectf(tt, c.visits <= 40 * (n + 1), "visits=%d", c.visits)
	}
}
