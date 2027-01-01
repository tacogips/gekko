#+test
package window

// Replays the frozen geometry model's startup traces (startupTest, stoppedFrontTest,
// stoppedSampleTest, stoppedInitialResizeTest, and the startup prefixes of raceTest and
// failureTest) through production `window_go_live` on the fake backend. tests/geometry_startup/check.py exports the ITF traces, writes them as a
// flat row file and names it in GEKKO_GEOMETRY_TRACES. Without that variable the test
// replays GR_BUILTIN, so an ordinary run still observes real rows.
//
// Model phases 0..2 are the `front`, `sample` and initial `resize` callouts of one
// `window_go_live`; 3 is after it returns. Rows between two return rows run inside the
// callout that is on the stack, so a reentrant frame, request, invalidation or stop is a
// real nested call. Every row is checked against production state, never against the
// model's own values alone.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"

GR_COLS :: 18

// Column order shared with check.py.
GR_PHASE :: 0
GR_TOKEN :: 1
GR_DIRTY :: 2
GR_FAILED :: 3
GR_REV :: 4
GR_STALE :: 5
GR_LIVE :: 6
GR_GEN :: 7
GR_FRONTS :: 8
GR_SAMPLES :: 9
GR_RESIZES :: 10
GR_BORROWS :: 11
GR_ACQUISITIONS :: 12
GR_ABANDONS :: 13
GR_DRAWS :: 14
GR_ATTACHES :: 15
GR_SUBMITTED :: 16
GR_NEGATIVE :: 17

Gr_Row :: struct {
	op:  string,
	arg: int,
	v:   [GR_COLS]int,
}

Gr_Trace :: struct {
	name: string,
	rows: [dynamic]Gr_Row,
}

Gr :: struct {
	t:        ^testing.T,
	f:        ^Fake,
	name:     string,
	rows:     []Gr_Row,
	cur:      int,
	pending:  int,
	observed: int,
	failures: int,
	resizes:  int,
	draws:    int,
	trailing: bool,
	// The generation when the sample callout was entered: the model's token. Invalidations
	// during the callout move the current generation past it.
	sample_token: int,
}

gr_check :: proc(g: ^Gr, idx: int, what: string, got, want: int) {
	if got != want {
		g.failures += 1
		testing.expectf(g.t, false, "%s row %d (%s): %s production %d, model %d", g.name, idx, g.rows[idx].op, what, got, want)
	}
}

gr_observe :: proc(g: ^Gr, w: ^Window, idx: int, where_: int) {
	r := g.rows[idx]
	f := g.f
	gen := 1 + int(w.startup_invalidations)
	g.observed += 1
	gr_check(g, idx, "phase", where_, r.v[GR_PHASE])
	gr_check(g, idx, "startup guard", int(w.startup_frame_guard), int(where_ < 3))
	gr_check(g, idx, "token", g.sample_token if where_ == 1 else 0, r.v[GR_TOKEN])
	gr_check(g, idx, "gen", gen, r.v[GR_GEN])
	gr_check(g, idx, "dirty", int(w.dirty), r.v[GR_DIRTY])
	gr_check(g, idx, "failed", int(w.failure != .None), r.v[GR_FAILED])
	if r.v[GR_FAILED] == 1 {
		gr_check(g, idx, "failure is Metrics", int(w.failure == .Metrics), 1)
	}
	gr_check(g, idx, "rev", int(w.revision), r.v[GR_REV])
	gr_check(g, idx, "stale", int(w.metrics_stale), r.v[GR_STALE])
	gr_check(g, idx, "live", int(!w.stopped), r.v[GR_LIVE])
	gr_check(g, idx, "fronts", f.counts[.Front], r.v[GR_FRONTS])
	gr_check(g, idx, "samples", f.counts[.Sample], r.v[GR_SAMPLES])
	gr_check(g, idx, "resizes", g.resizes, r.v[GR_RESIZES])
	gr_check(g, idx, "borrows", f.borrows, r.v[GR_BORROWS])
	gr_check(g, idx, "acquisitions", f.counts[.Frame_Begin], r.v[GR_ACQUISITIONS])
	gr_check(g, idx, "abandons", f.counts[.Frame_Abandon], r.v[GR_ABANDONS])
	gr_check(g, idx, "draws", g.draws, r.v[GR_DRAWS])
	gr_check(g, idx, "attaches", f.counts[.Frame_Attach], r.v[GR_ATTACHES])
	gr_check(g, idx, "submitted", int(sync.atomic_load(&w.gpu.submitted)), r.v[GR_SUBMITTED])
	// No frame is ever committed before ready, so the model's discard counter stays 0.
	gr_check(g, idx, "commits (model negative)", f.counts[.Frame_Commit], r.v[GR_NEGATIVE])
}

// Runs the rows that belong to the callout on the stack, then returns from it.
gr_callout :: proc(g: ^Gr, w: ^Window, where_: int) {
	if where_ == 1 {
		g.sample_token = 1 + int(w.startup_invalidations)
	}
	if g.pending >= 0 {
		gr_observe(g, w, g.pending, where_)
		g.pending = -1
	}
	for g.cur < len(g.rows) {
		r := g.rows[g.cur]
		switch r.op {
		case "front", "sample", "resize_return":
			want := 0
			if r.op == "sample" {
				want = 1
			} else if r.op == "resize_return" {
				want = 2
			}
			if want != where_ {
				g.failures += 1
				testing.expectf(g.t, false, "%s row %d: %s cannot return from callout %d", g.name, g.cur, r.op, where_)
				return
			}
			if r.op == "sample" {
				g.f.fail_sample = r.arg == 0
				if r.arg == 2 {
					g.f.metrics = Metrics{width = 640, height = 480, scale = 2, pixel_w = 1280, pixel_h = 960}
				}
			}
			g.pending = g.cur
			g.cur += 1
			return
		case "request":
			window_request_display(w)
		case "notify":
			window_geometry_changed(w)
		case "stop":
			window_request_close(w)
		case "frame":
			o := window_frame_cycle(w)
			gr_check(g, g.cur, "frame outcome (Idle)", int(o), int(Frame_Outcome.Idle))
		case:
			g.failures += 1
			testing.expectf(g.t, false, "%s row %d: unsupported op %s", g.name, g.cur, r.op)
			return
		}
		gr_observe(g, w, g.cur, where_)
		g.cur += 1
	}
}

gr_front :: proc(w: ^Window, f: ^Fake) {
	gr_callout((^Gr)(f.user), w, 0)
}

gr_sample :: proc(w: ^Window, f: ^Fake) {
	gr_callout((^Gr)(f.user), w, 1)
}

gr_resize :: proc(w: ^Window, user: rawptr, m: Metrics) {
	g := (^Gr)(user)
	g.resizes += 1
	gr_callout(g, w, 2)
}

gr_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	(^Gr)(user).draws += 1
	return true
}

gr_run :: proc(t: ^testing.T, tr: Gr_Trace) -> bool {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	g := Gr{t = t, f = &f, name = tr.name, rows = tr.rows[:], pending = 0, cur = 1}
	f.user = &g
	f.front_script = gr_front
	f.sample_script = gr_sample
	w: Window
	hooks := Hooks{resize = gr_resize, draw = gr_draw}
	if len(g.rows) < 2 || g.rows[0].op != "init" {
		testing.expectf(t, false, "%s: trace must start with init and have rows", tr.name)
		return false
	}
	if !window_begin(&w, test_config(&f), hooks, &g, &f.b) {
		testing.expectf(t, false, "%s: window_begin failed", tr.name)
		return false
	}
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	started := window_enter_init(&w)
	if g.pending >= 0 {
		gr_observe(&g, &w, g.pending, 3)
		g.pending = -1
	}
	last := g.rows[len(g.rows) - 1]
	gr_check(&g, len(g.rows) - 1, "go_live result", int(started), last.v[GR_LIVE])
	gr_check(&g, len(g.rows) - 1, "rows consumed", g.cur, len(g.rows))
	gr_check(&g, len(g.rows) - 1, "rows observed", g.observed, len(g.rows))
	gr_check(&g, len(g.rows) - 1, "display requests after startup", f.counts[.Display], int(started))
	// Teardown completes exactly once after the callouts have returned.
	if w.phase == .Live {
		window_request_close(&w)
	}
	for gpu_outstanding(&w.gpu) {
		fake_complete(&w, true)
	}
	window_unwind_begin(&w)
	gr_check(&g, len(g.rows) - 1, "closed", int(window_cleanup(&w)), 1)
	gr_check(&g, len(g.rows) - 1, "releases", f.counts[.Release], 5)
	return g.failures == 0
}

// All allocations use the test's temp allocator, which the runner frees.
gr_parse :: proc(text: string) -> (traces: [dynamic]Gr_Trace, ok: bool) {
	traces = make([dynamic]Gr_Trace, context.temp_allocator)
	src := text
	cur := -1
	for line in strings.split_lines_iterator(&src) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) == 0 {
			continue
		}
		switch fields[0] {
		case "trace":
			if len(fields) != 3 {
				return traces, false
			}
			append(&traces, Gr_Trace{name = fields[1], rows = make([dynamic]Gr_Row, context.temp_allocator)})
			cur = len(traces) - 1
		case "row":
			if cur < 0 || len(fields) != 3 + GR_COLS {
				return traces, false
			}
			row := Gr_Row{op = fields[1]}
			arg, a_ok := strconv.parse_int(fields[2])
			if !a_ok {
				return traces, false
			}
			row.arg = arg
			for i in 0 ..< GR_COLS {
				v, v_ok := strconv.parse_int(fields[3 + i])
				if !v_ok {
					return traces, false
				}
				row.v[i] = v
			}
			append(&traces[cur].rows, row)
		case:
			return traces, false
		}
	}
	return traces, len(traces) > 0
}

// The frozen model's startupTest, in the column order above. These are the model's values,
// exported from window/geometry/geometry.qnt, not values observed from production.
GR_BUILTIN :: `trace startupTest 9
row init 0 0 0 0 0 0 0 1 1 1 0 0 0 0 0 0 0 0 0
row request 0 0 0 1 0 0 0 1 1 1 0 0 0 0 0 0 0 0 0
row frame 0 0 0 1 0 0 0 1 1 1 0 0 0 0 0 0 0 0 0
row front 0 1 1 1 0 0 0 1 1 1 1 0 0 0 0 0 0 0 0
row frame 0 1 1 1 0 0 0 1 1 1 1 0 0 0 0 0 0 0 0
row sample 1 2 0 1 0 1 0 1 1 1 1 1 0 0 0 0 0 0 0
row notify 0 2 0 1 0 1 1 1 2 1 1 1 0 0 0 0 0 0 0
row frame 0 2 0 1 0 1 1 1 2 1 1 1 0 0 0 0 0 0 0
row resize_return 0 3 0 1 0 1 1 1 2 1 1 1 0 0 0 0 0 0 0
`

@(test)
geometry_startup_replay :: proc(t: ^testing.T) {
	text := GR_BUILTIN
	// A variable that is set names the input, even an empty one: it never falls back.
	if path, external := os.lookup_env("GEKKO_GEOMETRY_TRACES", context.temp_allocator); external {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if !testing.expect(t, err == nil, "trace file must be readable") {
			return
		}
		text = string(data)
	}
	traces, ok := gr_parse(text)
	if !testing.expect(t, ok, "trace file must parse") {
		return
	}
	for tr in traces {
		passed := gr_run(t, tr)
		fmt.printfln("GEOMETRY_REPLAY %s rows=%d %s", tr.name, len(tr.rows), "PASS" if passed else "FAIL")
	}
}
