package main

// Timing and allocation evidence for layout.update. Built with -o:speed. Storage is preallocated
// and warmed; each batch times `iters` updates and reports the per-update time. Both the context
// allocator and the temporary allocator are replaced by counting allocators around the hot path
// (setup and printing excluded); success and failure must make zero allocation calls, and a
// deliberate allocation outside the measured region proves the counters work. Timings are
// reported as measured, with no universal latency claim.
//
// Output lines (parsed by check.py):
//   MACHINE os=... arch=...
//   BENCH name=... nodes=N iters=I batches=B median_ns=M p95_ns=P ns_per_node=X bytes_per_slot=S checksum=C
//   BUILD name=... nodes=N iters=I batches=B median_ns=M p95_ns=P ns_per_node=X bytes_per_slot=S total=T
//     (builder_reset + builder_append per node + builder_finish, timed separately from update)
//   ALLOC success_calls=<measured over update and builder batches> failure_calls=0 control_calls=1

import layout ".."
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:time"

Alloc_Count :: struct {
	calls: int,
}

counting_proc :: proc(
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

Workload :: struct {
	name:    string,
	nodes:   []layout.Node,
	vp:      layout.Viewport,
	scale:   int,
	primary: layout.Axis,
	iters:   int,
}

leaf :: proc(parent: int, w, h: f64) -> layout.Node {
	return layout.Node{kind = .Leaf, parent = parent, x = {intrinsic = w}, y = {intrinsic = h}}
}

wide :: proc(n: int) -> []layout.Node {
	ns := make([]layout.Node, n)
	ns[0] = layout.Node{kind = .Row, parent = -1}
	for i in 1 ..< n {
		ns[i] = leaf(0, f64(1 + i % 7), 4)
		ns[i].grow = i % 3
	}
	return ns
}

wrapping :: proc(n: int) -> []layout.Node {
	ns := make([]layout.Node, n)
	ns[0] = layout.Node{kind = .Row, parent = -1, wrap = true, gap = 2}
	for i in 1 ..< n {
		ns[i] = leaf(0, f64(8 + i % 5), f64(3 + i % 4))
		ns[i].grow = 1 + i % 3
	}
	return ns
}

wrapping_y :: proc(n: int) -> []layout.Node {
	ns := make([]layout.Node, n)
	ns[0] = layout.Node{kind = .Column, parent = -1, wrap = true, gap = 2}
	for i in 1 ..< n {
		ns[i] = leaf(0, f64(3 + i % 4), f64(8 + i % 5))
		ns[i].grow = 1 + i % 3
	}
	return ns
}

capped :: proc(n: int) -> []layout.Node {
	ns := make([]layout.Node, n)
	ns[0] = layout.Node{kind = .Row, parent = -1}
	for i in 1 ..< n {
		ns[i] = leaf(0, f64(i % 4), 2)
		ns[i].grow = 1 + i % 5
		if i % 2 == 0 {
			ns[i].x.has_max = true
			ns[i].x.max = f64(i % 4 + 1 + i % 13)
		}
	}
	return ns
}

deep :: proc(n: int) -> []layout.Node {
	ns := make([]layout.Node, n)
	ns[0] = layout.Node{kind = .Column, parent = -1}
	for i in 1 ..< n - 1 {
		ns[i] = layout.Node{kind = .Row if i % 2 == 1 else .Column, parent = i - 1, insets = {1, 1, 1, 1}}
	}
	ns[n - 1] = leaf(n - 2, 5, 5)
	return ns
}

EM_WIDTHS := [16]f64{56, 56, 56, 56, 56, 56, 74, 74, 74, 68, 68, 68, 68, 54, 54, 54}

emaki :: proc() -> []layout.Node {
	ns := make([]layout.Node, 21)
	ns[0] = layout.Node{kind = .Column, parent = -1, align = .Stretch}
	ns[1] = layout.Node{kind = .Column, parent = 0, insets = {8, 8, 8, 8}, gap = 6, align = .Stretch}
	ns[2] = layout.Node{kind = .Row, parent = 1, wrap = true, gap = 6}
	for i in 0 ..< 16 {
		ns[3 + i] = leaf(2, EM_WIDTHS[i], 30)
	}
	ns[19] = leaf(1, 0, 24)
	ns[20] = layout.Node{kind = .Leaf, parent = 0, grow = 1}
	return ns
}

// Twelve nodes, as layout/scene/clients.odin: toolbar, entry, spacers, controls, body and the
// reserved preview leaf (44 high below width 480, else 112).
bukko :: proc(preview_h: f64) -> []layout.Node {
	ns := make([]layout.Node, 12)
	ns[0] = layout.Node{kind = .Column, parent = -1, align = .Stretch}
	ns[1] = layout.Node {
		kind = .Row,
		parent = 0,
		insets = {8, 0, 8, 0},
		align = .Center,
		y = {mode = .Explicit, explicit_size = 44},
	}
	ns[2] = layout.Node{kind = .Leaf, parent = 1, grow = 1, y = {mode = .Explicit, explicit_size = 28}}
	fixed := [?]f64{4, 28, 8, 64, 64, 8, 150}
	for w, i in fixed {
		ns[3 + i] = layout.Node {
			kind = .Leaf,
			parent = 1,
			x = {mode = .Explicit, explicit_size = w},
			y = {mode = .Explicit, explicit_size = 28},
		}
	}
	ns[10] = layout.Node{kind = .Leaf, parent = 0, grow = 1}
	ns[11] = layout.Node{kind = .Leaf, parent = 0, y = {mode = .Explicit, explicit_size = preview_h}}
	return ns
}

checksum :: proc(res: []layout.Result) -> u64 {
	h := u64(1469598103934665603)
	for r in res {
		h = (h ~ u64(r.logical.left)) * 1099511628211
		h = (h ~ u64(r.logical.top)) * 1099511628211
		h = (h ~ u64(r.logical.width)) * 1099511628211
		h = (h ~ u64(r.logical.height)) * 1099511628211
		h = (h ~ u64(r.line)) * 1099511628211
	}
	return h
}

// Times builder reuse: reset, append every node, finish. The backing is allocated once outside
// the counted region; success must make zero allocation calls, accumulated in `success`.
measure_build :: proc(w: Workload, counter: ^Alloc_Count, counting: mem.Allocator, success: ^int) {
	n := len(w.nodes)
	backing := make([]layout.Node, n)
	defer delete(backing)
	b := layout.builder_make(backing)
	fill :: proc(b: ^layout.Builder, src: []layout.Node) -> (used: int, ok: bool) {
		layout.builder_reset(b)
		for nd in src {
			if _, d := layout.builder_append(b, nd); d.code != .None {
				return 0, false
			}
		}
		return len(layout.builder_finish(b^)), true
	}
	for _ in 0 ..< 5 {
		if _, ok := fill(&b, w.nodes); !ok {
			fmt.eprintfln("BUILD %s failed", w.name)
			return
		}
	}
	batches := 31
	samples := make([dynamic]i64, 0, batches)
	defer delete(samples)
	before := counter.calls
	saved, saved_temp := context.allocator, context.temp_allocator
	context.allocator = counting
	context.temp_allocator = counting
	total := 0
	for _ in 0 ..< batches {
		start := time.tick_now()
		for _ in 0 ..< w.iters {
			used, _ := fill(&b, w.nodes)
			total += used
		}
		elapsed := time.duration_nanoseconds(time.tick_diff(start, time.tick_now()))
		append(&samples, elapsed / i64(w.iters))
	}
	context.allocator = saved
	context.temp_allocator = saved_temp
	success^ += counter.calls - before
	if counter.calls != before {
		fmt.eprintfln("BUILD %s: %d allocation calls in the hot path", w.name, counter.calls - before)
	}
	slice.sort(samples[:])
	median := samples[len(samples) / 2]
	p95 := samples[(len(samples) * 95) / 100]
	fmt.printfln(
		"BUILD name=%s nodes=%d iters=%d batches=%d median_ns=%d p95_ns=%d ns_per_node=%.2f bytes_per_slot=%d total=%d",
		w.name,
		n,
		w.iters,
		batches,
		median,
		p95,
		f64(median) / f64(n),
		size_of(layout.Node),
		total,
	)
}

measure :: proc(w: Workload, counter: ^Alloc_Count, counting: mem.Allocator, success: ^int) {
	n := len(w.nodes)
	work := make([]layout.Work, n)
	backing := make([]layout.Result, n)
	defer delete(work)
	defer delete(backing)
	pub := layout.publication_make(backing)
	req := layout.Request {
		nodes    = w.nodes,
		viewport = w.vp,
		scale    = w.scale,
		primary  = w.primary,
	}
	for _ in 0 ..< 5 {
		if d := layout.update(req, work, &pub); d.code != .None {
			fmt.eprintfln("BENCH %s failed: %v", w.name, d)
			return
		}
	}
	batches := 31
	samples := make([dynamic]i64, 0, batches)
	defer delete(samples)
	before := counter.calls
	saved, saved_temp := context.allocator, context.temp_allocator
	context.allocator = counting
	context.temp_allocator = counting
	for _ in 0 ..< batches {
		start := time.tick_now()
		for _ in 0 ..< w.iters {
			_ = layout.update(req, work, &pub)
		}
		elapsed := time.duration_nanoseconds(time.tick_diff(start, time.tick_now()))
		append(&samples, elapsed / i64(w.iters)) // counted allocator is never asked: capacity reserved
	}
	context.allocator = saved
	context.temp_allocator = saved_temp
	success^ += counter.calls - before
	if counter.calls != before {
		fmt.eprintfln("BENCH %s: %d allocation calls in the hot path", w.name, counter.calls - before)
	}
	slice.sort(samples[:])
	median := samples[len(samples) / 2]
	p95 := samples[(len(samples) * 95) / 100]
	fmt.printfln(
		"BENCH name=%s nodes=%d iters=%d batches=%d median_ns=%d p95_ns=%d ns_per_node=%.2f bytes_per_slot=%d checksum=%d",
		w.name,
		n,
		w.iters,
		batches,
		median,
		p95,
		f64(median) / f64(n),
		size_of(layout.Node) + size_of(layout.Work) + size_of(layout.Result),
		checksum(layout.view(pub)),
	)
}

main :: proc() {
	fmt.printfln("MACHINE os=%v arch=%v", ODIN_OS, ODIN_ARCH)
	counter: Alloc_Count
	counting := mem.Allocator {
		procedure = counting_proc,
		data      = &counter,
	}
	workloads: [dynamic]Workload
	defer delete(workloads)
	defer for w in workloads {
		delete(w.nodes)
	}
	append(&workloads, Workload{"emaki-1100x720", emaki(), {0, 0, 1100, 720}, 2, .X, 20000})
	append(&workloads, Workload{"emaki-360x240", emaki(), {0, 0, 360, 240}, 2, .X, 20000})
	append(&workloads, Workload{"bukko-800x600", bukko(112), {0, 0, 800, 600}, 2, .X, 20000})
	append(&workloads, Workload{"bukko-300x200", bukko(44), {0, 0, 300, 200}, 1, .X, 20000})
	sizes := [?]int{100, 1000, 10000, 65535}
	for n in sizes {
		iters := max(2, 400000 / n)
		append(&workloads, Workload{fmt.aprintf("wide-%d", n), wide(n), {0, 0, f64(n) * 6, 50}, 2, .X, iters})
		append(&workloads, Workload{fmt.aprintf("wrap-%d", n), wrapping(n), {0, 0, 400, 50}, 2, .X, iters})
		append(&workloads, Workload{fmt.aprintf("capped-%d", n), capped(n), {0, 0, f64(n) * 5, 50}, 1, .X, iters})
		append(&workloads, Workload{fmt.aprintf("deep-%d", n), deep(n), {0, 0, 100, 100}, 2, .X, iters})
		append(&workloads, Workload{fmt.aprintf("wrap-y-%d", n), wrapping_y(n), {0, 0, 50, 400}, 1, .Y, iters})
	}
	success_calls := 0
	for w in workloads {
		measure(w, &counter, counting, &success_calls)
		measure_build(w, &counter, counting, &success_calls)
	}
	// Failure path and the control, outside the timed region.
	nodes := emaki()
	defer delete(nodes)
	work := make([]layout.Work, len(nodes))
	backing := make([]layout.Result, len(nodes))
	defer delete(work)
	defer delete(backing)
	pub := layout.publication_make(backing)
	bad := layout.Request {
		nodes    = nodes,
		viewport = {0, 0, 8388608.5, 100},
		scale    = 2,
	}
	counter.calls = 0
	{
		saved, saved_temp := context.allocator, context.temp_allocator
		context.allocator = counting
		context.temp_allocator = counting
		for _ in 0 ..< 1000 {
			_ = layout.update(bad, work, &pub)
		}
		context.allocator = saved
		context.temp_allocator = saved_temp
	}
	failure_calls := counter.calls
	counter.calls = 0
	{
		saved, saved_temp := context.allocator, context.temp_allocator
		context.allocator = counting
		context.temp_allocator = counting
		s, err := make([]int, 4) // deliberate allocation: must be counted
		_ = s
		_ = err
		context.allocator = saved
		context.temp_allocator = saved_temp
	}
	control_calls := counter.calls
	fmt.printfln(
		"ALLOC success_calls=%d failure_calls=%d control_calls=%d",
		success_calls,
		failure_calls,
		control_calls,
	)
}
