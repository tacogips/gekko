#+build darwin
package main

// Offscreen A/B benchmark: the standalone two-pass sequence (metal.encode_quads, then
// text.encode) against text.encode_composite on the same device, queue, targets, quads
// and uploaded sprites. No window or drawable. Build and run from the checkout root:
//
//   odin build text/bench -o:speed -out:.raven/composite-bench
//   .raven/composite-bench [--scale 1|2] [--quads N] [--draws N] [--pairs N] [--warmup N]
//
// Setup, readback and blits are excluded. Each sample is one command buffer: CPU encode
// time is measured around encoding only, then the buffer is committed and awaited (the
// wait lives only in this harness) and the GPU time is end minus start timestamps.
// Results are reported even when fusion is slower. Correctness is covered by
// composite_test.odin; this program does not read pixels back.

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import text ".."
import metal "../../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Mode :: enum {
	Two_Pass,
	Fused,
}

Sample :: struct {
	cpu_us:   f64, // encode only
	gpu_ms:   f64,
	complete: bool, // command buffer completed
	timed:    bool, // GPU timestamps were present and ordered
}

Config :: struct {
	scale:  int,
	quads:  int,
	draws:  int,
	pairs:  int,
	warmup: int,
}

LW :: 800.0
LH :: 600.0

run_sample :: proc(
	g: ^metal.Renderer,
	p: ^text.Painter,
	tex: ^MTL.Texture,
	mode: Mode,
	quads: []metal.Quad,
	draws: []text.Draw,
) -> (
	s: Sample,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.queue->commandBuffer()
	if cmd == nil {
		return
	}
	clear := MTL.ClearColor{0.12, 0.14, 0.18, 1}
	t0 := time.tick_now()
	switch mode {
	case .Two_Pass:
		ok, _ := metal.encode_quads(g, cmd, rpd, LW, LH, quads, clear)
		if !ok {
			return
		}
		if err := text.encode(p, cmd, tex, {LW, LH}, draws); err != .None {
			return
		}
	case .Fused:
		if err := text.encode_composite(p, cmd, rpd, {LW, LH}, quads, draws, clear); err != .None {
			return
		}
	}
	s.cpu_us = time.duration_microseconds(time.tick_diff(t0, time.tick_now()))
	cmd->commit()
	cmd->waitUntilCompleted()
	if cmd->status() != .Completed {
		return
	}
	s.complete = true
	start, end := f64(cmd->GPUStartTime()), f64(cmd->GPUEndTime())
	if start > 0 && end > start {
		s.timed = true
		s.gpu_ms = (end - start) * 1000
	}
	return
}

percentile :: proc(sorted: []f64, q: f64) -> f64 {
	if len(sorted) == 0 {
		return math.nan_f64()
	}
	i := int(math.ceil(q * f64(len(sorted)))) - 1
	return sorted[clamp(i, 0, len(sorted) - 1)]
}

report :: proc(name, unit: string, values: []f64) {
	if len(values) == 0 {
		fmt.printfln("  %-26s no valid samples", name)
		return
	}
	slice.sort(values)
	fmt.printfln(
		"  %-26s n=%d median=%.4f p95=%.4f min=%.4f max=%.4f %s",
		name,
		len(values),
		percentile(values, 0.5),
		percentile(values, 0.95),
		values[0],
		values[len(values) - 1],
		unit,
	)
}

parse_args :: proc(c: ^Config) -> bool {
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if i + 1 >= len(args) {
			fmt.eprintfln("missing value for %s", args[i])
			return false
		}
		v, ok := strconv.parse_int(args[i + 1])
		if !ok || v < 0 || (v == 0 && args[i] == "--pairs") {
			fmt.eprintfln("bad value for %s: %s", args[i], args[i + 1])
			return false
		}
		switch args[i] {
		case "--scale":
			if v != 1 && v != 2 {
				fmt.eprintln("--scale must be 1 or 2")
				return false
			}
			c.scale = v
		case "--quads":
			c.quads = v
		case "--draws":
			c.draws = v
		case "--pairs":
			c.pairs = v
		case "--warmup":
			c.warmup = v
		case:
			fmt.eprintfln("unknown option %s", args[i])
			return false
		}
		i += 1
	}
	return true
}

run :: proc() -> int {
	cfg := Config {
		scale  = 2,
		quads  = 255,
		draws  = 24,
		pairs  = 200,
		warmup = 30,
	}
	if !parse_args(&cfg) {
		return 2
	}

	r: metal.Renderer
	if err := metal.renderer_init(&r); err != "" {
		fmt.eprintfln("renderer_init: %s", err)
		delete(err)
		return 1
	}
	defer metal.renderer_destroy(&r)
	p: text.Painter
	if err := text.painter_init(&p, &r); err != .None {
		fmt.eprintfln("painter_init: %v %s", err, text.painter_detail(&p))
		return 1
	}
	defer text.painter_destroy(&p)

	W, H := int(LW) * cfg.scale, int(LH) * cfg.scale
	scale, sok := text.scale_for_target(LW, LH, W, H)
	if !sok {
		return 1
	}

	// Offscreen render target, private storage.
	tex: ^MTL.Texture
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex = r.device->newTextureWithDescriptor(td)
	}
	if tex == nil {
		fmt.eprintln("target allocation failed")
		return 1
	}
	defer tex->release()

	// Prebuilt sprites: three rasterized strings.
	Fixture :: struct {
		line:   text.Line,
		bitmap: text.Bitmap,
		sprite: text.Sprite,
	}
	fx: [3]Fixture
	specs := [3]struct {
		s:    string,
		size: f64,
		rgba: [4]f32,
	}{{"Fused pass", 28, {0.9, 0.2, 0.1, 0.8}}, {"Tile memory", 36, {0.1, 0.3, 0.9, 0.7}}, {"Composite", 24, {0.1, 0.8, 0.2, 0.6}}}
	made := 0
	defer for i in 0 ..< made {
		text.sprite_destroy(&fx[i].sprite)
		text.bitmap_destroy(&fx[i].bitmap)
		text.line_destroy(&fx[i].line)
	}
	for sp, i in specs {
		f := &fx[i]
		if err := text.line_init(&f.line, sp.s, "", sp.size); err != .None {
			fmt.eprintfln("line_init: %v", err)
			return 1
		}
		if err := text.rasterize(&f.bitmap, &f.line, sp.rgba, scale); err != .None {
			text.line_destroy(&f.line)
			fmt.eprintfln("rasterize: %v", err)
			return 1
		}
		if err := text.upload(&f.sprite, &p, &f.bitmap); err != .None {
			text.bitmap_destroy(&f.bitmap)
			text.line_destroy(&f.line)
			fmt.eprintfln("upload: %v", err)
			return 1
		}
		made += 1
	}

	full := metal.Rect{-1000, -1000, 4000, 4000}
	quads := make([]metal.Quad, cfg.quads)
	defer delete(quads)
	for &q, i in quads {
		q = metal.Quad {
			bounds = {f64(i * 37 % 500), f64(i * 23 % 400), 300, 200},
			clip = full,
			rgba = {f32(i % 5) / 4, f32(i % 3) / 2, f32(i % 7) / 6, 0.15 + f32(i % 4) / 10},
		}
	}
	draws := make([]text.Draw, cfg.draws)
	defer delete(draws)
	for &d, i in draws {
		d = text.Draw {
			sprite   = &fx[i % 3].sprite,
			baseline = {f64(i * 41 % 620) + 0.25, f64(i * 29 % 540) + 40.5},
			clip     = i % 4 == 3 ? metal.Rect{40, 40, 600, 480} : full,
		}
	}

	name: string
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		name = fmt.tprintf("%s", r.device->name()->odinString())
	}
	fmt.printfln("device: %s", name)
	fmt.printfln("target: %dx%d pixels, logical %.0fx%.0f, scale %dx", W, H, LW, LH, cfg.scale)
	fmt.printfln("inputs: %d quads, %d sprite draws; warmup %d pairs, measured %d pairs (AB/BA alternating)", len(quads), len(draws), cfg.warmup, cfg.pairs)

	visible_q, visible_d := 0, 0
	for quad in quads {
		if _, visible := metal.quad_pixel_box(quad, LW, LH, W, H); visible {visible_q += 1}
	}
	for draw in draws {
		_, visible, err := text.plan_draw(draw, LW, LH, W, H, scale)
		if err != .None {return 1}
		if visible {visible_d += 1}
	}
	fmt.printfln("visible: %d quads, %d sprite draws", visible_q, visible_d)
	total := cfg.warmup + cfg.pairs
	cpu: [Mode][dynamic]f64
	gpu: [Mode][dynamic]f64
	delta_gpu, delta_cpu: [dynamic]f64
	defer for m in Mode {
		delete(cpu[m])
		delete(gpu[m])
	}
	defer delete(delta_gpu)
	defer delete(delta_cpu)
	failed, untimed := 0, 0
	for i in 0 ..< total {
		order := [2]Mode{.Two_Pass, .Fused}
		if i % 2 == 1 {
			order = {.Fused, .Two_Pass}
		}
		res: [Mode]Sample
		for m in order {
			res[m] = run_sample(&r, &p, tex, m, quads, draws)
		}
		if i < cfg.warmup {
			continue
		}
		both := true
		for m in Mode {
			if !res[m].complete {
				failed += 1
				both = false
				continue
			}
			append(&cpu[m], res[m].cpu_us)
			if res[m].timed {
				append(&gpu[m], res[m].gpu_ms)
			} else {
				untimed += 1
				both = false
			}
		}
		if both {
			append(&delta_gpu, res[.Fused].gpu_ms - res[.Two_Pass].gpu_ms)
			append(&delta_cpu, res[.Fused].cpu_us - res[.Two_Pass].cpu_us)
		}
	}

	fmt.printfln("incomplete samples: %d; missing or invalid GPU timings: %d", failed, untimed)
	fmt.println("GPU time (end - start timestamps):")
	report("two-pass", "ms", gpu[.Two_Pass][:])
	report("fused composite", "ms", gpu[.Fused][:])
	report("paired delta fused - two", "ms", delta_gpu[:])
	fmt.println("CPU encode time (excludes commit and wait):")
	report("two-pass", "us", cpu[.Two_Pass][:])
	report("fused composite", "us", cpu[.Fused][:])
	report("paired delta fused - two", "us", delta_cpu[:])
	if failed > 0 || len(delta_gpu) == 0 {
		return 1
	}
	return 0
}

main :: proc() {
	os.exit(run())
}
