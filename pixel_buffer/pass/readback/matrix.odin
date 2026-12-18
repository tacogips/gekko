#+build darwin
package main

import "core:fmt"
import "core:math"
import "core:mem"
import pb "../../"
import gpu "../../../gpu"
import gt "../../../gputest"

inside :: proc(r: pb.Pixel_Rect, x, y: int) -> bool {
	dx, dy := i128(x)-i128(r.x), i128(y)-i128(r.y)
	return dx >= 0 && dx < i128(r.width) && dy >= 0 && dy < i128(r.height)
}

sample :: proc(s: ^Source, r: pb.Region, x, y: int) -> [4]f64 {
	d := r.destination
	u := (f64(i128(x)-i128(d.x))+0.5)/f64(d.width)
	v := (f64(i128(y)-i128(d.y))+0.5)/f64(d.height)
	for _ in 0 ..< int(r.orientation)%4 {u, v = v, 1-u}
	if int(r.orientation) >= 4 {u = 1-u}
	tx, ty := u*f64(s.w)-0.5, v*f64(s.h)-0.5
	x0, y0 := int(math.floor(tx)), int(math.floor(ty))
	fx, fy := tx-f64(x0), ty-f64(y0)
	value: [4]f64
	for j in 0 ..< 2 {
		for i in 0 ..< 2 {
			ix, iy := clamp(x0+i, 0, s.w-1), clamp(y0+j, 0, s.h-1)
			weight := (i == 0 ? 1-fx : fx)*(j == 0 ? 1-fy : fy)
			for c in 0 ..< 4 {
				value[c] += weight*f64(s.data[iy*s.pitch+ix*4+c])
			}
		}
	}
	return value
}

// Coordinates, source colors, inverse transforms and alpha arithmetic are
// independent of the production planner. BGRA values stay in byte units.
pattern :: proc(x, y, seed: int, alpha: pb.Alpha, background: bool) -> [4]u8 {
	if background {return {u8(7+x), u8(31+y), u8(7+(x+y)%13), 255}}
	levels := [5]int{255, 0, 85, 170, 128}
	a := levels[(x+3*y+seed)%5]
	p := [4]u8{u8(13+27*x+5*y+seed), u8(7+39*y+3*x+seed), u8(237-23*x-13*y-seed), u8(a)}
	if alpha == .Premultiplied {
		for i in 0 ..< 3 {p[i] = u8((int(p[i])*a+127)/255)}
	}
	return p
}

// Record requests even when an allocator satisfies a resize in place.
// Both observers live through pool destruction, including captured allocators.
Requests :: struct {
	backing: mem.Allocator,
	allocs, resizes: u64,
}

observe :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
                loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	q := (^Requests)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {q.allocs += 1}
	if mode == .Resize || mode == .Resize_Non_Zeroed {q.resizes += 1}
	return q.backing.procedure(q.backing.data,mode,size,alignment,old,old_size,loc)
}

Scene :: struct {
	r: ^gpu.Renderer,
	pool: ^pb.Pool,
	tickets: [2]pb.Ticket,
	regions: [2]pb.Region,
	alpha: pb.Alpha,
	scale, hosts, overlap: int,
	stats: gpu.Encode_Stats,
}

stripe :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	s := (^Scene)(user)
	q := [1]gpu.Quad{{{0, 0, 4, 11}, {0, 0, 17, 11}, {0, 1, 0, 1}}}
	switch s.hosts {
	case 0:
	case 1:
		q[0].bounds = {0, 3, 17, 2}
		q[0].rgba = {1, 0, 0, 1}
	case 2:
		q[0].bounds = {0, 7, 17, 1}
		q[0].rgba = {0, 0, 1, 1}
	case:
		return .Input
	}
	gpu.emit_quads(r, enc, {17, 11}, pixels, q[:], &s.stats)
	s.hosts += 1
	disturb(enc)
	return .Ok
}

perturb :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	disturb(enc)
	return .Ok
}

mixed :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	s := (^Scene)(user)
	require(pb.paint_in_pass(cell, id, s.r, perturb, s) == .Ok)
	for ticket, i in s.tickets {
		require(pb.paint_in_pass(cell, id, s.r, stripe, s) == .Ok)
		region := s.regions[i]
		miss := region
		miss.clip = {0, 0, 1, 1}
		before := pb.counters()
		st, issued := pb.draw_region_in_pass(cell, id, s.r, s.pool, ticket, s.alpha, miss)
		require(st == .Ok && !issued && pb.counters() == before)
		st, issued = pb.draw_region_in_pass(cell, id, s.r, s.pool, ticket, s.alpha, region)
		require(st == .Ok && issued)
	}
	return pb.paint_in_pass(cell, id, s.r, stripe, s)
}

check_scene :: proc(s: ^Scene, o: pb.Pass_Options, src: ^[2]Source, bytes: []u8, ordinal: int) -> int {
	require(len(bytes) == 4*o.pixels.x*o.pixels.y)
	worst := 0
	for y in 0 ..< o.pixels.y {
		for x in 0 ..< o.pixels.x {
			want := [4]u8{0, 0, 0, 255}
			if o.load == .Load {want = pattern(x, y, 0, .Premultiplied, true)}
			b := o.parent
			filtered := false
			if x >= b.left && x < b.right && y >= b.top && y < b.bottom {
				if x < 4*s.scale {want = {0, 255, 0, 255}}
				for r, i in s.regions {
					if i == 1 && y/s.scale >= 3 && y/s.scale < 5 {
						want, filtered = {0, 0, 255, 255}, false
					}
					if !inside(r.destination, x, y) || !inside(r.clip, x, y) {continue}
					// A red stripe between draws or the final blue stripe
					// obscures one or both video contributions.
					if filtered && y/s.scale != 7 {s.overlap += 1}
					value := sample(&src[i], r, x, y)
					a := value[3]/255
					for c in 0 ..< 4 {
						weight := a if c < 3 && s.alpha == .Straight else 1.0
						want[c] = u8(clamp(math.round(value[c]*weight + f64(want[c])*(1-a)), 0, 255))
					}
					filtered = true
				}
				if y/s.scale == 7 {want, filtered = {255, 0, 0, 255}, false}
			}
			for c in 0 ..< 4 {
				got := bytes[(y*o.pixels.x+x)*4+c]
				err := abs(int(got)-int(want[c]))
				worst = max(worst, err)
				if err > 2*int(filtered) {
					fmt.eprintfln("MISMATCH scene=%d x=%d y=%d channel=%d actual=%d expected=%d", ordinal, x, y, c, got, want[c])
					return -1
				}
			}
		}
	}
	return worst
}

acquire_frame :: proc(pool: ^pb.Pool, src: ^Source, size: [2]int, seed: int, a: pb.Alpha, path: pb.Path, background := false) -> pb.Ticket {
	require(produce(src, size.x, size.y, seed, background, a, path))
	before := pb.counters()
	img, st := pb.acquire(pool, pb.Buffer(src.buf), .Direct_Only if path == .Direct else .Allow_Copy)
	require(st == .Ok && img.path == path && img.size == size)
	after := pb.counters()
	copies := u64(path == .Copy)
	require(after.locks == before.locks+copies && after.unlocks == before.unlocks+copies)
	require(after.base_reads == before.base_reads+copies && after.upload_calls == before.upload_calls+copies)
	require(after.upload_bytes == before.upload_bytes+copies*u64(4*size.x*size.y))
	if path == .Copy {
		CFRelease(src.buf)
		src.buf = nil
		require(src.releases == 0)
	} else {
		require(after.staging_alloc == before.staging_alloc && after.staging_reuse == before.staging_reuse)
	}
	return img.ticket
}

Totals :: struct {
	pixels, video, host, overlap: int,
}

render_scene :: proc(f: ^gt.Fixture, pool: ^pb.Pool, ordinal: int, heap, temp: ^Requests, seen: ^[256]bool, totals: ^Totals) -> int {
	scale := 1 + ordinal/64%2
	load := pb.Pass_Load.Load if ordinal%2 == 1 else pb.Pass_Load.Clear
	a := pb.Alpha.Straight if ordinal/2%2 == 0 else pb.Alpha.Premultiplied
	direct := ordinal/4%2 == 0
	orientation := pb.Orientation(ordinal/8%8)
	o := pb.Pass_Options{
		pixels = {17*scale, 11*scale}, parent = {scale, scale, 16*scale, 10*scale},
		load = load, clear = {0, 0, 0, 1},
	}
	s := Scene{r = gt.renderer(f), pool = pool, alpha = a, scale = scale}
	c: gt.Color
	k: gt.Command
	require(gt.make_color(f, &c, o.pixels, .Shared) == .Ok)
	defer gt.release_color(&c)
	require(gt.begin(f, &k, &c, o.pixels) == .Ok)
	cmd, target := gt.handle(&k), gt.target(&c)
	if ordinal == 0 {
		device := class_name(rawptr(gpu.borrow_device(s.r)))
		command := class_name(rawptr(cmd))
		name, st := gt.device_name(f)
		require(st == .Ok && len(name) > 0)
		defer delete(name)
		fmt.printfln("VALIDATION device_class=%s command_class=%s hardware=%s", device, command, name)
		require(device == "MTLDebugDevice" && command == "MTLDebugCommandBuffer")
	}
	// Initialize even the Clear cases to catch accidental load/preservation.
	_, opened := gt.open(&k, .Clear, {})
	require(opened == .Ok && gt.end(&k) == .Ok)
	bg: Source
	background := acquire_frame(pool, &bg, o.pixels, 0, .Premultiplied, .Direct, true)
	require(pb.draw(pool, background, s.r, cmd, target, .Premultiplied) == .Ok)
	src: [2]Source
	z := i64(scale)
	for &t, i in s.tickets {
		path := pb.Path.Direct if (i == 0) == direct else pb.Path.Copy
		t = acquire_frame(pool, &src[i], {7, 5}, ordinal%7+i, a, path)
		d := pb.Pixel_Rect{-2*z, -z, 21*z, 13*z}
		clip := pb.Pixel_Rect{0, 0, 8*z, 11*z} if i == 0 else pb.Pixel_Rect{8*z, 2*z, 7*z, 7*z}
		// Repeat every path, load and orientation pairing with a second
		// layer crossing the seam and the right edge of the parent.
		if ordinal >= 128 && i == 1 {clip = {6*z, 0, 11*z, 11*z}}
		s.regions[i] = pb.Region{destination = d, clip = clip, orientation = orientation}
	}
	// Key from actual inputs, independent of enumeration order. A repeated
	// orientation, load policy or path pairing must not count as coverage.
	require(src[0].path != src[1].path && s.regions[0].orientation == s.regions[1].orientation)
	key := int(s.regions[0].orientation) + 8*int(s.alpha == .Straight) + 16*int(o.load == .Load) +
	       32*int(src[0].path == .Copy) + 64*int(o.pixels == [2]int{34, 22})
	key += 128*int(s.regions[1].clip.x < s.regions[0].clip.width)
	require(!seen[key])
	seen[key] = true
	allocs := heap.allocs + heap.resizes + temp.allocs + temp.resizes
	start := pb.counters()
	native := gt.native_counts(f)
	require(pb.with_pass(s.r, cmd, target, o, mixed, &s) == .Ok)
	end := pb.counters()
	require(allocs == heap.allocs + heap.resizes + temp.allocs + temp.resizes)
	require(gt.native_counts(f) == native && s.hosts == 3 && s.stats.draws == 3 && s.stats.visible == 3)
	require(end.encoder_begins == start.encoder_begins+1 && end.encoder_ends == start.encoder_ends+1)
	require(end.command_retained == start.command_retained+2 && end.draw_calls == start.draw_calls+2)
	require(end.pipelines_made == start.pipelines_made && end.cache_made == start.cache_made)
	require(end.upload_made == start.upload_made && end.wrapper_made == start.wrapper_made)
	for t in s.tickets {require(pb.poll(pool, t) == .Pending)}
	require(pb.destroy(pool) == .Busy)
	require(gt.stage_bgra(&k, o.pixels) == .Ok && gt.commit(&k) == .Ok)
	for t in s.tickets {require(pb.cancel(pool, t) == .Phase)}
	require(gt.wait(&k) == .Ok)
	for j in 0 ..< 2 {
		i := 1-j
		require(pb.poll(pool, s.tickets[i]) == .Ok)
	}
	require(pb.poll(pool, background) == .Ok)
	data, status := gt.take_bgra(&k)
	require(status == .Ok)
	defer delete(data)
	require(gt.close(&k) == .Ok)
	err := check_scene(&s, o, &src, data, ordinal)
	if err >= 0 {
		expected := 12*scale*scale if ordinal >= 128 else 0
		require(s.overlap == expected)
		totals.pixels += len(data)/4
		totals.video += int(end.draw_calls-start.draw_calls)
		totals.host += s.hosts
		totals.overlap += s.overlap
	}
	for &image in src {require(release(&image))}
	require(release(&bg))
	return err
}

run_matrix :: proc(f: ^gt.Fixture) -> bool {
	heap := Requests{backing = context.allocator}
	temp := Requests{backing = context.temp_allocator}
	context.allocator = {procedure = observe, data = &heap}
	context.temp_allocator = {procedure = observe, data = &temp}
	defer {
		context.allocator = heap.backing
		context.temp_allocator = temp.backing
	}
	pool: pb.Pool
	require(pb.init(&pool, gt.renderer(f), 3) == .Ok)
	defer require(pb.destroy(&pool) == .Ok)
	worst := 0
	seen: [256]bool
	totals: Totals
	for ordinal in 0 ..< len(seen) {
		err := render_scene(f, &pool, ordinal, &heap, &temp, &seen, &totals)
		if err < 0 {return false}
		worst = max(worst, err)
	}
	for visited in seen {require(visited)}
	require(totals == Totals{119680, 512, 768, 3840})
	fmt.printfln("matrix scenes=%d pixels=%d video=%d host=%d overlap=%d max_error=%d",
	             len(seen), totals.pixels, totals.video, totals.host, totals.overlap, worst)
	return true
}
