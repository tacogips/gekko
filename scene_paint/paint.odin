#+build darwin
package gekko_scene_paint

// Reusable scene painter for committed ui.Window scenes with ordered clipped text labels.
//
// One routine encodes every accepted frame: a projection of the committed ui scene
// (bridge.project) followed by the labels in slice order, as a single Clear/Store composite
// pass (text.encode_composite). The same routine renders into a borrowed window.Frame
// (`draw`) and into a private offscreen target that is read back into owned pixels
// (`capture`). See design.md for the contract and the accepted invariant.
//
// Intended import, from a sibling package:
//
//     import paint "../scene_paint"
//
// or `import paint "gekko:scene_paint"` with the checkout mapped to collection `gekko`.
//
// Minimal borrowed-frame example (a window.run draw hook). `committed` is a ui.Window the
// caller laid out and committed; `generation` is the caller's own nonzero monotonic number.
//
//     on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
//         s := h.scene
//         s.width, s.height, s.scale = f.metrics.width, f.metrics.height, f.metrics.scale
//         return paint.draw(h.painter, f, s) == .None
//     }
//
//     show :: proc(committed: ^ui.Window) -> bool {
//         p: paint.Painter
//         if paint.init(&p, {max_quads = 512, max_labels = 16}) != .None {return false}
//         defer paint.destroy(&p)
//         labels := [?]paint.Label{{text = "Hello", size_pt = 18, tint = {1, 1, 1, 1},
//                                   baseline = {12, 28}, clip = {10, 4, 120, 32}}}
//         h := paint.Host{
//             painter = &p, draw = on_draw,
//             scene = {scene = committed, generation = 1, clear = {0, 0, 0, 1}, labels = labels[:]},
//         }
//         return window.result_ok(window.run({title = "Example", width = 320, height = 180}, paint.hooks(), &h))
//     }
//
// Offscreen capture, with a fresh initialized painter:
//
//     image, err := paint.capture(&p, scene)   // completed, owned, tightly packed BGRA
//     defer paint.release(&image)
//
// Ownership: a Painter is an opaque, zero-initialized record with one serial owner. Never
// copy a live Painter or Pixels. Fields of every internal type are private by convention
// and by `@(private)`. Clients never name a Metal or AppKit type.

import "base:runtime"
import "core:mem"
import "core:strings"
import bridge "../bridge"
import metal "../metal"
import txt "../text"
import ui "../ui"
import window "../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// ---- public types ----------------------------------------------------------------------

// Opaque, package-owned storage. Zero means not initialized. Never inspect or assign.
Painter :: struct {
	state: rawptr,
}

// One text label. All strings are borrowed through the call. `baseline` is the logical
// pen (top-left origin, y down). `clip` is the explicit effective clip in logical points,
// independent of hit testing. An empty family selects the system UI font.
@(private)
Label_Weight :: txt.Weight


Label :: struct {
	text, family: string,
	size_pt:      f64,
	tint:         ui.Color,
	baseline:     [2]f64,
	clip:         ui.Rect,
	weight:       txt.Weight,
}

// One frame request. The ui window must be initialized, open and committed; labels paint
// after the scene's fills in slice order. `generation` is the caller's nonzero monotonic
// stream number for this painter lifetime.
Scene :: struct {
	scene:                  ^ui.Window,
	generation:             u64,
	width, height, scale:   f64,
	clear:                  ui.Color,
	labels:                 []Label,
}

// Inclusive capacities for the reserved storage: surviving fills and labels per call.
Config :: struct {
	max_quads, max_labels: int,
}

Format :: enum {
	Invalid,
	BGRA8_Unorm,
}

// Completed premultiplied BGRA pixels with independent ownership. Row y starts at
// data[y * stride]. Release with `release`; never copy a live owner.
Pixels :: struct {
	data:                []byte,
	width, height:       int,
	stride:              int,
	format:              Format,
	allocator:           runtime.Allocator,
}

// ---- private state -----------------------------------------------------------------------

@(private)
Mode :: enum u8 {
	Unbound,
	Draw,
	Capture,
}

// Immutable sprite key. Strings are owned by the slot, floats are canonical (-0 -> +0).
@(private)
Key :: struct {
	text, family: string,
	size:         f64,
	tint:         [4]f32,
	scale:        [2]f64,
	hash:         u64,
	weight:       txt.Weight,
}

@(private)
Slot :: struct {
	used:   bool,
	mark:   u64,
	key:    Key,
	sprite: txt.Sprite,
}

// Everything lives in one backing block; every slice below points into it. The State is at
// offset zero and has a stable address.
@(private)
State :: struct {
	allocator:      runtime.Allocator,
	max_quads:      int,
	max_labels:     int,
	quads:          []metal.Quad,
	triangles:      []metal.Triangle,
	draws:          []txt.Draw,
	slots:          []Slot,
	active:         []int,
	next:           []int,
	label_slot:     []int,
	staged:         []int,
	// Open-addressed lookup of the occupied slots by key hash, holding slot + 1 (0 empty).
	// It only finds slots: drawing and eviction follow `active`.
	index:          []int,
	// First slot the current staging has not yet found used. Slots only fill while staging.
	spare_at:       int,
	active_n:       int,
	staged_n:       int,
	label_n:        int,
	txn:            u64,
	mode:           Mode,
	adapter:        bool,
	generation:     u64,
	pixel_w:        int,
	pixel_h:        int,
	// Bound renderer (draw) or owned renderer (capture).
	renderer:       ^metal.Renderer,
	device:         ^MTL.Device,
	queue:          ^MTL.CommandQueue,
	own:            metal.Renderer,
	tp:             txt.Painter,
	tp_ready:       bool,
	// Capture resources, replaced only after a successful publication.
	target:         ^MTL.Texture,
	target_w:       int,
	target_h:       int,
	buffer:         ^MTL.Buffer,
	buffer_len:     int,
	// The accepted adapter session.
	session_host:   rawptr,
	session_window: rawptr,
}

// A validated request, ready to execute.
@(private)
Request :: struct {
	st:      ^State,
	lw, lh:  f64,
	pw, ph:  int,
	scale:   [2]f64,
	nquads:  int,
	ntriangles: int,
	layout:  Layout,
	clear:   MTL.ClearColor,
}

@(private)
region :: proc(base: rawptr, off: int, $T: typeid, n: int) -> []T {
	if n <= 0 {
		return nil
	}
	return ([^]T)(rawptr(uintptr(base) + uintptr(off)))[:n]
}

// ---- init and destroy ----------------------------------------------------------------------

// Reserves CPU storage only: no Metal object is created here. The renderer and text pipeline
// bind later (the window adapter at startup, direct draw at the first successful encoding,
// capture at its first successful frame). A failed fresh init leaves `p` zero.
init :: proc(p: ^Painter, config: Config, allocator := context.allocator) -> Error {
	if p == nil {
		return .Bad_Input
	}
	if p.state != nil {
		return .Already_Initialized
	}
	if config.max_quads < 0 || config.max_labels < 0 || allocator.procedure == nil {
		return .Bad_Input
	}
	plan, ok := plan_storage(size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot), config.max_quads, config.max_labels)
	if !ok {
		return .Capacity
	}
	raw, aerr := mem.alloc(plan.total, 16, allocator)
	if aerr != nil || raw == nil {
		return .Allocation
	}
	st := (^State)(raw)
	st.allocator = allocator
	st.max_quads = config.max_quads
	st.max_labels = config.max_labels
	st.quads = region(raw, plan.quads, metal.Quad, config.max_quads)
	st.triangles = region(raw, plan.triangles, metal.Triangle, config.max_quads)
	st.draws = region(raw, plan.draws, txt.Draw, config.max_labels)
	st.slots = region(raw, plan.slots, Slot, 2 * config.max_labels)
	st.active = region(raw, plan.active, int, config.max_labels)
	st.next = region(raw, plan.next, int, config.max_labels)
	st.label_slot = region(raw, plan.label_slot, int, config.max_labels)
	st.staged = region(raw, plan.staged, int, config.max_labels)
	entries, _ := index_capacity(config.max_labels) // plan_storage checked it
	st.index = region(raw, plan.index, int, entries)
	p.state = raw
	return .None
}

// Releases every owned resource and the storage, then zeroes `p`. Safe on nil and on zero
// or already destroyed storage. The caller must have drained any command that references
// this painter's pipeline or textures (window.run does so before its close hook).
destroy :: proc(p: ^Painter) {
	if p == nil || p.state == nil {
		return
	}
	st := (^State)(p.state)
	allocator := st.allocator
	unbind(st)
	mem.free(p.state, allocator)
	p^ = {}
}

// Frees one pixel owner exactly once with its recorded allocator and zeroes it. Safe on
// nil, a zero record and a repeated call.
release :: proc(pixels: ^Pixels) {
	if pixels == nil {
		return
	}
	if pixels.data != nil {
		delete(pixels.data, pixels.allocator)
	}
	pixels^ = {}
}

// ---- error mapping ---------------------------------------------------------------------------

@(private)
map_text_error :: proc(e: txt.Error) -> Error {
	switch e {
	case .None:
		return .None
	case .Bad_Input, .Stale_Scale:
		return .Bad_Input
	case .Allocation:
		return .Allocation
	case .Not_Ready:
		return .Not_Ready
	case .Metal:
		return .Metal
	case .Invalid_UTF8, .Hard_Break, .Bad_Size, .Too_Large, .Native, .Inconsistent_Ranges:
		return .Text
	}
	return .Text
}

// ---- admission --------------------------------------------------------------------------------

@(private)
renderer_ready :: proc(r: ^metal.Renderer) -> bool {
	return r != nil && r.state == .Ready && r.device != nil && r.queue != nil && r.pipeline != nil
}

// Label validation in slice order: tint, clip and scaled pen (Bad_Input), then size,
// family and text (Text). The first failing label decides.
@(private)
scan_labels :: proc(labels: []Label, scale: [2]f64) -> Error {
	for l in labels {
		if !metal.color_valid(l.tint) || l.weight > .Bold {
			return .Bad_Input
		}
		if _, cr := clip_rect(l.clip); cr == .Bad {
			return .Bad_Input
		}
		if !pen_ok(l.baseline, scale) {
			return .Bad_Input
		}
		if !positive_finite(l.size_pt) || l.size_pt > txt.MAX_FONT_SIZE {
			return .Text
		}
		if len(l.family) > txt.MAX_FAMILY_BYTES || !txt.utf8_strict_valid(l.family) {
			return .Text
		}
		if txt.validate_line_text(l.text) != .None {
			return .Text
		}
	}
	return .None
}

// Ordered admission shared by draw (frame != nil) and capture (frame == nil). Stops at the
// first failing stage. Binds nothing, stages nothing and mutates nothing but `req`.
@(private)
admit :: proc(p: ^Painter, scene: Scene, frame: ^window.Frame, req: ^Request) -> Error {
	is_capture := frame == nil
	f: Facts
	f.painter_nil = p == nil
	if f.painter_nil {
		return first_failure(f)
	}
	f.painter_zero = p.state == nil
	if f.painter_zero {
		return first_failure(f)
	}
	st := (^State)(p.state)
	f.mode_conflict = (is_capture && st.mode == .Draw) || (!is_capture && st.mode == .Capture)
	if e := first_failure(f); e != .None {
		return e
	}

	f.scene_nil = scene.scene == nil
	if f.scene_nil {
		return first_failure(f)
	}
	w := scene.scene
	f.scene_not_ready = !w.initialized || w.close_after || w.close_requested
	gd := generation_decide(st.generation, scene.generation)
	f.gen_zero = gd == .Zero
	f.gen_stale = gd == .Stale
	if e := first_failure(f); e != .None {
		return e
	}

	lw, lh := scene.width, scene.height
	f.geometry_bad = !(positive_finite(lw) && positive_finite(lh) && positive_finite(scene.scale))
	f.clear_bad = !metal.color_valid(scene.clear)
	if e := first_failure(f); e != .None {
		return e
	}

	pw, ph: int
	if is_capture {
		px, okx := capture_axis(lw, scene.scale)
		py, oky := capture_axis(lh, scene.scale)
		f.capture_dim_bad = !(okx && oky)
		if !f.capture_dim_bad {
			lay, ls := layout_for(px, py)
			f.capture_layout_over = ls == .Over
			f.capture_dim_bad = ls == .Bad_Axis
			req.layout = lay
		}
		if e := first_failure(f); e != .None {
			return e
		}
		pw, ph = px, py
	} else {
		m := frame.metrics
		f.metrics_bad =
			m.width != lw || m.height != lh || m.scale != scene.scale ||
			m.pixel_w < 1 || m.pixel_w > MAX_AXIS || m.pixel_h < 1 || m.pixel_h > MAX_AXIS
		if e := first_failure(f); e != .None {
			return e
		}
		f.native = native_check(st, frame)
		if e := first_failure(f); e != .None {
			return e
		}
		pw, ph = m.pixel_w, m.pixel_h
	}

	scale, sok := txt.scale_for_target(lw, lh, pw, ph)
	f.scale_bad = !sok
	nl := len(scene.labels)
	f.labels_over = !list_fits(nl, st.max_labels)
	if e := first_failure(f); e != .None {
		return e
	}
	nq, nt, perr := bridge.project_mixed(w, lw, lh, pw, ph, st.quads, st.triangles)
	f.project_closed = perr == .Closed
	f.project_triangle_bad = perr == .Unsupported_Triangle
	f.project_short = perr == .Short_Output || nq > st.max_quads || nt > st.max_quads - nq
	if e := first_failure(f); e != .None {
		return e
	}
	if nl > 0 {
		f.label_scale = !scale_limit_ok(scale)
		if e := first_failure(f); e != .None {
			return e
		}
		f.labels = scan_labels(scene.labels, scale)
		if e := first_failure(f); e != .None {
			return e
		}
	}

	c := scene.clear
	req^ = Request {
		st     = st,
		lw     = lw,
		lh     = lh,
		pw     = pw,
		ph     = ph,
		scale  = scale,
		nquads = nq,
		ntriangles = nt,
		layout = req.layout,
		clear  = MTL.ClearColor{f64(c[0]) * f64(c[3]), f64(c[1]) * f64(c[3]), f64(c[2]) * f64(c[3]), f64(c[3])},
	}
	return .None
}

// ---- binding --------------------------------------------------------------------------------------

// Borrows the renderer through drain: one +1 retain each on its device and queue, then the
// text pipeline. A failure undoes only this attempt.
@(private)
bind_draw :: proc(st: ^State, r: ^metal.Renderer) -> Error {
	if !renderer_ready(r) {
		return .Not_Ready
	}
	device, queue := r.device, r.queue
	device->retain()
	hook_count(.Retain)
	queue->retain()
	hook_count(.Retain)
	e := txt.Error.None
	if hook_fire(.Pipeline) {
		e = .Metal
	} else {
		e = txt.painter_init(&st.tp, r, st.allocator)
	}
	if e != .None {
		queue->release()
		hook_count(.Release)
		device->release()
		hook_count(.Release)
		return map_text_error(e)
	}
	hook_count(.Pipeline_New)
	st.renderer, st.device, st.queue = r, device, queue
	st.tp_ready = true
	st.mode = .Draw
	return .None
}

// Creates the private renderer and its text pipeline for offscreen capture.
@(private)
bind_capture :: proc(st: ^State) -> Error {
	if hook_fire(.Renderer) {
		return .Metal
	}
	status, diag := metal.renderer_init_checked(&st.own, st.allocator)
	if len(diag) > 0 {
		delete(diag, st.allocator)
	}
	// A rejected init has unwound itself; a renderer that was already there is not ours to retire.
	if status != .Ready {
		return .Metal
	}
	hook_count(.Renderer_New)
	e := txt.Error.None
	if hook_fire(.Pipeline) {
		e = .Metal
	} else {
		e = txt.painter_init(&st.tp, &st.own, st.allocator)
	}
	if e != .None {
		// Nothing was submitted for this renderer: the pipeline was never created.
		metal.renderer_release_drained(&st.own)
		hook_count(.Renderer_Free)
		return map_text_error(e)
	}
	hook_count(.Pipeline_New)
	st.renderer = &st.own
	st.device = st.own.device
	st.queue = st.own.queue
	st.tp_ready = true
	st.mode = .Capture
	return .None
}

// Releases everything bound or cached, in reverse acquisition order, and returns the state
// to Unbound with no published generation or extent. Capacity and the allocator stay.
@(private)
unbind :: proc(st: ^State) {
	NS.scoped_autoreleasepool()
	was := st.mode
	for i in 0 ..< len(st.slots) {
		if st.slots[i].used {
			slot_free(st, i)
		}
	}
	if st.buffer != nil {
		st.buffer->release()
		hook_count(.Buffer_Free)
	}
	if st.target != nil {
		st.target->release()
		hook_count(.Target_Free)
	}
	if st.tp_ready {
		txt.painter_destroy(&st.tp)
		hook_count(.Pipeline_Free)
	}
	switch was {
	case .Draw:
		st.queue->release()
		hook_count(.Release)
		st.device->release()
		hook_count(.Release)
	case .Capture:
		// Private: only the painter and capture submit on it, and both wait for completion
		// before they return.
		metal.renderer_release_drained(&st.own)
		hook_count(.Renderer_Free)
	case .Unbound:
	}
	if was != .Unbound {
		hook_count(.Unbind)
	}
	st.active_n, st.staged_n, st.label_n = 0, 0, 0
	st.spare_at = 0
	for &e in st.index {
		e = 0
	}
	st.mode, st.adapter = .Unbound, false
	st.generation, st.pixel_w, st.pixel_h = 0, 0, 0
	st.renderer, st.device, st.queue = nil, nil, nil
	st.tp_ready = false
	st.target, st.target_w, st.target_h = nil, 0, 0
	st.buffer, st.buffer_len = nil, 0
	st.session_host, st.session_window = nil, nil
}

// ---- sprite cache ------------------------------------------------------------------------------------

@(private)
key_hash :: proc(k: Key) -> u64 {
	h := u64(0xcbf29ce484222325)
	mix :: proc(acc: u64, v: u64) -> u64 {
		return (acc ~ v) * 0x100000001b3
	}
	for i in 0 ..< len(k.text) {
		h = mix(h, u64(k.text[i]))
	}
	h = mix(h, 0xff)
	for i in 0 ..< len(k.family) {
		h = mix(h, u64(k.family[i]))
	}
	h = mix(h, 0xff)
	h = mix(h, transmute(u64)k.size)
	for c in k.tint {
		h = mix(h, u64(transmute(u32)c))
	}
	h = mix(h, transmute(u64)k.scale.x)
	h = mix(h, transmute(u64)k.scale.y)
	return mix(h, u64(k.weight))
}

// Borrowed key of a label at an effective scale, canonical in every float component.
@(private)
key_of :: proc(l: Label, scale: [2]f64) -> Key {
	k := Key {
		text   = l.text,
		family = l.family,
		weight = l.weight,
		size   = canon_f64(l.size_pt),
		tint   = {canon_f32(l.tint[0]), canon_f32(l.tint[1]), canon_f32(l.tint[2]), canon_f32(l.tint[3])},
		scale  = {canon_f64(scale.x), canon_f64(scale.y)},
	}
	k.hash = hook_hash(key_hash(k))
	return k
}

// Complete key equality, including the bytes, after the hash matched.
@(private)
key_equal :: proc(a, b: Key) -> bool {
	return a.hash == b.hash && a.size == b.size && a.tint == b.tint && a.scale == b.scale && a.text == b.text && a.family == b.family && a.weight == b.weight
}

@(private)
index_at :: proc(st: ^State, hash: u64) -> int {
	return int((hash ~ (hash >> 32)) & u64(len(st.index) - 1))
}

// The slot holding this key, active or staged by this call, or -1.
@(private)
find_key :: proc(st: ^State, k: Key) -> int {
	if len(st.index) == 0 {
		return -1
	}
	for at := index_at(st, k.hash);; at = (at + 1) & (len(st.index) - 1) {
		hook_count(.Key_Probe)
		e := st.index[at]
		if e == 0 {
			return -1
		}
		hook_count(.Key_Compare)
		if key_equal(st.slots[e - 1].key, k) {
			return e - 1
		}
	}
}

// Enters an occupied slot whose key is not yet in the index.
@(private)
index_insert :: proc(st: ^State, slot: int) {
	at := index_at(st, st.slots[slot].key.hash)
	for st.index[at] != 0 {
		at = (at + 1) & (len(st.index) - 1)
	}
	st.index[at] = slot + 1
}

// After slots were freed: an open-addressed entry cannot just be cleared, so the index is
// entered again from the published list. Compares no keys.
@(private)
index_rebuild :: proc(st: ^State) {
	for &e in st.index {
		e = 0
	}
	for i in 0 ..< st.active_n {
		index_insert(st, st.active[i])
	}
}

@(private)
slot_free :: proc(st: ^State, i: int) {
	s := &st.slots[i]
	delete(s.key.text, st.allocator)
	delete(s.key.family, st.allocator)
	txt.sprite_destroy(&s.sprite)
	hook_count(.Sprite_Free)
	s^ = {}
}

// Uploads a validated bitmap. Unified memory uses text.upload (a fresh shared texture).
// Discrete GPUs would make text.upload commit and wait, so a fresh managed shader-read
// texture is populated by the CPU instead. Never modifies a published texture.
@(private)
upload_sprite :: proc(st: ^State, s: ^txt.Sprite, bm: ^txt.Bitmap) -> txt.Error {
	if hook_fire(.Upload) {
		s^ = {}
		return .Metal
	}
	device := st.tp.renderer.device
	if bool(device->hasUnifiedMemory()) {
		return txt.upload(s, &st.tp, bm)
	}
	NS.scoped_autoreleasepool()
	s^ = {}
	if verr := txt.bitmap_validate(bm); verr != .None {
		return verr
	}
	s.device = device
	s.left = bm.left
	s.top = bm.top
	s.scale = bm.scale
	if txt.bitmap_empty(bm) {
		s.ready = true
		return .None
	}
	w, h := bm.width, bm.height
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	if td == nil {
		s^ = {}
		return .Metal
	}
	td->setUsage({.ShaderRead})
	td->setStorageMode(.Managed)
	tex := device->newTextureWithDescriptor(td)
	if tex == nil {
		s^ = {}
		return .Metal
	}
	rgn := MTL.Region {
		origin = {0, 0, 0},
		size   = {NS.UInteger(w), NS.UInteger(h), 1},
	}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(rgn, 0, raw_data(bm.pixels), NS.UInteger(bm.stride))
	s.texture = tex
	s.width = w
	s.height = h
	s.ready = true
	return .None
}

// Shapes, rasterizes and uploads one label. Temporary lines and bitmaps never outlive the
// call on any path.
@(private)
build_sprite :: proc(st: ^State, l: Label, scale: [2]f64) -> (sp: txt.Sprite, err: Error) {
	line: txt.Line
	if e := txt.line_init(&line, l.text, l.family, l.size_pt, st.allocator, l.weight); e != .None {
		txt.line_destroy(&line)
		return {}, map_text_error(e)
	}
	bm: txt.Bitmap
	re := txt.rasterize(&bm, &line, l.tint, scale, st.allocator)
	txt.line_destroy(&line)
	if re != .None {
		txt.bitmap_destroy(&bm)
		return {}, map_text_error(re)
	}
	ue := upload_sprite(st, &sp, &bm)
	txt.bitmap_destroy(&bm)
	if ue != .None {
		txt.sprite_destroy(&sp)
		return {}, map_text_error(ue)
	}
	return sp, .None
}

// Stages one missed key in the first spare slot. Everything partial is freed on failure.
@(private)
stage_miss :: proc(st: ^State, l: Label, key: Key, scale: [2]f64) -> (idx: int, err: Error) {
	idx = -1
	for st.spare_at < len(st.slots) {
		i := st.spare_at
		st.spare_at += 1
		hook_count(.Spare_Scan)
		if !st.slots[i].used {
			idx = i
			break
		}
	}
	if idx < 0 {
		return -1, .Capacity
	}
	tcopy, e1 := strings.clone(l.text, st.allocator)
	if e1 != nil {
		return -1, .Allocation
	}
	fcopy, e2 := strings.clone(l.family, st.allocator)
	if e2 != nil {
		delete(tcopy, st.allocator)
		return -1, .Allocation
	}
	sp, e := build_sprite(st, l, scale)
	if e != .None {
		delete(tcopy, st.allocator)
		delete(fcopy, st.allocator)
		return -1, e
	}
	owned := key
	owned.text = tcopy
	owned.family = fcopy
	st.slots[idx] = Slot {
		used   = true,
		key    = owned,
		sprite = sp,
	}
	st.staged[st.staged_n] = idx
	st.staged_n += 1
	index_insert(st, idx)
	hook_count(.Sprite_New)
	return idx, .None
}

// Resolves every label to a slot: hits reuse immutable sprites, misses stage fresh ones in
// first occurrence order. On error the caller must call rollback_stage.
@(private)
stage_labels :: proc(st: ^State, labels: []Label, scale: [2]f64) -> Error {
	st.staged_n = 0
	st.spare_at = 0
	st.label_n = len(labels)
	for l, i in labels {
		key := key_of(l, scale)
		if idx := find_key(st, key); idx >= 0 {
			hook_count(.Hit)
			st.label_slot[i] = idx
			continue
		}
		hook_count(.Miss)
		idx, e := stage_miss(st, l, key, scale)
		if e != .None {
			return e
		}
		st.label_slot[i] = idx
	}
	return .None
}

// Drops only the new owners; the previously published cache is untouched.
@(private)
rollback_stage :: proc(st: ^State) {
	if st.staged_n == 0 {
		return
	}
	for i in 0 ..< st.staged_n {
		slot_free(st, st.staged[i])
	}
	st.staged_n = 0
	index_rebuild(st)
}

// After a successful encode: the unique slots of this call become the active list in
// first-use order, displaced owners are freed once and the unused tail is cleared.
@(private)
commit_stage :: proc(st: ^State) {
	st.txn += 1
	n := 0
	for i in 0 ..< st.label_n {
		s := st.label_slot[i]
		if st.slots[s].mark != st.txn {
			st.slots[s].mark = st.txn
			st.next[n] = s
			n += 1
		}
	}
	old := st.active_n
	evicted := false
	for i in 0 ..< old {
		a := st.active[i]
		if st.slots[a].mark != st.txn {
			slot_free(st, a)
			evicted = true
		}
	}
	for i in 0 ..< n {
		st.active[i] = st.next[i]
	}
	for i in n ..< old {
		st.active[i] = 0
	}
	st.active_n = n
	st.staged_n = 0
	if evicted {
		index_rebuild(st)
	}
}

// Ordered placements for the labels that survive: zero-area clips draw nothing.
@(private)
build_draws :: proc(st: ^State, labels: []Label) -> int {
	n := 0
	for l, i in labels {
		r, res := clip_rect(l.clip)
		if res != .Ok {
			continue
		}
		st.draws[n] = txt.Draw {
			sprite   = &st.slots[st.label_slot[i]].sprite,
			baseline = l.baseline,
			clip     = r,
		}
		n += 1
	}
	return n
}

// ---- draw ----------------------------------------------------------------------------------------------

// Encodes the scene into the borrowed frame. Acceptance means encoded: submission,
// presentation, completion and abandonment belong to the frame owner (window). Never retains
// the frame. On any error nothing is published and the caller must not submit the command.
// A first direct draw binds lazily and rolls back to unbound on failure; an adapter binding
// accepted at window init is preserved.
draw :: proc(p: ^Painter, frame: window.Frame, scene: Scene) -> Error {
	NS.scoped_autoreleasepool()
	f := frame
	req: Request
	if e := admit(p, scene, &f, &req); e != .None {
		return e
	}
	return execute_draw(req.st, f, scene, &req)
}

// The single composite encode shared by `draw` and `capture`: ordered draw records from the
// staged cache, then text.encode_composite into the caller's command and pass. Nothing is
// committed here; callers roll their staging back on any error.
@(private)
encode_scene :: proc(
	st: ^State,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	req: ^Request,
	labels: []Label,
) -> Error {
	nd := build_draws(st, labels)
	if hook_fire(.Encode) {
		return .Metal
	}
	te := txt.encode_composite(&st.tp, cmd, rpd, {req.lw, req.lh}, st.quads[:req.nquads], st.draws[:nd], req.clear, st.triangles[:req.ntriangles])
	if te != .None {
		return map_text_error(te)
	}
	hook_count(.Encode)
	return .None
}

@(private)
execute_draw :: proc(st: ^State, frame: window.Frame, scene: Scene, req: ^Request) -> (err: Error) {
	cold := st.mode == .Unbound
	if cold {
		if e := bind_draw(st, frame.renderer); e != .None {
			return e
		}
	}
	defer if err != .None && cold {
		unbind(st)
	}
	if e := stage_labels(st, scene.labels, req.scale); e != .None {
		rollback_stage(st)
		return e
	}
	if e := encode_scene(st, frame.command_buffer, frame.pass, req, scene.labels); e != .None {
		rollback_stage(st)
		return e
	}
	commit_stage(st)
	st.generation = scene.generation
	st.pixel_w, st.pixel_h = req.pw, req.ph
	return .None
}
