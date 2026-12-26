package main

import "core:fmt"
import "core:slice"
import "core:mem"
import "core:os"
import "core:strings"
import "../../../gpu"
import gt "../../../gputest"
import pb "../../"

Env :: struct {
	f: gt.Fixture,
	r: ^gpu.Renderer,
	pool: pb.Pool,
}

cases: int
label: string
active_path: pb.Path
dimensions: [2]int

require :: proc(ok: bool, action: string, status: any = nil) {
	if !ok {
		fmt.eprintfln("FAIL case=%s path=%v size=%v action=%s status=%v counts=%v", label, active_path, dimensions, action, status, pb.counters())
		os.exit(1)
	}
}

acquire :: proc(e: ^Env, s: ^Source, size: [2]int, chart: Chart, seed: int, a: pb.Alpha, path: pb.Path) -> pb.Ticket {
	require(produce(s, size.x, size.y, seed, chart, a, path), "produce")
	policy: pb.Policy = path == .Direct ? .Direct_Only : .Allow_Copy
	img, st := pb.acquire(&e.pool, pb.Buffer(s.buf), policy)
	require(st == .Ok && img.path == path && img.size == size, "acquire", st)
	if path == .Copy {
		CFRelease(s.buf)
		s.buf = nil
		require(s.releases == 0, "early release")
	}
	return img.ticket
}

draws :: proc(r: pb.Region, size: [2]int) -> bool {
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			if inside(r.destination, x, y) && inside(r.clip, x, y) {return true}
		}
	}
	return false
}

Mode :: enum { Region, Legacy, Discard, Retry }

render :: proc(e: ^Env, name: string, path: pb.Path, size: [2]int, layers: []Layer, mode := Mode.Region) -> []u8 {
	label, active_path, dimensions = name, path, size
	before := pb.counters()
	color: gt.Color
	require(gt.make_color(&e.f, &color, size, .Shared) == .Ok, "target")
	defer gt.release_color(&color)
	k: gt.Command
	require(gt.begin(&e.f, &k, &color, size) == .Ok, "begin")
	cmd, target := gt.handle(&k), gt.target(&color)
	if cases == 0 {
		device, command := class_name(rawptr(gpu.borrow_device(e.r))), class_name(rawptr(cmd))
		fmt.printfln("VALIDATION device_class=%s command_class=%s", device, command)
		require(strings.has_prefix(device, "MTLDebug") && strings.has_prefix(command, "MTLDebug"), "validation")
	}
	_, open_st := gt.open(&k, .Clear, {})
	require(open_st == .Ok && gt.end(&k) == .Ok, "clear")
	bg: Source
	background := acquire(e, &bg, size, .Background, 0, .Premultiplied, .Direct)
	require(pb.draw(&e.pool, background, e.r, cmd, target, .Premultiplied) == .Ok, "background")
	tickets: [2]pb.Ticket
	sources: [2]Source
	bound: [2]bool
	count := u64(1)
	for l, i in layers {
		dims := [2]int{7, 5}
		if l.chart == .Mirror || l.chart == .Scissor {dims = size}
		t := acquire(e, &sources[i], dims, l.chart, l.seed, l.alpha, path)
		tickets[i] = t
		if mode == .Legacy {
			require(pb.draw(&e.pool, t, e.r, cmd, target, l.alpha) == .Ok, "full draw")
			bound[i] = true
		} else if mode == .Discard && i == 1 {
			bad := l.region
			bad.destination.width = 0
			st, encoded := pb.draw_region(&e.pool, t, e.r, cmd, target, l.alpha, bad)
			require(st == .Dimensions && !encoded, "discard trigger", st)
		} else {
			st, encoded := pb.draw_region(&e.pool, t, e.r, cmd, target, l.alpha, l.region)
			require(st == .Ok && encoded == draws(l.region, size), "draw", st)
			bound[i] = encoded
		}
		if bound[i] {count += 1}
	}
	bytes: []u8
	if mode == .Discard {
		require(gt.discard(&k) == .Ok, "discard")
	} else {
		require(gt.stage_bgra(&k, size) == .Ok && gt.commit(&k) == .Ok, "submit")
		require(gt.wait(&k) == .Ok, "complete")
		st: gt.Status
		bytes, st = gt.take_bgra(&k)
		require(st == .Ok && len(bytes) == 4*size.x*size.y, "readback", st)
		require(gt.close(&k) == .Ok, "close")
		if name == "mirror" || name == "scissor" {
			fmt.printfln("READBACK %s completed path=%v x=0 y=0 channel=2 actual=%d", name, path, bytes[2])
		}
		require(compare(name, path, size, layers, sources[:len(layers)], bytes), "pixels")
	}
	for n in 0 ..< len(layers) {
		i := len(layers)-1-n
		t := tickets[i]
		if mode == .Retry {
			require(!bound[i], "must be Ready")
			retry: gt.Command
			require(gt.begin(&e.f, &retry, &color, size) == .Ok, "retry begin")
			fixed := layers[i]
			fixed.region.clip = {0, 0, i64(size.x), i64(size.y)}
			st, encoded := pb.draw_region(&e.pool, t, e.r, gt.handle(&retry), target, fixed.alpha, fixed.region)
			require(st == .Ok && encoded, "retry draw", st)
			require(gt.stage_bgra(&retry, size) == .Ok && gt.commit(&retry) == .Ok && gt.wait(&retry) == .Ok, "retry submit")
			got, read := gt.take_bgra(&retry)
			require(read == .Ok && gt.close(&retry) == .Ok, "retry read")
			require(compare(name, path, size, []Layer{fixed}, sources[i:i+1], got), "retry pixels")
			delete(got)
			bound[i] = true
			count += 1
		}
		if bound[i] && mode != .Discard {
			st := pb.poll(&e.pool, t)
			require(st == .Ok, "terminal poll", st)
		} else {
			require(pb.cancel(&e.pool, t) == .Ok, "cancel")
		}
		require(release(&sources[i]), "producer lifetime or padding")
	}
	if mode == .Discard {
		require(pb.cancel(&e.pool, background) == .Ok, "background cancel")
	} else {
		require(pb.poll(&e.pool, background) == .Ok, "background poll")
	}
	require(release(&bg), "background padding")
	c := pb.counters()
	n := u64(len(layers))
	copies := n if path == .Copy else u64(0)
	require(c.input_retained-before.input_retained == n+1 && c.input_released-before.input_released == n+1 &&
	        c.wrapper_made-before.wrapper_made == n+1-copies && c.upload_made-before.upload_made == copies &&
	        c.locks-before.locks == copies && c.unlocks-before.unlocks == copies &&
	        c.base_reads-before.base_reads == copies && c.upload_bytes-before.upload_bytes == copies*4*u64(sources[0].w*sources[0].h),
	        "import effects")
	require(c.draw_requests-before.draw_requests == count && c.draw_calls-before.draw_calls == count && c.encoder_begins-before.encoder_begins == count &&
	        c.encoder_ends-before.encoder_ends == count && c.command_retained-before.command_retained == count &&
	        c.command_released-before.command_released == count &&
	        c.submits_observed-before.submits_observed == (mode == .Discard ? 0 : count), "command effects")
	cases += 1
	fmt.printfln("CASE %s PASS path=%v size=%v draws=%d", name, path, size, count)
	return bytes
}

suite :: proc(e: ^Env, path: pb.Path, select_case: string) {
	if select_case == "" || select_case == "mirror" {
		delete(render(e, "mirror", path, {3, 1}, []Layer{{chart = .Mirror, region = {{0,0,3,1}, {0,0,3,1}, .Mirror}}}))
	}
	if select_case == "" || select_case == "scissor" {
		delete(render(e, "scissor", path, {4, 2}, []Layer{{chart = .Scissor, region = {{0,0,4,2}, {1,0,2,2}, .Identity}}}))
	}
	if select_case != "" {return}
	for a in pb.Alpha {
		for scale in 1 ..= 2 {
			s := i64(scale)
			size := [2]int{19*scale, 13*scale}
			d := pb.Pixel_Rect{-3*s, 2*s, 17*s, 12*s}
			c := pb.Pixel_Rect{2*s, -s, 9*s, 10*s}
			for o in pb.Orientation {
				l := Layer{{d, c, o}, .Ramp, a, 0}
				clipped := render(e, "clip", path, size, []Layer{l})
				l.region.clip = {0, 0, 19*s, 13*s}
				whole := render(e, "whole", path, size, []Layer{l})
				for y in 0 ..< size.y {
					for x in 0 ..< size.x {
						if !inside(c, x, y) {continue}
						offset := 4*(y*size.x+x)
						require(slice.equal(clipped[offset:][:4], whole[offset:][:4]), "clip changed UV")
					}
				}
				delete(clipped)
				delete(whole)
			}
		}
		full := pb.Pixel_Rect{0,0,7,5}
		l := Layer{{full, full, .Identity}, .Ramp, a, 1}
		legacy := render(e, "legacy", path, {7,5}, []Layer{l}, .Legacy)
		entire := render(e, "identity", path, {7,5}, []Layer{l})
		require(slice.equal(legacy, entire), "full equivalence")
		delete(legacy)
		delete(entire)
		l.chart = .Blend
		delete(render(e, "blend", path, {7,5}, []Layer{l}))
		l.chart = .Opaque
		delete(render(e, "opaque", path, {7,5}, []Layer{l}))
		l.chart = .Ramp
		clips := [?]pb.Pixel_Rect{{1,0,6,5}, {0,1,7,4}, {0,0,6,5}, {0,0,7,4}, {1,1,5,3},
		                          {6,4,1,1}, {-4,-3,19,16}}
		for clip in clips {
			l.region.clip = clip
			delete(render(e, "edge", path, {7,5}, []Layer{l}))
		}
		l.region.clip = {7,0,3,5}
		delete(render(e, "touch", path, {7,5}, []Layer{l}, .Retry))
		l.region.clip = {0,0,0,5}
		delete(render(e, "empty", path, {7,5}, []Layer{l}, .Retry))
		l.region.clip = full
		for start in ([2]i64{0, 7-max(i64)}) {
			l.region.destination = {start, 0, max(i64), 5}
			delete(render(e, "huge", path, {7,5}, []Layer{l}))
		}
		l.region.destination = full
		l.region.clip = {0,0,4,5}
		second := Layer{{full, {4,0,3,5}, .Mirror}, .Ramp, a, 13}
		delete(render(e, "disjoint", path, {7,5}, []Layer{l, second}))
		second.region.clip = {1,0,6,5}
		delete(render(e, "overlap", path, {7,5}, []Layer{l, second}))
		delete(render(e, "discard", path, {7,5}, []Layer{l, second}, .Discard))
	}
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	name := ""
	if len(os.args) == 2 {name = os.args[1]}
	require(len(os.args) <= 2 && (name == "" || name == "mirror" || name == "scissor"), "arguments")
	e: Env
	pb.reset_counters()
	fixture_status := gt.init(&e.f)
	if fixture_status != .Ok {
		// The fixture intentionally hides renderer errors. Probe separately so a
		// failed hardware run records which acquisition stage was unavailable.
		probe: gpu.Renderer
		status, reason := gpu.renderer_init_checked(&probe)
		if status != .Ready {
			fmt.eprintfln("RENDERER_DIAGNOSTIC %v %s", status, reason)
			delete(reason)
		} else {
			fmt.eprintfln("RENDERER_DIAGNOSTIC retry ready=%v", gpu.ready(&probe))
			gpu.renderer_destroy(&probe)
		}
	}
	require(fixture_status == .Ok, "fixture", fixture_status)
	e.r = gt.renderer(&e.f)
	device, status := gt.device_name(&e.f)
	require(status == .Ok, "device")
	fmt.printfln("DEVICE %s", device)
	delete(device)
	require(pb.init(&e.pool, e.r, 3) == .Ok, "pool")
	suite(&e, .Direct, name)
	if name == "" {suite(&e, .Copy, name)}
	require(pb.destroy(&e.pool) == .Ok, "destroy")
	gt.destroy(&e.f)
	c := pb.counters()
	require(c.input_retained == c.input_released && c.wrapper_made == c.wrapper_released &&
	        c.upload_made == c.upload_released && c.upload_calls == c.upload_made &&
	        c.command_retained == c.command_released && c.cache_made == c.cache_released &&
	        c.device_retained == c.device_released && c.pipelines_made == c.pipelines_released &&
	        c.state_made == c.state_released && c.locks == c.unlocks, "balance")
	free_all(context.temp_allocator)
	require(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "allocator")
	fmt.printfln("REGION cases=%d draws=%d direct=%d copy=%d leaks=0 bad_frees=0", cases, c.draw_calls, c.wrapper_made, c.upload_made)
}
