#+build darwin
package main

// Offscreen A/B benchmark comparing split multi-pass rendering (closing and reopening
// host render passes around `text.encode` for each sprite span) against a single
// host-owned MTLRenderCommandEncoder using `text.validate_pass_descriptor`,
// `text.validate_draws` and `text.emit_draws` alongside `paths.emit_paths` and
// `metal.emit_quads`.
//
// Build and run from the checkout root:
//   odin build text/bench_interleave -vet -o:speed -out:"$(bin/raven home)/interleave-bench"
//   env MTL_DEBUG_LAYER=0 "$(bin/raven home)/interleave-bench" [--scale 1|2|both] [--case all|<name>]
//                                                 [--warmup N] [--pairs N]
//
// Defaults: --scale both --case all --warmup 30 --pairs 120
//
// Prebuilt resources and pixel readback parity verification run outside timing.
// Timing uses AB/BA alternating pairs on the same device, queue, target and uploaded
// textures, one command buffer per frame, no readback blit during timing.
// CPU time is monotonic time from frame validation through final endEncoding() (ms).
// GPU time is completed command buffer GPUEndTime - GPUStartTime (ms); absent,
// nonfinite or unordered timestamps are flagged and never replaced with wall time.

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import text ".."
import metal "../../metal"
import paths "../../paths"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

LW :: 800.0
LH :: 600.0
FULL_CLIP :: metal.Rect{-1000, -1000, 4000, 4000}

Route :: enum {
	Split,
	Shared,
}

Span_Kind :: enum {
	Paths,
	Quads,
	Sprites,
}

Span :: struct {
	kind:  Span_Kind,
	start: int,
	count: int,
}

Frame :: struct {
	spans:        []Span,
	path_draws:   []paths.Draw,
	quads:        []metal.Quad,
	sprite_draws: []text.Draw,
}

Pass_Counts :: struct {
	passes:       u64,
	path_draws:   u64,
	quad_vis:     u64,
	sprite_draws: u64,
	sprite_up:    u64,
}

Sample :: struct {
	cpu_ms:   f64,
	gpu_ms:   f64,
	passes:   u64,
	complete: bool,
	timed:    bool,
	bad_ts:   bool,
}

Case_Id :: enum {
	Alt_Singleton_16,
	Alt_Singleton_32,
	Alt_Multi_8x8,
	Overflow_257,
	Sprite_Only_64,
	Empty_Clear,
}

case_name :: proc(c: Case_Id) -> string {
	switch c {
	case .Alt_Singleton_16: return "alt-singleton-16"
	case .Alt_Singleton_32: return "alt-singleton-32"
	case .Alt_Multi_8x8:    return "alt-multi-8x8"
	case .Overflow_257:     return "overflow-257"
	case .Sprite_Only_64:   return "sprite-only-64"
	case .Empty_Clear:      return "empty-clear"
	}
	return "unknown"
}

Config :: struct {
	scale_mode: int, // 0 = both (1 and 2), 1 = 1x, 2 = 2x
	case_filter: string, // "all" or case_name
	warmup:     int,
	pairs:      int,
}

Host :: struct {
	renderer:     metal.Renderer,
	text_painter: text.Painter,
	path_painter: paths.Painter,
}

range_valid :: proc(start, count, total: int) -> bool {
	return start >= 0 && count >= 0 && start <= total && count <= total - start
}

encode_shared :: proc(
	h: ^Host,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: ^MTL.Texture,
	lsize: [2]f64,
	frame: Frame,
	clear: MTL.ClearColor,
	counts: ^Pass_Counts,
) -> bool {
	if text.validate_pass_descriptor(&h.text_painter, cmd, rpd, target, lsize, true, clear) != .None {
		return false
	}
	w, h_px := int(target->width()), int(target->height())
	ptarget := paths.Target{logical = lsize, pixels = {w, h_px}}

	// Full-frame preflight scan before opening any pass (included in CPU time).
	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			if !range_valid(sp.start, sp.count, len(frame.path_draws)) {return false}
			if paths.validate_draws(&h.path_painter, ptarget, frame.path_draws[sp.start:sp.start + sp.count]) != .None {
				return false
			}
		case .Quads:
			if !range_valid(sp.start, sp.count, len(frame.quads)) {return false}
		case .Sprites:
			if !range_valid(sp.start, sp.count, len(frame.sprite_draws)) {return false}
			if text.validate_draws(&h.text_painter, target, lsize, frame.sprite_draws[sp.start:sp.start + sp.count]) != .None {
				return false
			}
		}
	}

	att := rpd->colorAttachments()->object(0)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(clear)
	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {return false}
	defer enc->endEncoding()

	if counts != nil {counts.passes += 1}
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h_px), 0, 1})
	enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h_px)})

	pstats: paths.Path_Stats
	qstats: metal.Encode_Stats
	sstats: text.Sprite_Stats
	p_ptr := &pstats if counts != nil else nil
	q_ptr := &qstats if counts != nil else nil
	s_ptr := &sstats if counts != nil else nil

	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			if paths.emit_paths(&h.path_painter, enc, ptarget, frame.path_draws[sp.start:sp.start + sp.count], p_ptr) != .None {
				return false
			}
		case .Quads:
			metal.emit_quads(&h.renderer, enc, lsize, {w, h_px}, frame.quads[sp.start:sp.start + sp.count], q_ptr)
		case .Sprites:
			if text.emit_draws(&h.text_painter, enc, target, lsize, frame.sprite_draws[sp.start:sp.start + sp.count], s_ptr) != .None {
				return false
			}
		}
	}
	if counts != nil {
		counts.path_draws += pstats.draws
		counts.quad_vis += qstats.visible
		counts.sprite_draws += sstats.draws
		counts.sprite_up += sstats.uploads
	}
	return true
}

encode_split :: proc(
	h: ^Host,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: ^MTL.Texture,
	lsize: [2]f64,
	frame: Frame,
	clear: MTL.ClearColor,
	counts: ^Pass_Counts,
) -> bool {
	if text.validate_pass_descriptor(&h.text_painter, cmd, rpd, target, lsize, true, clear) != .None {
		return false
	}
	w, h_px := int(target->width()), int(target->height())
	ptarget := paths.Target{logical = lsize, pixels = {w, h_px}}

	att := rpd->colorAttachments()->object(0)
	open_pass :: proc(
		cmd: ^MTL.CommandBuffer,
		rpd: ^MTL.RenderPassDescriptor,
		att: ^MTL.RenderPassColorAttachmentDescriptor,
		w, h_px: int,
		do_clear: bool,
		clear: MTL.ClearColor,
		counts: ^Pass_Counts,
	) -> ^MTL.RenderCommandEncoder {
		att->setLoadAction(.Clear if do_clear else .Load)
		att->setStoreAction(.Store)
		if do_clear {att->setClearColor(clear)}
		e := cmd->renderCommandEncoderWithDescriptor(rpd)
		if e == nil {return nil}
		if counts != nil {counts.passes += 1}
		e->setViewport(MTL.Viewport{0, 0, f64(w), f64(h_px), 0, 1})
		e->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h_px)})
		return e
	}

	enc := open_pass(cmd, rpd, att, w, h_px, true, clear, counts)
	if enc == nil {return false}

	pstats: paths.Path_Stats
	qstats: metal.Encode_Stats
	p_ptr := &pstats if counts != nil else nil
	q_ptr := &qstats if counts != nil else nil

	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			if !range_valid(sp.start, sp.count, len(frame.path_draws)) {
				if enc != nil {enc->endEncoding()}
				return false
			}
			if sp.count == 0 {continue}
			if enc == nil {
				enc = open_pass(cmd, rpd, att, w, h_px, false, clear, counts)
				if enc == nil {return false}
			}
			if paths.emit_paths(&h.path_painter, enc, ptarget, frame.path_draws[sp.start:sp.start + sp.count], p_ptr) != .None {
				enc->endEncoding()
				return false
			}
		case .Quads:
			if !range_valid(sp.start, sp.count, len(frame.quads)) {
				if enc != nil {enc->endEncoding()}
				return false
			}
			if sp.count == 0 {continue}
			if enc == nil {
				enc = open_pass(cmd, rpd, att, w, h_px, false, clear, counts)
				if enc == nil {return false}
			}
			metal.emit_quads(&h.renderer, enc, lsize, {w, h_px}, frame.quads[sp.start:sp.start + sp.count], q_ptr)
		case .Sprites:
			if !range_valid(sp.start, sp.count, len(frame.sprite_draws)) {
				if enc != nil {enc->endEncoding()}
				return false
			}
			if enc != nil {
				enc->endEncoding()
				enc = nil
			}
			before := h.text_painter.encode_passes
			if text.encode(&h.text_painter, cmd, target, lsize, frame.sprite_draws[sp.start:sp.start + sp.count]) != .None {
				return false
			}
			if counts != nil {
				counts.passes += h.text_painter.encode_passes - before
			}
		}
	}
	if enc != nil {
		enc->endEncoding()
	}
	if counts != nil {
		counts.path_draws += pstats.draws
		counts.quad_vis += qstats.visible
	}
	return true
}

align256 :: proc(v: int) -> int {
	return (v + 255) / 256 * 256
}

verify_bgra_parity :: proc(
	h: ^Host,
	ta, tb: ^MTL.Texture,
	w, h_px: int,
	lsize: [2]f64,
	frame: Frame,
	clear: MTL.ClearColor,
	expect_nonblank: bool,
) -> (
	split_counts: Pass_Counts,
	shared_counts: Pass_Counts,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	stride := align256(4 * w)
	buf_a := h.renderer.device->newBufferWithLength(NS.UInteger(stride * h_px), MTL.ResourceOptions{})
	buf_b := h.renderer.device->newBufferWithLength(NS.UInteger(stride * h_px), MTL.ResourceOptions{})
	defer if buf_a != nil {buf_a->release()}
	defer if buf_b != nil {buf_b->release()}
	if buf_a == nil || buf_b == nil {
		fmt.eprintln("  verify: readback buffer allocation failed")
		return
	}

	run_and_blit :: proc(
		h: ^Host,
		tex: ^MTL.Texture,
		buf: ^MTL.Buffer,
		w, h_px, stride: int,
		lsize: [2]f64,
		frame: Frame,
		clear: MTL.ClearColor,
		route: Route,
		counts: ^Pass_Counts,
	) -> bool {
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd->colorAttachments()->object(0)->setTexture(tex)
		cmd := h.renderer.queue->commandBuffer()
		if cmd == nil {return false}
		enc_ok: bool
		switch route {
		case .Split:
			enc_ok = encode_split(h, cmd, rpd, tex, lsize, frame, clear, counts)
		case .Shared:
			enc_ok = encode_shared(h, cmd, rpd, tex, lsize, frame, clear, counts)
		}
		if !enc_ok {return false}
		blit := cmd->blitCommandEncoder()
		if blit == nil {return false}
		blit->copyFromTexture(
			tex, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(w), NS.UInteger(h_px), 1},
			buf, 0, NS.UInteger(stride), NS.UInteger(stride * h_px),
		)
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		return cmd->status() == .Completed
	}

	if !run_and_blit(h, ta, buf_a, w, h_px, stride, lsize, frame, clear, .Split, &split_counts) {
		fmt.eprintln("  verify: split execution failed")
		return
	}
	if !run_and_blit(h, tb, buf_b, w, h_px, stride, lsize, frame, clear, .Shared, &shared_counts) {
		fmt.eprintln("  verify: shared execution failed")
		return
	}

	sa := ([^]byte)(buf_a->contents())[:stride * h_px]
	sb := ([^]byte)(buf_b->contents())[:stride * h_px]
	mismatches, max_delta := 0, 0
	first_x, first_y, first_ch := -1, -1, -1
	first_a, first_b: byte
	non_clear_px := 0
	clear_bgra := [4]byte{
		byte(math.round(clear.blue * 255)),
		byte(math.round(clear.green * 255)),
		byte(math.round(clear.red * 255)),
		byte(math.round(clear.alpha * 255)),
	}
	for y in 0 ..< h_px {
		row := y * stride
		for x in 0 ..< w {
			o := row + x * 4
			if sb[o] != clear_bgra[0] || sb[o + 1] != clear_bgra[1] ||
			   sb[o + 2] != clear_bgra[2] || sb[o + 3] != clear_bgra[3] {
				non_clear_px += 1
			}
			for ch in 0 ..< 4 {
				da := sa[o + ch]
				db := sb[o + ch]
				if da != db {
					if mismatches == 0 {
						first_x, first_y, first_ch = x, y, ch
						first_a, first_b = da, db
					}
					mismatches += 1
					max_delta = max(max_delta, abs(int(da) - int(db)))
				}
			}
		}
	}
	if mismatches > 0 {
		ch_names := [4]string{"B", "G", "R", "A"}
		fmt.eprintfln(
			"  verify: [BGRA=FAIL] %d bytes differ; first (%d,%d) %s split=%d shared=%d max_delta=%d",
			mismatches, first_x, first_y, ch_names[first_ch], first_a, first_b, max_delta,
		)
		return
	}
	if expect_nonblank && non_clear_px == 0 {
		fmt.eprintln("  verify: [BGRA=FAIL] rendered image is unexpectedly blank")
		return
	}
	if !expect_nonblank && non_clear_px != 0 {
		fmt.eprintfln("  verify: [BGRA=FAIL] empty clear image had %d non-clear pixels", non_clear_px)
		return
	}
	return split_counts, shared_counts, true
}

run_timed_sample :: proc(
	h: ^Host,
	tex: ^MTL.Texture,
	lsize: [2]f64,
	frame: Frame,
	clear: MTL.ClearColor,
	route: Route,
) -> (
	s: Sample,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := h.renderer.queue->commandBuffer()
	if cmd == nil {return}

	counts: Pass_Counts
	t0 := time.tick_now()
	enc_ok: bool
	switch route {
	case .Split:
		enc_ok = encode_split(h, cmd, rpd, tex, lsize, frame, clear, &counts)
	case .Shared:
		enc_ok = encode_shared(h, cmd, rpd, tex, lsize, frame, clear, &counts)
	}
	t1 := time.tick_now()
	if !enc_ok {return}

	s.cpu_ms = time.duration_milliseconds(time.tick_diff(t0, t1))
	s.passes = counts.passes
	cmd->commit()
	cmd->waitUntilCompleted()
	if cmd->status() != .Completed {return}
	s.complete = true

	g0 := f64(cmd->GPUStartTime())
	g1 := f64(cmd->GPUEndTime())
	if !math.is_nan(g0) && !math.is_inf(g0) && !math.is_nan(g1) && !math.is_inf(g1) && g0 > 0 && g1 > g0 {
		s.timed = true
		s.gpu_ms = (g1 - g0) * 1000.0
	} else {
		s.bad_ts = true
	}
	return
}

percentile :: proc(sorted: []f64, q: f64) -> f64 {
	if len(sorted) == 0 {return math.nan_f64()}
	i := int(math.ceil(q * f64(len(sorted)))) - 1
	return sorted[clamp(i, 0, len(sorted) - 1)]
}

Fixture :: struct {
	line:   text.Line,
	bitmap: text.Bitmap,
	sprite: text.Sprite,
}

build_case_frame :: proc(
	cid: Case_Id,
	fx: []Fixture,
	preps: []paths.Prepared,
) -> (
	spans: [dynamic]Span,
	pdraws: [dynamic]paths.Draw,
	quads: [dynamic]metal.Quad,
	sdraws: [dynamic]text.Draw,
	expect_nonblank: bool,
) {
	pane := metal.Rect{36, 36, 680, 510}
	switch cid {
	case .Alt_Singleton_16, .Alt_Singleton_32:
		n := 16 if cid == .Alt_Singleton_16 else 32
		expect_nonblank = true
		for i in 0 ..< n {
			// Alternating path/quad host span before each singleton sprite span (Bukko pattern).
			if i % 2 == 0 {
				p_start := len(pdraws)
				append(&pdraws, paths.Draw{
					prepared = &preps[i % len(preps)],
					clip     = FULL_CLIP,
					color    = {0.2 + 0.6 * f32(i % 4) / 3, 0.3 + 0.5 * f32(i % 3) / 2, 0.8 - 0.5 * f32(i % 5) / 4, 0.55},
				})
				append(&spans, Span{kind = .Paths, start = p_start, count = 1})
			} else {
				q_start := len(quads)
				append(&quads, metal.Quad{
					bounds = {f64(24 + (i * 43) % 520), f64(24 + (i * 31) % 400), 210, 120},
					clip   = FULL_CLIP,
					rgba   = {0.8 - 0.5 * f32(i % 4) / 3, 0.25 + 0.5 * f32(i % 3) / 2, 0.35 + 0.5 * f32(i % 5) / 4, 0.45},
				})
				append(&spans, Span{kind = .Quads, start = q_start, count = 1})
			}
			s_start := len(sdraws)
			append(&sdraws, text.Draw{
				sprite   = &fx[i % len(fx)].sprite,
				baseline = {48.25 + f64((i * 37) % 540), 56.5 + f64((i * 23) % 480)},
				clip     = pane if i % 4 == 3 else FULL_CLIP,
			})
			append(&spans, Span{kind = .Sprites, start = s_start, count = 1})
		}
		// Trailing nonempty host span so split has 2N+1 passes.
		q_start := len(quads)
		append(&quads, metal.Quad{bounds = {620, 480, 140, 80}, clip = FULL_CLIP, rgba = {0.15, 0.75, 0.35, 0.8}})
		append(&spans, Span{kind = .Quads, start = q_start, count = 1})

	case .Alt_Multi_8x8:
		expect_nonblank = true
		for g in 0 ..< 8 {
			if g % 2 == 0 {
				p_start := len(pdraws)
				for k in 0 ..< 2 {
					append(&pdraws, paths.Draw{
						prepared = &preps[(g * 2 + k) % len(preps)],
						clip     = FULL_CLIP,
						color    = {0.25 + 0.5 * f32((g + k) % 3) / 2, 0.4, 0.75, 0.5},
					})
				}
				append(&spans, Span{kind = .Paths, start = p_start, count = 2})
			} else {
				q_start := len(quads)
				for k in 0 ..< 4 {
					append(&quads, metal.Quad{
						bounds = {f64(20 + ((g * 4 + k) * 53) % 540), f64(20 + ((g * 4 + k) * 37) % 420), 180, 90},
						clip   = FULL_CLIP,
						rgba   = {0.75, 0.35 + 0.4 * f32(k % 3) / 2, 0.25, 0.35},
					})
				}
				append(&spans, Span{kind = .Quads, start = q_start, count = 4})
			}
			s_start := len(sdraws)
			for j in 0 ..< 8 {
				idx := g * 8 + j
				append(&sdraws, text.Draw{
					sprite   = &fx[idx % len(fx)].sprite,
					baseline = {44.25 + f64((idx * 41) % 520), 54.5 + f64((idx * 29) % 480)},
					clip     = pane if j % 4 == 3 else FULL_CLIP,
				})
			}
			append(&spans, Span{kind = .Sprites, start = s_start, count = 8})
		}
		q_start := len(quads)
		append(&quads, metal.Quad{bounds = {640, 500, 120, 70}, clip = FULL_CLIP, rgba = {0.2, 0.8, 0.4, 0.75}})
		append(&spans, Span{kind = .Quads, start = q_start, count = 1})

	case .Overflow_257:
		expect_nonblank = true
		p_start := len(pdraws)
		append(&pdraws, paths.Draw{prepared = &preps[0], clip = FULL_CLIP, color = {0.25, 0.45, 0.85, 0.5}})
		append(&spans, Span{kind = .Paths, start = p_start, count = 1})

		s_start := len(sdraws)
		for i in 0 ..< 257 {
			append(&sdraws, text.Draw{
				sprite   = &fx[i % len(fx)].sprite,
				baseline = {40.25 + f64((i * 47) % 560), 52.5 + f64((i * 19) % 500)},
				clip     = pane if i % 5 == 4 else FULL_CLIP,
			})
		}
		append(&spans, Span{kind = .Sprites, start = s_start, count = 257})

		q_start := len(quads)
		for k in 0 ..< 8 {
			append(&quads, metal.Quad{
				bounds = {f64(30 + k * 70), f64(40 + (k % 3) * 140), 160, 100},
				clip   = FULL_CLIP,
				rgba   = {0.85, 0.35, 0.2, 0.3},
			})
		}
		append(&spans, Span{kind = .Quads, start = q_start, count = 8})

		s2_start := len(sdraws)
		for i in 0 ..< 16 {
			append(&sdraws, text.Draw{
				sprite   = &fx[(i + 3) % len(fx)].sprite,
				baseline = {60.5 + f64((i * 31) % 520), 80.25 + f64((i * 29) % 440)},
				clip     = FULL_CLIP,
			})
		}
		append(&spans, Span{kind = .Sprites, start = s2_start, count = 16})

		p2_start := len(pdraws)
		append(&pdraws, paths.Draw{prepared = &preps[1], clip = FULL_CLIP, color = {0.15, 0.8, 0.4, 0.6}})
		append(&spans, Span{kind = .Paths, start = p2_start, count = 1})

	case .Sprite_Only_64:
		expect_nonblank = true
		for i in 0 ..< 64 {
			append(&sdraws, text.Draw{
				sprite   = &fx[i % len(fx)].sprite,
				baseline = {44.25 + f64((i * 41) % 540), 56.5 + f64((i * 23) % 480)},
				clip     = pane if i % 4 == 3 else FULL_CLIP,
			})
		}
		append(&spans, Span{kind = .Sprites, start = 0, count = 64})

	case .Empty_Clear:
		expect_nonblank = false
	}
	return
}

parse_args :: proc(cfg: ^Config) -> bool {
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if i + 1 >= len(args) {
			fmt.eprintfln("missing value for %s", args[i])
			return false
		}
		switch args[i] {
		case "--scale":
			switch args[i + 1] {
			case "both": cfg.scale_mode = 0
			case "1":    cfg.scale_mode = 1
			case "2":    cfg.scale_mode = 2
			case:
				fmt.eprintfln("bad --scale: %s (use 1, 2, or both)", args[i + 1])
				return false
			}
		case "--case":
			cfg.case_filter = args[i + 1]
		case "--warmup":
			v, ok := strconv.parse_int(args[i + 1])
			if !ok || v < 0 {
				fmt.eprintfln("bad --warmup: %s", args[i + 1])
				return false
			}
			cfg.warmup = v
		case "--pairs":
			v, ok := strconv.parse_int(args[i + 1])
			if !ok || v <= 0 {
				fmt.eprintfln("bad --pairs: %s", args[i + 1])
				return false
			}
			cfg.pairs = v
		case:
			fmt.eprintfln("unknown option: %s", args[i])
			return false
		}
		i += 1
	}
	return true
}

run :: proc() -> int {
	cfg := Config {
		scale_mode  = 0,
		case_filter = "all",
		warmup      = 30,
		pairs       = 120,
	}
	if !parse_args(&cfg) {return 2}

	h: Host
	if status, err := metal.renderer_init_checked(&h.renderer); status != .Ready {
		fmt.eprintfln("renderer_init: %s", err)
		delete(err)
		return 1
	}
	defer metal.renderer_destroy(&h.renderer)
	if err := text.painter_init(&h.text_painter, &h.renderer); err != .None {
		fmt.eprintfln("text.painter_init: %v %s", err, text.painter_detail(&h.text_painter))
		return 1
	}
	defer text.painter_destroy(&h.text_painter)
	if err := paths.painter_init(&h.path_painter, &h.renderer); err != .None {
		fmt.eprintfln("paths.painter_init: %v %s", err, paths.painter_detail(&h.path_painter))
		return 1
	}
	defer paths.painter_destroy(&h.path_painter)

	dev_name: string
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		dev_name = fmt.tprintf("%s", h.renderer.device->name()->odinString())
	}
	fmt.printfln("device: %s", dev_name)
	fmt.printfln("logical: %.0fx%.0f, warmup=%d pairs, measured=%d pairs (AB/BA alternating), case=%s", LW, LH, cfg.warmup, cfg.pairs, cfg.case_filter)

	scales_all := [2]int{1, 2}
	scales := scales_all[:]
	if cfg.scale_mode == 1 {scales = scales_all[0:1]}
	if cfg.scale_mode == 2 {scales = scales_all[1:2]}

	cases := [?]Case_Id{
		.Alt_Singleton_16,
		.Alt_Singleton_32,
		.Alt_Multi_8x8,
		.Overflow_257,
		.Sprite_Only_64,
		.Empty_Clear,
	}

	clear := MTL.ClearColor{0.12, 0.14, 0.18, 1}
	lsize := [2]f64{LW, LH}
	any_ran := false

	for factor in scales {
		W, H := int(LW) * factor, int(LH) * factor
		scale, sok := text.scale_for_target(LW, LH, W, H)
		if !sok {return 1}

		ta, tb: ^MTL.Texture
		{
			pool := NS.AutoreleasePool.alloc()->init()
			defer pool->drain()
			td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
			td->setUsage({.RenderTarget})
			td->setStorageMode(.Private)
			ta = h.renderer.device->newTextureWithDescriptor(td)
			tb = h.renderer.device->newTextureWithDescriptor(td)
		}
		if ta == nil || tb == nil {
			if ta != nil {ta->release()}
			if tb != nil {tb->release()}
			fmt.eprintln("target texture allocation failed")
			return 1
		}
		defer ta->release()
		defer tb->release()

		// Prebuild 16 distinct sprites for this scale.
		NUM_FX :: 16
		fx: [NUM_FX]Fixture
		made_fx := 0
		defer for i in 0 ..< made_fx {
			text.sprite_destroy(&fx[i].sprite)
			text.bitmap_destroy(&fx[i].bitmap)
			text.line_destroy(&fx[i].line)
		}
		for i in 0 ..< NUM_FX {
			s := fmt.tprintf("Span %02d: label %d", i, (i * 17) % 97)
			sizes := [4]f64{16, 18, 20, 24}
			rgba := [4]f32{
				0.2 + 0.7 * f32(i % 5) / 4,
				0.2 + 0.7 * f32(i % 3) / 2,
				0.2 + 0.7 * f32(i % 7) / 6,
				0.8,
			}
			if err := text.line_init(&fx[i].line, s, "", sizes[i % 4]); err != .None {
				fmt.eprintfln("line_init: %v", err)
				return 1
			}
			if err := text.rasterize(&fx[i].bitmap, &fx[i].line, rgba, scale); err != .None {
				text.line_destroy(&fx[i].line)
				fmt.eprintfln("rasterize: %v", err)
				return 1
			}
			if err := text.upload(&fx[i].sprite, &h.text_painter, &fx[i].bitmap); err != .None {
				text.bitmap_destroy(&fx[i].bitmap)
				text.line_destroy(&fx[i].line)
				fmt.eprintfln("upload: %v", err)
				return 1
			}
			made_fx += 1
		}

		// Prebuild 4 prepared vector paths (filled & stroked rounded/polygon shapes).
		ptarget := paths.Target{logical = lsize, pixels = {W, H}}
		NUM_PREPS :: 4
		preps: [NUM_PREPS]paths.Prepared
		made_preps := 0
		defer for i in 0 ..< made_preps {
			paths.prepared_destroy(&preps[i])
		}
		for i in 0 ..< NUM_PREPS {
			x0 := 60.0 + f64(i * 110)
			y0 := 50.0 + f64((i % 2) * 140)
			cmds := [?]paths.Command {
				{verb = .Move, p = {{x0, y0}, {}, {}}},
				{verb = .Line, p = {{x0 + 220, y0 + 20}, {}, {}}},
				{verb = .Quadratic, p = {{x0 + 260, y0 + 110}, {x0 + 180, y0 + 170}, {}}},
				{verb = .Line, p = {{x0 - 20, y0 + 140}, {}, {}}},
				{verb = .Close},
			}
			style: paths.Style = paths.fill_style(.Nonzero) if i % 2 == 0 else paths.stroke_style(3.0)
			if err := paths.prepare(&h.path_painter, ptarget, cmds[:], style, &preps[i]); err != .None {
				fmt.eprintfln("paths.prepare: %v", err)
				return 1
			}
			made_preps += 1
		}

		fmt.printfln("\n=== scale %dx (%dx%d pixels) ===", factor, W, H)

		for cid in cases {
			cname := case_name(cid)
			if cfg.case_filter != "all" && cfg.case_filter != cname {
				continue
			}
			any_ran = true

			spans, pdraws, quads, sdraws, expect_nonblank := build_case_frame(cid, fx[:], preps[:])
			defer delete(spans)
			defer delete(pdraws)
			defer delete(quads)
			defer delete(sdraws)
			frame := Frame{spans = spans[:], path_draws = pdraws[:], quads = quads[:], sprite_draws = sdraws[:]}

			// 1. Pre-timing readback verification and exact pass/draw/upload counting.
			split_c, shared_c, vok := verify_bgra_parity(&h, ta, tb, W, H, lsize, frame, clear, expect_nonblank)
			if !vok {
				fmt.eprintfln("case %s (%dx) failed BGRA verification", cname, factor)
				return 1
			}

			// 2. Timed AB/BA loop on `ta` with zero readback blits.
			total := cfg.warmup + cfg.pairs
			cpu: [Route][dynamic]f64
			gpu: [Route][dynamic]f64
			d_cpu, d_gpu: [dynamic]f64
			defer for rt in Route {
				delete(cpu[rt])
				delete(gpu[rt])
			}
			defer delete(d_cpu)
			defer delete(d_gpu)

			failed, bad_ts := 0, 0
			obs_split_passes, obs_shared_passes: u64 = 0, 0
			pass_mismatch := 0

			for i in 0 ..< total {
				order := [2]Route{.Split, .Shared}
				if i % 2 == 1 {
					order = {.Shared, .Split}
				}
				res: [Route]Sample
				for rt in order {
					res[rt] = run_timed_sample(&h, ta, lsize, frame, clear, rt)
				}
				if i < cfg.warmup {continue}

				both_ok := true
				for rt in Route {
					if !res[rt].complete {
						failed += 1
						both_ok = false
						continue
					}
					append(&cpu[rt], res[rt].cpu_ms)
					if res[rt].timed {
						append(&gpu[rt], res[rt].gpu_ms)
					} else {
						bad_ts += 1
						both_ok = false
					}
				}
				if res[.Split].complete && res[.Shared].complete {
					if obs_split_passes == 0 && obs_shared_passes == 0 {
						obs_split_passes = res[.Split].passes
						obs_shared_passes = res[.Shared].passes
					} else if res[.Split].passes != obs_split_passes || res[.Shared].passes != obs_shared_passes {
						pass_mismatch += 1
					}
				}
				if both_ok {
					append(&d_cpu, res[.Shared].cpu_ms - res[.Split].cpu_ms)
					append(&d_gpu, res[.Shared].gpu_ms - res[.Split].gpu_ms)
				}
			}

			slice.sort(cpu[.Split][:])
			slice.sort(cpu[.Shared][:])
			slice.sort(d_cpu[:])
			slice.sort(gpu[.Split][:])
			slice.sort(gpu[.Shared][:])
			slice.sort(d_gpu[:])

			c_sp_med := percentile(cpu[.Split][:], 0.5)
			c_sp_p95 := percentile(cpu[.Split][:], 0.95)
			c_sh_med := percentile(cpu[.Shared][:], 0.5)
			c_sh_p95 := percentile(cpu[.Shared][:], 0.95)
			c_dl_med := percentile(d_cpu[:], 0.5)
			c_dl_p95 := percentile(d_cpu[:], 0.95)
			c_pct := (c_dl_med / c_sp_med * 100.0) if c_sp_med > 0 else 0

			g_sp_med := percentile(gpu[.Split][:], 0.5)
			g_sp_p95 := percentile(gpu[.Split][:], 0.95)
			g_sh_med := percentile(gpu[.Shared][:], 0.5)
			g_sh_p95 := percentile(gpu[.Shared][:], 0.95)
			g_dl_med := percentile(d_gpu[:], 0.5)
			g_dl_p95 := percentile(d_gpu[:], 0.95)
			g_pct := (g_dl_med / g_sp_med * 100.0) if g_sp_med > 0 else 0

			fmt.printfln(
				"case=%-16s [BGRA=OK] passes(split/shared)=%d/%d draws(p/q/s)=%d/%d/%d uploads=%d pairs=%d fail=%d bad_ts=%d",
				cname,
				split_c.passes,
				shared_c.passes,
				shared_c.path_draws,
				shared_c.quad_vis,
				shared_c.sprite_draws,
				shared_c.sprite_up,
				len(d_gpu),
				failed,
				bad_ts,
			)
			fmt.printfln(
				"  CPU(ms): split med=%.4f p95=%.4f | shared med=%.4f p95=%.4f | delta(sh-sp) med=%+.4f (%+.1f%%) p95=%+.4f",
				c_sp_med, c_sp_p95, c_sh_med, c_sh_p95, c_dl_med, c_pct, c_dl_p95,
			)
			fmt.printfln(
				"  GPU(ms): split med=%.4f p95=%.4f | shared med=%.4f p95=%.4f | delta(sh-sp) med=%+.4f (%+.1f%%) p95=%+.4f",
				g_sp_med, g_sp_p95, g_sh_med, g_sh_p95, g_dl_med, g_pct, g_dl_p95,
			)
			if failed > 0 || bad_ts > 0 || pass_mismatch > 0 || len(d_gpu) != cfg.pairs ||
			   obs_split_passes != split_c.passes || obs_shared_passes != shared_c.passes {
				fmt.eprintfln(
					"  ERROR: incomplete/untimed/pass mismatch (fail=%d bad_ts=%d pass_mismatch=%d obs=%d/%d)",
					failed, bad_ts, pass_mismatch, obs_split_passes, obs_shared_passes,
				)
				return 1
			}
		}
	}

	if !any_ran {
		fmt.eprintfln("no matching case for --case %s", cfg.case_filter)
		return 2
	}
	return 0
}

main :: proc() {
	os.exit(run())
}
