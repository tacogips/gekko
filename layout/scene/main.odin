package main

// External consumer of layout and ui. `scene` (default) keeps one real ui.Window through wide ->
// narrow -> short -> wide frames at both scales for both clients, copies the snapped layout
// values straight into ui.Rect, submits clipped targets and checks that ui's committed rects,
// effective clips and hits agree with independent endpoint arithmetic. `compare FILE` runs the
// cases of layout/oracle.py (see compare.odin).
//
// Layout owns geometry only. This program decides what to submit (invisible controls are
// omitted), the clip chain, the stable IDs and the blocker policy (none: every item is a target).

import layout ".."
import "core:fmt"
import "core:math"
import "core:os"
import ui "../../ui"

Item :: struct {
	id:     ui.ID,
	rect:   ui.Rect,
	clips:  [2]ui.Rect,
	nclips: int,
}

Frame :: struct {
	w, h:   f64,
	ox, oy: f64,
}

// wide -> narrow -> short -> wide, plus a negative origin, an extreme narrow frame and a tiny one.
FRAMES := [?]Frame {
	{1100, 720, 0, 0},
	{360, 240, 0, 0},
	{360, 100, 0, 0},
	{1100, 720, 0, 0},
	{500, 300, -30.5, -10.25},
	{97, 60, 0, 0},
	{479, 90, 0, 0},
	{480, 45, 0, 0},
	{1100, 720, 0, 0},
}

to_ui :: proc(r: layout.Rect) -> ui.Rect {
	return ui.Rect{r.left, r.top, r.width, r.height}
}

inside :: proc(r: ui.Rect, x, y: f64) -> bool {
	x0, y0 := f64(r.left), f64(r.top)
	return x >= x0 && x < x0 + f64(r.width) && y >= y0 && y < y0 + f64(r.height)
}

// Independent expectation: the last item whose rectangle and clip chain contain the point.
expected_winner :: proc(vp: ui.Rect, items: []Item, x, y: f64) -> ui.ID {
	if !inside(vp, x, y) {
		return 0
	}
	for i := len(items) - 1; i >= 0; i -= 1 {
		it := items[i]
		hit := inside(it.rect, x, y)
		for k in 0 ..< it.nclips {
			hit &&= inside(it.clips[k], x, y)
		}
		if hit {
			return it.id
		}
	}
	return 0
}

// Independent clip intersection of the viewport and the item's clip chain, in f64 then f32.
expected_clip :: proc(vp: ui.Rect, it: Item) -> (b: ui.Bounds, empty: bool) {
	x0, y0 := f64(vp.left), f64(vp.top)
	x1, y1 := x0 + f64(vp.width), y0 + f64(vp.height)
	for k in 0 ..< it.nclips {
		c := it.clips[k]
		x0, y0 = max(x0, f64(c.left)), max(y0, f64(c.top))
		x1, y1 = min(x1, f64(c.left) + f64(c.width)), min(y1, f64(c.top) + f64(c.height))
	}
	if x0 > x1 || y0 > y1 {
		return {}, true
	}
	return ui.Bounds{f32(x0), f32(y0), f32(x1), f32(y1)}, false
}

submit :: proc(w: ^ui.Window, vp: ui.Rect, items: []Item) -> ui.Frame_Error {
	if e := ui.begin_frame(w, vp); e != .None {
		return e
	}
	for it in items {
		for k in 0 ..< it.nclips {
			if e := ui.push_clip(w, it.clips[k]); e != .None {
				ui.abort_frame(w)
				return e
			}
		}
		if e := ui.add_target(w, it.id, it.rect, .Ordinary, true, ui.Color{0.2, 0.4, 0.8, 1}); e != .None {
			ui.abort_frame(w)
			return e
		}
		for _ in 0 ..< it.nclips {
			if e := ui.pop_clip(w); e != .None {
				ui.abort_frame(w)
				return e
			}
		}
	}
	_, e := ui.commit_frame(w)
	return e
}

Stats :: struct {
	frames, points, mismatches, rect_checks, clip_checks, failed_resizes: int,
	// Extra frames outside the resize sequence: three flexible children, touching and disjoint clips.
	flex_edges, touching_clips, disjoint_clips, extra_frames:                int,
}

report :: proc(s: ^Stats, format: string, args: ..any) {
	s.mismatches += 1
	if s.mismatches <= 8 {
		fmt.eprintf("MISMATCH ")
		fmt.eprintfln(format, ..args)
	}
}

// Compares the committed scene with the independent expectation and samples hits.
verify_frame :: proc(s: ^Stats, w: ^ui.Window, vp: ui.Rect, items: []Item, stale: []Item, scale: int, label: string) {
	cmds := ui.window_commands(w)
	if len(cmds) != len(items) {
		report(s, "%s: %d commands for %d items", label, len(cmds), len(items))
		return
	}
	for it, i in items {
		c := cmds[i]
		s.rect_checks += 1
		if c.kind != .Target || c.id != it.id || c.rect != it.rect || c.mode != .Ordinary {
			report(s, "%s: command %d differs from item %v: %v", label, i, it, c)
		}
		b, empty := expected_clip(vp, it)
		s.clip_checks += 1
		if c.clip.empty != empty || (!empty && c.clip.b != b) {
			report(s, "%s: item %d clip %v, independent %v empty=%v", label, it.id, c.clip, b, empty)
		}
	}
	probe_all(s, w, vp, items, stale, scale, label)
}

sample_point :: proc(s: ^Stats, w: ^ui.Window, vp: ui.Rect, items: []Item, x, y: f64, label: string) {
		s.points += 1
		p := ui.Point{f32(x), f32(y)}
		pick := ui.window_pick(w, p)
		actual := pick.id if pick.kind == .Target else ui.ID(0)
		want := expected_winner(vp, items, f64(p.x), f64(p.y))
		if actual != want {
			report(s, "%s: pick at (%v, %v) is %d, independent winner %d", label, p.x, p.y, actual, want)
		}
		// the last eligible painted command by positive-area raster bounds
		raster := ui.ID(0)
		cmds := ui.window_commands(w)
		for i := len(cmds) - 1; i >= 0; i -= 1 {
			rb, ok := ui.raster_bounds(cmds[i].rect, cmds[i].clip)
			if ok && inside(rb, f64(p.x), f64(p.y)) {
				raster = cmds[i].id
				break
			}
		}
		if raster != actual {
			report(s, "%s: raster bounds winner %d, pick %d at (%v, %v)", label, raster, actual, p.x, p.y)
		}
	}
probe_rect :: proc(s: ^Stats, w: ^ui.Window, vp: ui.Rect, items: []Item, r: ui.Rect, px: f64, label: string) {
		xs := [?]f64{f64(r.left) - px, f64(r.left), f64(r.left) + px / 2, f64(r.left) + px, f64(r.left) + f64(r.width) / 2, f64(r.left) + f64(r.width) - px, f64(r.left) + f64(r.width), f64(r.left) + f64(r.width) + px}
		ys := [?]f64{f64(r.top) - px, f64(r.top), f64(r.top) + px / 2, f64(r.top) + px, f64(r.top) + f64(r.height) / 2, f64(r.top) + f64(r.height) - px, f64(r.top) + f64(r.height), f64(r.top) + f64(r.height) + px}
		for x in xs {
			for y in ys {
				sample_point(s, w, vp, items, x, y, label)
			}
		}
	}

probe_all :: proc(s: ^Stats, w: ^ui.Window, vp: ui.Rect, items, stale: []Item, scale: int, label: string) {
	px := 1.0 / f64(scale)
	for it in items {
		probe_rect(s, w, vp, items, it.rect, px, label)
		for k in 0 ..< it.nclips {
			probe_rect(s, w, vp, items, it.clips[k], px, label)
		}
	}
	for it in stale {
		probe_rect(s, w, vp, items, it.rect, px, label)
	}
	probe_rect(s, w, vp, items, vp, px, label)
}

emaki_items :: proc(res: []layout.Result, items: ^[dynamic]Item) {
	v := emaki_view(res)
	toolbar := to_ui(res[EM_TOOLBAR].snapped)
	row := to_ui(res[EM_ROW].snapped)
	append(items, Item{id = 100, rect = to_ui(res[EM_CANVAS].snapped)})
	append(items, Item{id = 1, rect = toolbar})
	append(items, Item{id = 2, rect = to_ui(res[EM_STATUS].snapped), clips = {toolbar, {}}, nclips = 1})
	for i in 0 ..< EM_CONTROLS {
		if !v.visible[i] {
			continue // invisible controls are omitted from submission
		}
		append(items, Item{id = ui.ID(10 + i), rect = to_ui(res[EM_CTL0 + i].snapped), clips = {toolbar, row}, nclips = 2})
	}
}

bukko_items :: proc(t: ^Bukko_Tree, res: []layout.Result, items: ^[dynamic]Item) {
	toolbar := to_ui(res[t.toolbar].snapped)
	append(items, Item{id = 20, rect = to_ui(res[t.body].snapped)})
	append(items, Item{id = 21, rect = to_ui(res[t.preview].snapped)})
	append(items, Item{id = 1, rect = toolbar})
	ids := [?]int{t.input, t.clear, t.cards, t.list, t.count_n}
	for idx, k in ids {
		if idx < 0 {
			continue
		}
		append(items, Item{id = ui.ID(2 + k), rect = to_ui(res[idx].snapped), clips = {toolbar, {}}, nclips = 1})
	}
}

// One client at one scale through every frame, on one window.
run_client :: proc(s: ^Stats, w: ^ui.Window, client: string, scale: int) -> bool {
	emaki := client == "emaki"
	nodes_e: [EM_NODES]layout.Node
	emaki_tree(&nodes_e)
	work: [EM_NODES]layout.Work
	backing: [EM_NODES]layout.Result
	pub := layout.publication_make(backing[:])
	stale: [dynamic]Item
	defer delete(stale)
	for fr, n in FRAMES {
		label := fmt.tprintf("%s@%dx frame %d (%v x %v at %v,%v)", client, scale, n, fr.w, fr.h, fr.ox, fr.oy)
		items: [dynamic]Item
		defer delete(items)
		vp := layout.Viewport{fr.ox, fr.oy, fr.w, fr.h}
		if emaki {
			d := layout.update(layout.Request{nodes = nodes_e[:], viewport = vp, scale = scale}, work[:], &pub)
			if d.code != .None {
				report(s, "%s: layout failed: %v", label, d)
				return false
			}
			emaki_items(layout.view(pub), &items)
		} else {
			iw, ih, ok := bk_size(fr.w, fr.h)
			if !ok {
				report(s, "%s: raw size rejected", label)
				return false
			}
			tree := bukko_tree(iw)
			bw: [BK_MAX_NODES]layout.Work
			bb: [BK_MAX_NODES]layout.Result
			bp := layout.publication_make(bb[:])
			bvp := layout.Viewport{fr.ox, fr.oy, f64(iw), f64(ih)}
			d := layout.update(layout.Request{nodes = tree.nodes[:tree.count], viewport = bvp, scale = scale}, bw[:], &bp)
			if d.code != .None {
				report(s, "%s: layout failed: %v", label, d)
				return false
			}
			bukko_items(&tree, layout.view(bp), &items)
			vp = bvp
		}
		uvp := ui.Rect{f32(vp.left), f32(vp.top), f32(vp.width), f32(vp.height)}
		if e := submit(w, uvp, items[:]); e != .None {
			report(s, "%s: submit failed: %v", label, e)
			return false
		}
		s.frames += 1
		verify_frame(s, w, uvp, items[:], stale[:], scale, label)
		clear(&stale)
		append(&stale, ..items[:])
	}
	return true
}

// A failed update (layout or ui) must leave the previous commands and hits intact.
check_failed_resize :: proc(s: ^Stats, w: ^ui.Window) {
	nodes: [EM_NODES]layout.Node
	emaki_tree(&nodes)
	work: [EM_NODES]layout.Work
	backing: [EM_NODES]layout.Result
	pub := layout.publication_make(backing[:])
	vp := layout.Viewport{0, 0, 1100, 720}
	if d := layout.update(layout.Request{nodes = nodes[:], viewport = vp, scale = 2}, work[:], &pub); d.code != .None {
		report(s, "failed-resize setup: %v", d)
		return
	}
	before := backing
	used := pub.used
	items: [dynamic]Item
	defer delete(items)
	emaki_items(layout.view(pub), &items)
	uvp := ui.Rect{0, 0, 1100, 720}
	if e := submit(w, uvp, items[:]); e != .None {
		report(s, "failed-resize submit: %v", e)
		return
	}
	cmds_before := make([]ui.Command, len(ui.window_commands(w)))
	defer delete(cmds_before)
	copy(cmds_before, ui.window_commands(w))
	probes := [?]ui.Point{{5, 5}, {100, 50}, {600, 400}, {1099, 719}, {20, 30}}
	picks_before: [len(probes)]ui.Pick
	for p, i in probes {
		picks_before[i] = ui.window_pick(w, p)
	}
	inf := math.inf_f64(1)
	bad := [?]layout.Viewport{{0, 0, math.nan_f64(), 720}, {0, 0, 10000000, 720}, {0, 0, 1100, inf}}
	for b, i in bad {
		d := layout.update(layout.Request{nodes = nodes[:], viewport = b, scale = 2}, work[:], &pub)
		s.failed_resizes += 1
		if d.code == .None {
			report(s, "failed resize %d unexpectedly succeeded", i)
		}
		if pub.used != used || backing != before {
			report(s, "failed resize %d changed the publication", i)
		}
	}
	// ui side: a non-finite viewport is rejected and the committed scene survives.
	if e := ui.begin_frame(w, ui.Rect{0, 0, f32(math.nan_f64()), 10}); e == .None {
		report(s, "ui accepted a NaN viewport")
		ui.abort_frame(w)
	}
	cmds_after := ui.window_commands(w)
	if len(cmds_after) != len(cmds_before) {
		report(s, "failed resize changed the command count")
		return
	}
	for c, i in cmds_before {
		if cmds_after[i] != c {
			report(s, "failed resize changed command %d", i)
		}
	}
	for p, i in probes {
		if ui.window_pick(w, p) != picks_before[i] {
			report(s, "failed resize changed the hit at %v", p)
		}
	}
}

pick_id :: proc(w: ^ui.Window, x, y: f64) -> ui.ID {
	pick := ui.window_pick(w, ui.Point{f32(x), f32(y)})
	return pick.id if pick.kind == .Target else ui.ID(0)
}

// Three equal flexible children across 10 points: internal snapped edges 3 and 7 at 1x, 3.5 and
// 6.5 at 2x, taken from layout.Result.snapped, then probed through ui at the shared edges.
check_flex3 :: proc(s: ^Stats, w: ^ui.Window, scale: int) -> []Item {
	nodes: [4]layout.Node
	nodes[0] = layout.Node{kind = .Row, parent = -1, align = .Stretch}
	for i in 1 ..= 3 {
		nodes[i] = layout.Node{kind = .Leaf, parent = 0, grow = 1}
	}
	work: [4]layout.Work
	backing: [4]layout.Result
	pub := layout.publication_make(backing[:])
	label := fmt.tprintf("flex3@%dx", scale)
	vp := layout.Viewport{0, 0, 10, 4}
	if d := layout.update(layout.Request{nodes = nodes[:], viewport = vp, scale = scale}, work[:], &pub); d.code != .None {
		report(s, "%s: layout failed: %v", label, d)
		return nil
	}
	res := layout.view(pub)
	want := [2]f32{3, 7} if scale == 1 else [2]f32{3.5, 6.5}
	items := make([]Item, 3)
	for i in 0 ..< 3 {
		items[i] = Item{id = ui.ID(i + 1), rect = to_ui(res[i + 1].snapped)}
	}
	s.flex_edges += 1
	if items[1].rect.left != want[0] || items[2].rect.left != want[1] {
		report(s, "%s: internal edges %v and %v, want %v and %v", label, items[1].rect.left, items[2].rect.left, want[0], want[1])
	}
	if items[0].rect.left + items[0].rect.width != items[1].rect.left ||
	   items[1].rect.left + items[1].rect.width != items[2].rect.left ||
	   items[2].rect.left + items[2].rect.width != 10 {
		report(s, "%s: children are not adjacent: %v", label, items)
	}
	uvp := ui.Rect{0, 0, 10, 4}
	if e := submit(w, uvp, items); e != .None {
		report(s, "%s: submit failed: %v", label, e)
		return items
	}
	s.extra_frames += 1
	verify_frame(s, w, uvp, items, nil, scale, label)
	px := 1.0 / f64(scale)
	for k in 1 ..= 2 {
		edge_probes(s, label, w, f64(items[k].rect.left), px, k)
	}
	return items
}

// Shared edge e between child k (id k) and child k + 1: the pixel centers on both sides and the
// edge itself (half-open: the edge belongs to the later child).
edge_probes :: proc(s: ^Stats, label: string, w: ^ui.Window, e, px: f64, k: int) {
	got := [3]ui.ID{pick_id(w, e - px / 2, 2), pick_id(w, e, 2), pick_id(w, e + px / 2, 2)}
	exp := [3]ui.ID{ui.ID(k), ui.ID(k + 1), ui.ID(k + 1)}
	s.points += 3
	if got != exp {
		report(s, "%s: picks around edge %v are %v, want %v", label, e, got, exp)
	}
}

// Nested partial, touching and wholly disjoint clip chains on a window that still holds the
// previous frame (stale positions). Touching clips stay nonempty zero-size; disjoint ones are
// EMPTY_CLIP; neither paints or hits under Ordinary half-open membership.
check_clip_chains :: proc(s: ^Stats, w: ^ui.Window, stale: []Item, scale: int) {
	label := fmt.tprintf("clips@%dx", scale)
	items := [?]Item {
		{id = 10, rect = {0, 0, 40, 40}, clips = {{2, 2, 30, 30}, {10, 10, 30, 30}}, nclips = 2}, // nested partial: [10,32)
		{id = 11, rect = {0, 0, 40, 40}, clips = {{0, 0, 10, 10}, {10, 0, 10, 10}}, nclips = 2}, // touching at x = 10, zero width
		{id = 12, rect = {0, 0, 40, 40}, clips = {{0, 0, 10, 10}, {10, 10, 10, 10}}, nclips = 2}, // touching at a corner
		{id = 13, rect = {0, 0, 40, 40}, clips = {{0, 0, 5, 5}, {20, 20, 5, 5}}, nclips = 2}, // wholly disjoint
		{id = 14, rect = {30.5, 30.5, 0, 6}, clips = {{0, 0, 40, 40}, {}}, nclips = 1}, // zero-area target
	}
	uvp := ui.Rect{0, 0, 40, 40}
	if e := submit(w, uvp, items[:]); e != .None {
		report(s, "%s: submit failed: %v", label, e)
		return
	}
	s.extra_frames += 1
	cmds := ui.window_commands(w)
	if len(cmds) == len(items) {
		c1, c2 := cmds[1].clip, cmds[2].clip
		if c1.empty || c1.b.x0 != c1.b.x1 || c2.empty || c2.b.x0 != c2.b.x1 || c2.b.y0 != c2.b.y1 {
			report(s, "%s: touching clips are not nonempty zero-size: %v %v", label, c1, c2)
		}
		s.touching_clips += 2
		if cmds[3].clip != ui.EMPTY_CLIP {
			report(s, "%s: disjoint clips are not EMPTY_CLIP: %v", label, cmds[3].clip)
		}
		s.disjoint_clips += 1
	}
	verify_frame(s, w, uvp, items[:], stale, scale, label)
	// Touching and disjoint chains never win a pick, even on the touching seam itself.
	seam := [?][2]f64{{10, 5}, {10, 0}, {10, 10}, {9.5, 5}, {10.5, 5}, {2.5, 2.5}, {22, 22}, {30.5, 33}}
	for p in seam {
		id := pick_id(w, p.x, p.y)
		s.points += 1
		if id == 11 || id == 12 || id == 13 || id == 14 {
			report(s, "%s: pick at %v is %d, which must be clipped away", label, p, id)
		}
	}
	if pick_id(w, 20, 20) != 10 {
		report(s, "%s: nested partial interior should pick 10, got %d", label, pick_id(w, 20, 20))
	}
}

run_scene :: proc() -> int {
	s: Stats
	for scale in 1 ..= 2 {
		for client in ([2]string{"emaki", "bukko"}) {
			w: ui.Window
			ui.window_init(&w)
			ok := run_client(&s, &w, client, scale)
			if ok && client == "emaki" && scale == 2 {
				check_failed_resize(&s, &w)
			}
			ui.window_close(&w)
		}
		w: ui.Window
		ui.window_init(&w)
		flex := check_flex3(&s, &w, scale)
		check_clip_chains(&s, &w, flex, scale)
		delete(flex)
		ui.window_close(&w)
	}
	good :=
		s.mismatches == 0 &&
		s.frames == 4 * len(FRAMES) &&
		s.points > 0 &&
		s.extra_frames == 4 &&
		s.touching_clips == 4 &&
		s.disjoint_clips == 2 &&
		s.flex_edges == 2
	fmt.printfln(
		"SCENE ok=%d frames=%d points=%d rects=%d clips=%d failed_resizes=%d extra_frames=%d touching=%d disjoint=%d flex3=%d mismatches=%d",
		1 if good else 0,
		s.frames,
		s.points,
		s.rect_checks,
		s.clip_checks,
		s.failed_resizes,
		s.extra_frames,
		s.touching_clips,
		s.disjoint_clips,
		s.flex_edges,
		s.mismatches,
	)
	return 0 if good else 1
}

main :: proc() {
	if len(os.args) >= 3 && os.args[1] == "compare" {
		os.exit(run_compare(os.args[2]))
	}
	os.exit(run_scene())
}
