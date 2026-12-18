#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:time"
import gpu "../../../gpu"
import gt "../../../gputest"
import pb "../.."

SIZE :: [2]int{1920,1080}
OPTIONS :: pb.Pass_Options{pixels=SIZE, parent={1,1,1919,1079}, load=.Clear, clear={0,0,0,1}}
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

when pb.COUNTERS {
	Audit :: struct {
		host_stats: gpu.Encode_Stats,
		frames, allocations, resizes, temp_allocations, temp_resizes: u64,
		heap, temp: Requests,
	}
} else {
	Audit :: struct {}
}

Scene :: struct {
	f: gt.Fixture,
	r: ^gpu.Renderer,
	c: gt.Color,
	pool: pb.Pool,
	src: [16]Source,
	tickets: [16]pb.Ticket,
	regions: [16]pb.Region,
	n, index, hosts: int,
	using audit: Audit,
}
Sample :: struct {
	ns: [7]i64,
	g0, g1: f64,
	valid: bool,
}

require :: proc(ok: bool, loc := #caller_location) {
	if !ok {panic("invalid benchmark frame",loc)}
}

paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	s := (^Scene)(user)
	y := f64(4+s.index*61)
	q := [1]gpu.Quad{{{2,y,1916,3},{0,0,1920,1080},{0,1,0,1}}}
	when pb.COUNTERS {
		gpu.emit_quads(r,enc,{1920,1080},pixels,q[:],&s.host_stats)
	} else {
		gpu.emit_quads(r,enc,{1920,1080},pixels,q[:],nil)
	}
	s.hosts += 1
	return .Ok
}

combined :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	s := (^Scene)(user)
	for i in 0..=s.n {
		s.index = i
		require(pb.paint_in_pass(cell,id,s.r,paint,s) == .Ok)
		if i == s.n {break}
		ok, issued := pb.draw_region_in_pass(cell,id,s.r,&s.pool,s.tickets[i],.Straight,s.regions[i])
		require(ok == .Ok && issued)
	}
	return .Ok
}

separate :: proc(s: ^Scene, cmd: ^gpu.Command, target: ^gpu.Target) {
	for i in 0..=s.n {
		s.index = i
		desc := gpu.overlay_pass(target)
		require(desc != nil)
		enc := gpu.begin_clear(s.r,cmd,desc,SIZE,OPTIONS.clear) if i == 0 else gpu.begin_overlay(cmd,desc)
		require(enc != nil)
		gpu.restore_full(enc,SIZE)
		require(gpu.set_clip(enc,SIZE,OPTIONS.parent))
		require(paint(s.r,enc,SIZE,OPTIONS.parent,s) == .Ok)
		gpu.end_overlay(enc)
		if i == s.n {break}
		region := s.regions[i]
		region.clip = {1,1,1918,1078}
		ok, issued := pb.draw_region(&s.pool,s.tickets[i],s.r,cmd,target,.Straight,region)
		require(ok == .Ok && issued)
	}
}

epoch: time.Tick
stamp :: proc() -> i64 {return i64(time.duration_nanoseconds(time.tick_since(epoch)))}

frame :: proc(s: ^Scene, shared, read: bool) -> (t: Sample, pixels: []u8) {
	k: gt.Command
	s.hosts = 0
	when pb.COUNTERS {
		before := pb.counters()
		s.host_stats = {}
		heap, temp := s.heap, s.temp
	}
	t.ns[0] = stamp()
	{
		fixture_autoreleasepool()
		require(gt.begin(&s.f,&k,&s.c,SIZE) == .Ok)
		t.ns[1] = stamp()
		for i in 0..<s.n {
			src := &s.src[i]
			image, status := pb.acquire(&s.pool,pb.Buffer(src.buf),.Allow_Copy)
			require(status == .Ok && image.path == src.path)
			s.tickets[i] = image.ticket
		}
		t.ns[2] = stamp()
		if shared {
			require(pb.with_pass(s.r,gt.handle(&k),gt.target(&s.c),OPTIONS,combined,s) == .Ok)
		} else {
			separate(s,gt.handle(&k),gt.target(&s.c))
		}
		t.ns[3] = stamp()
		if read {require(gt.stage_bgra(&k,SIZE) == .Ok)}
		require(gt.commit(&k) == .Ok)
		t.ns[4] = stamp()
		require(gt.wait(&k) == .Ok)
		t.ns[5] = stamp()
		t.g0,t.g1,t.valid = gt.gpu_interval(&k)
		for ticket in s.tickets[:s.n] {require(pb.poll(&s.pool,ticket) == .Ok)}
		if read {
			status: gt.Status
			pixels,status = gt.take_bgra(&k)
			require(status == .Ok && len(pixels) == 1920*1080*4)
		}
		require(gt.close(&k) == .Ok)
	}
	t.ns[6] = stamp()
	require(s.hosts == s.n+1)
	when pb.COUNTERS {
		after := pb.counters()
		count := u64(s.n)
		encoders := u64(1) if shared else count
		require(after.draw_calls-before.draw_calls == count)
		require(after.command_retained-before.command_retained == count)
		require(after.command_released-before.command_released == count)
		require(after.encoder_begins-before.encoder_begins == encoders)
		require(after.encoder_ends-before.encoder_ends == encoders)
		uploads := count if s.src[0].path == .Copy else u64(0)
		require(after.upload_calls-before.upload_calls == uploads)
		require(after.upload_bytes-before.upload_bytes == (u64(4*1920*1080) if uploads > 0 else 0))
		require(after.locks-before.locks == uploads && after.unlocks-before.unlocks == uploads)
		require(after.base_reads-before.base_reads == uploads)
		require(s.host_stats.draws == count+1 && s.host_stats.visible == count+1)
		require(s.host_stats.bytes == 32*(count+1))
		if !read {
			s.frames += 1
			s.allocations += s.heap.allocs-heap.allocs
			s.resizes += s.heap.resizes-heap.resizes
			s.temp_allocations += s.temp.allocs-temp.allocs
			s.temp_resizes += s.temp.resizes-temp.resizes
			require(s.heap.allocs == heap.allocs && s.heap.resizes == heap.resizes)
			require(s.temp.allocs == temp.allocs && s.temp.resizes == temp.resizes)
		}
		hosts := s.host_stats.draws if !shared else u64(0)
		if read {
			fmt.printfln("work %v %d %v %d %d %d %d %d %d %d %d",s.src[0].path,s.n,shared,
				after.encoder_ends-before.encoder_ends+hosts,after.draw_calls-before.draw_calls,
				after.upload_calls-before.upload_calls,s.host_stats.draws,s.host_stats.bytes,
				after.upload_bytes-before.upload_bytes,after.locks-before.locks,after.base_reads-before.base_reads)
		}
	}
	return
}

scene :: proc(s: ^Scene, side: int, path: pb.Path) {
	s.n = side*side
	w,h := 1920/side,1080/side
	require(pb.init(&s.pool,s.r,s.n) == .Ok)
	for i in 0..<s.n {
		s.src[i] = {}
		require(produce(&s.src[i],w,h,i,path))
		s.regions[i] = {destination={i64(i%side*w),i64(i/side*h),i64(w),i64(h)},clip={0,0,1920,1080}}
	}
	_, ap := frame(s,false,true)
	_, bp := frame(s,true,true)
	require(mem.compare(ap,bp) == 0)
	delete(ap)
	delete(bp)
	fmt.printfln("match %v %d %d %d %d",path,s.n,w,h,1920*1080)
	when pb.COUNTERS {
		s.frames, s.allocations, s.resizes, s.temp_allocations, s.temp_resizes = 0, 0, 0, 0, 0
	}
	for pair in -10..<100 {
		for slot in 0..<2 {
			shared := (pair+slot)%2 != 0
			t,_ := frame(s,shared,false)
			kind := "warmup" if pair < 0 else "frame"
			fmt.printfln("%s %v %d %d %d %v %d %d %d %d %d %d %d %v %.12f %.12f",
				kind,path,s.n,pair,slot,shared,t.ns[0],t.ns[1],t.ns[2],t.ns[3],t.ns[4],t.ns[5],t.ns[6],t.valid,t.g0,t.g1)
		}
	}
	when pb.COUNTERS {
		fmt.printfln("audit %v %d %d %d %d %d %d",path,s.n,s.frames,s.allocations,s.resizes,s.temp_allocations,s.temp_resizes)
	}
	require(pb.destroy(&s.pool) == .Ok)
	for i in 0..<s.n {require(release(&s.src[i]))}
}

main :: proc() {
	when STALL_DRIVER {
		stalls_main()
		return
	} else {
		epoch = time.tick_now()
		s: Scene
		when pb.COUNTERS {
			saved := context.allocator
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track,context.allocator)
			s.heap.backing = mem.tracking_allocator(&track)
			s.temp.backing = context.temp_allocator
			context.allocator = {procedure=observe,data=&s.heap}
			context.temp_allocator = {procedure=observe,data=&s.temp}
		}
		require(gt.init(&s.f) == .Ok)
		s.r = gt.renderer(&s.f)
		require(gt.make_color(&s.f,&s.c,SIZE,.Shared) == .Ok)
		name,status := gt.device_name(&s.f)
		require(status == .Ok)
		fmt.printfln("device %v 1920 1080 %s",pb.COUNTERS,name)
		delete(name)
		for path in ([2]pb.Path{.Direct,.Copy}) {
			for side in ([3]int{1,2,4}) {scene(&s,side,path)}
		}
		gt.release_color(&s.c)
		require(gt.destroy(&s.f) == .Ok)
		when pb.COUNTERS {
			c := pb.counters()
			require(c.input_retained == c.input_released && c.command_retained == c.command_released)
			require(c.wrapper_made == c.wrapper_released && c.upload_made == c.upload_released)
			require(c.cache_made == c.cache_released && c.device_retained == c.device_released)
			require(c.state_made == c.state_released && c.pipelines_made == c.pipelines_released)
			require(c.locks == c.unlocks && c.staging_alloc == c.staging_release)
			require(c.staging_bytes_allocated == c.staging_bytes_released)
			require(len(track.allocation_map) == 0)
			context.temp_allocator = s.temp.backing
			context.allocator = saved
			mem.tracking_allocator_destroy(&track)
		}
		fmt.println("done")
	}
}
