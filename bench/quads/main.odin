#+build darwin
package main

import "core:fmt"
import "core:time"
import "core:slice"
import m "../../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import old "baseline:metal"
W :: 1600
H :: 1200
SAMPLES :: 61
WARMUP :: 10
PAIRED :: #config(GEKKO_PAIRED_QUADS, false)

// The baseline is compiled from Git in a separate collection. Both encoders
// use one Metal queue and render target. Reverse submission order each pair.
run :: proc(r: ^m.Renderer, prev: ^old.Renderer, tex: ^MTL.Texture, quads: []m.Quad, scene := "solid") {
	legacy := make([]old.Quad, len(quads))
	defer delete(legacy)
	for q, i in quads {
		legacy[i] = {old.Rect(q.bounds), old.Rect(q.clip), q.rgba}
	}
	cpu, gpu: [2][SAMPLES]f64
	stats: m.Encode_Stats
	visible := 0
	when PAIRED {
		for q in legacy {
			if _, ok := old.quad_pixel_box(q, W, H, W, H); ok {
				visible += 1
			}
		}
	} else {
		visible = len(quads)
	}
	pixels: [2]^MTL.Buffer
	defer for buf in pixels {if buf != nil {buf->release()}}
	for i in -WARMUP ..= SAMPLES {
		for j in 0 ..< 2 {
			NS.scoped_autoreleasepool()
			mode := (i + WARMUP + j) % 2
			pass := MTL.RenderPassDescriptor.renderPassDescriptor()
			pass->colorAttachments()->object(0)->setTexture(tex)
			cmd := r.queue->commandBuffer()
			ok: bool
			err: string
			start := time.tick_now()
			if mode == 0 {
				ok, err = old.encode_quads(prev, cmd, pass, W, H, legacy)
			} else if i == SAMPLES {
				ok, err = m.encode_quads_stats(r, cmd, pass, W, H, quads, &stats)
			} else {
				ok, err = m.encode_quads(r, cmd, pass, W, H, quads)
			}
			elapsed := time.tick_since(start)
			ensure(ok, err)
			if i == SAMPLES {
				buf := r.device->newBufferWithLength(W*H*4, {})
				ensure(buf != nil)
				pixels[mode] = buf
				blit := cmd->blitCommandEncoder()
				blit->copyFromTexture(tex, 0, 0, {0,0,0}, {W,H,1}, buf, 0, W*4, W*H*4)
				blit->endEncoding()
			}
			cmd->commit()
			cmd->waitUntilCompleted()
			ensure(cmd->status() == .Completed)
			if i >= 0 && i < SAMPLES {
				cpu[mode][i] = time.duration_microseconds(elapsed)
				gpu[mode][i] = f64(cmd->GPUEndTime() - cmd->GPUStartTime()) * 1e6
			}
		}
	}
	before := ([^]byte)(pixels[0]->contents())[:W*H*4]
	after := ([^]byte)(pixels[1]->contents())[:W*H*4]
	ensure(slice.equal(before, after), "Pixel mismatch between encoders")
	ensure(stats.visible == u64(visible) && stats.bytes == stats.visible * 32)
	ensure(stats.draws == (stats.visible + m.QUAD_BATCH_CAPACITY - 1) / m.QUAD_BATCH_CAPACITY)
	for mode in 0 ..< 2 {
		slice.sort(cpu[mode][:])
		slice.sort(gpu[mode][:])
		draws := len(quads) if mode == 0 else int(stats.draws)
		when PAIRED {
			draws = (visible + old.QUAD_BATCH_CAPACITY - 1) / old.QUAD_BATCH_CAPACITY if mode == 0 else int(stats.draws)
			fmt.printf("%s,%d,", scene, visible)
		}
		fmt.printfln("%d,%d,%d,%.3f,%.3f,%.3f,%.3f", len(quads), mode, draws,
			cpu[mode][30], cpu[mode][57], gpu[mode][30], gpu[mode][57])
	}
}

main :: proc() {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if status, err := m.renderer_init_checked(&r); status != .Ready {
		fmt.eprintln(err)
		delete(err)
		panic("Metal initialization failed")
	}
	defer m.renderer_destroy(&r)
	prev: old.Renderer
	if err := old.renderer_init(&prev); err != "" {
		fmt.eprintln(err)
		delete(err)
		panic("Baseline initialization failed")
	}
	defer old.renderer_destroy(&prev)
	ensure(prev.device == r.device)
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, W, H, false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := r.device->newTextureWithDescriptor(td)
	ensure(tex != nil)
	defer tex->release()
	quads := make([]m.Quad, 16384)
	defer delete(quads)
	for &q, i in quads {
		q.bounds = {f64(i*37%1576), f64(i*59%1188), 24, 12}
		q.clip = {0,0,W,H}
		q.rgba = {f32((i+1)%7)/7, f32(i%11)/11, f32(i%19)/19, 0.65}
	}
	when PAIRED {
		fmt.println("scene,visible,inputs,mode,draws,cpu_median_us,cpu_p95_us,gpu_median_us,gpu_p95_us")
	} else {
		fmt.println("visible,mode,draws,cpu_median_us,cpu_p95_us,gpu_median_us,gpu_p95_us")
	}
	for n in ([?]int{0,1,32,126,127,128,1024,4096,16384}) {
		run(&r, &prev, tex, quads[:n])
	}
	when PAIRED {
		// Fractional coverage, partial clipping, transparent overlaps and holes.
		for &q, i in quads {
			q.bounds.x -= 0.5
			q.bounds.y += 0.25
			q.clip = {8.5, 9.5, W-17, H-19}
			if i % 5 == 0 {q.clip.width = 0}
			if i % 7 == 0 {q.bounds.x = -48}
			if i % 11 == 0 {q.rgba.a = 0}
		}
		for n in ([?]int{128, 1024, 4096, 16384}) {
			run(&r, &prev, tex, quads[:n], "clipped")
		}
		for &q in quads {q.clip.width = 0}
		run(&r, &prev, tex, quads[:], "culled")
	}
}
