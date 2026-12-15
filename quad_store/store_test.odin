#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Behavior of the public operations on real Metal: error precedence, growth and Delta counters,
// every injected candidate failure, reuse integrity failures, empty and nil data uploads, the
// device limit, warm paths without allocation, rejected reads without any native call, encoder
// device rejection and idempotent destruction. Exact bit and pixel parity is in
// independent_test.odin and parity_test.odin.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import gpu "../gpu"
import MTL "vendor:darwin/Metal"

when HOOKS {
	FOREIGN_PTR :: uintptr(0xBAD000)

	zeros :: proc(n: int) -> []Record {
		return make([]Record, n)
	}

	// A slice with a nil data pointer and a positive length.
	nil_data :: proc(n: int) -> []Record {
		raw := runtime.Raw_Slice{nil, n}
		return transmute([]Record)raw
	}

	live_store :: proc(t: ^testing.T, g: ^Rig, n: int) -> bool {
		recs := zeros(n)
		defer delete(recs)
		_, err := upload(&g.s, recs)
		return testing.expect_value(t, err, Error.None)
	}

	@(test)
	prepare_rejections :: proc(t: ^testing.T) {
		good := gpu.Pixel_Box{1, 2, 3, 4}
		px := [2]int{10, 8}
		rgba := [4]f32{0.25, 0.5, 0.75, 1}
		_, ok := prepare(good, px, rgba)
		testing.expect(t, ok, "valid box rejected")
		nan := math.nan_f32()
		inf := math.inf_f32(1)
		boxes := [?]gpu.Pixel_Box {
			{-1, 2, 3, 4}, {3, 2, 3, 4}, {4, 2, 3, 4}, {1, 2, 11, 4}, {1, -1, 3, 4}, {1, 4, 3, 4},
			{1, 5, 3, 4}, {1, 2, 3, 9}, {max(int), 2, max(int), 4}, {min(int), 2, 3, 4}, {1, 2, 3, max(int)},
		}
		for b, i in boxes {
			rec, bok := prepare(b, px, rgba)
			testing.expectf(t, !bok && rec == (Record{}), "box %d accepted or not zero: %v", i, b)
		}
		for e, i in ([?][2]int{{0, 8}, {10, 0}, {-1, 8}, {10, -1}, {0, 0}}) {
			_, eok := prepare(good, e, rgba)
			testing.expectf(t, !eok, "extent %d %v accepted", i, e)
		}
		neg_zero := transmute(f32)u32(0x80000000) // a constant -0.0 would be positive zero
		colors := [?][4]f32 {
			{nan, 0, 0, 1}, {0, nan, 0, 1}, {0, 0, nan, 1}, {0, 0, 0, nan}, {inf, 0, 0, 1}, {0, 0, 0, inf},
			{-inf, 0, 0, 1}, {1.0001, 0, 0, 1}, {-0.0001, 0, 0, 1}, {0, 0, 0, 1.0001}, {1, 1, 1, 0},
			{1, 1, 1, neg_zero},
		}
		for c, i in colors {
			rec, cok := prepare(good, px, c)
			testing.expectf(t, !cok && rec == (Record{}), "color %d accepted or not zero: %v", i, c)
		}
		_, edge := prepare({0, 0, 10, 8}, px, {0, 0, 0, 1e-30})
		testing.expect(t, edge, "the smallest positive alpha is visible")
	}

	@(test)
	record_layout_bytes :: proc(t: ^testing.T) {
		neg_zero := transmute(f32)u32(0x80000000)
		rec, ok := prepare({1, 2, 3, 4}, {8, 4}, {neg_zero, 0.5, 1, 0.75})
		testing.expect(t, ok, "prepare")
		bytes := ([^]u8)(&rec)[:size_of(Record)]
		testing.expect_value(t, len(bytes), 32)
		f := ([^]f32)(&rec)[:8]
		testing.expect_value(t, f[0], f32(2 * 1 / f32(8) - 1))
		testing.expect_value(t, f[1], f32(1 - 2 * f32(2) / f32(4)))
		testing.expect_value(t, f[2], f32(2 * 3 / f32(8) - 1))
		testing.expect_value(t, f[3], f32(1 - 2 * f32(4) / f32(4)))
		testing.expect_value(t, transmute(u32)f[4], u32(0x80000000)) // signed zero survives
		testing.expect_value(t, f[5], f32(0.5))
		testing.expect_value(t, f[6], f32(1))
		testing.expect_value(t, f[7], f32(0.75))
		testing.expect_value(t, offset_of(Record, rect), 0)
		testing.expect_value(t, offset_of(Record, color), 16)
		testing.expect_value(t, align_of(Record), 16)
		testing.expect_value(t, MAX_RECORDS, int(max(u32)))
		testing.expect_value(t, STRIDE, 32)
		testing.expect_value(t, RUN_ALIGNMENT, 8)
	}

	@(test)
	init_precedence :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		// rig_up initialized g.s: verify its state first.
		testing.expect(t, g.s.initialized && g.s.renderer == &g.r && g.s.device == g.r.device, "captured owner")
		testing.expect(t, g.s.pipeline == g.r.pipeline && g.s.buffer == nil && g.s.mapped == nil, "captured pipeline, no buffer")
		testing.expect_value(t, g.s.capacity, 0)
		testing.expect_value(t, g.h.acquired, 0) // init allocates no buffer
		testing.expect_value(t, init(nil, &g.r), Error.Invalid_Store)
		// Double init wins over an invalid renderer.
		testing.expect_value(t, init(&g.s, nil), Error.Already_Initialized)
		bad := gpu.Renderer{}
		testing.expect_value(t, init(&g.s, &bad), Error.Already_Initialized)
		before := g.s
		testing.expect_value(t, init(&g.s, &g.r), Error.Already_Initialized)
		testing.expect(t, before == g.s, "a rejected double init changed the storage")
		// Uninitialized storage: a renderer that is not ready, then a nonzero field.
		fresh: Store
		testing.expect_value(t, init(&fresh, nil), Error.Not_Ready)
		testing.expect_value(t, init(&fresh, &bad), Error.Not_Ready)
		testing.expect(t, fresh == (Store{}), "a failed init touched the storage")
		fresh.capacity = 1
		testing.expect_value(t, init(&fresh, &g.r), Error.Invalid_Store)
		fresh = {}
		fresh.mapped = rawptr(uintptr(8))
		testing.expect_value(t, init(&fresh, &g.r), Error.Invalid_Store)
		fresh = {}
		fresh.live = 3
		testing.expect_value(t, init(&fresh, &g.r), Error.Invalid_Store)
		fresh = {}
		draining := g.r
		draining.state = .Draining
		testing.expect_value(t, init(&fresh, &draining), Error.Not_Ready)
		testing.expect_value(t, init(&fresh, &g.r), Error.None)
		testing.expect(t, fresh.pipeline == g.r.pipeline && fresh.initialized, "reinit capture")
		destroy(&fresh)
	}

	@(test)
	storage_guards :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		recs := zeros(2)
		defer delete(recs)
		_, e := upload(nil, recs)
		testing.expect_value(t, e, Error.Invalid_Store)
		testing.expect_value(t, validate_range(nil, 0, 1), Error.Invalid_Store)
		testing.expect_value(t, encode(nil, nil, 0, 1), Error.Invalid_Store)
		zero: Store
		_, e = upload(&zero, recs)
		testing.expect_value(t, e, Error.Not_Ready)
		testing.expect_value(t, validate_range(&zero, 0, 1), Error.Not_Ready)
		testing.expect_value(t, encode(&zero, nil, 0, 1), Error.Not_Ready)
		junk := Store{live = 5}
		_, e = upload(&junk, recs)
		testing.expect_value(t, e, Error.Invalid_Store)
		testing.expect_value(t, junk.live, 5) // rejected storage is never touched
		testing.expect_value(t, validate_range(&junk, 0, 1), Error.Invalid_Store)
		testing.expect_value(t, encode(&junk, nil, 0, 1), Error.Invalid_Store)
		// A zeroed renderer behind initialized storage: Not_Ready, live still cleared by upload.
		if !live_store(t, &g, 3) {
			return
		}
		saved := g.s.renderer
		blank := gpu.Renderer{}
		g.s.renderer = &blank
		_, e = upload(&g.s, recs)
		testing.expect_value(t, e, Error.Not_Ready)
		testing.expect_value(t, g.s.live, 0)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Not_Ready)
		testing.expect_value(t, encode(&g.s, nil, 0, 1), Error.Not_Ready)
		g.s.renderer = saved
	}

	@(test)
	owner_substitution :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		if !live_store(t, &g, 3) {
			return
		}
		recs := zeros(1)
		defer delete(recs)
		fake_dev := (^MTL.Device)(rawptr(FOREIGN_PTR))
		fake_pipe := (^MTL.RenderPipelineState)(rawptr(FOREIGN_PTR))
		// The renderer's device drifted: pointer comparison, nothing is messaged.
		real_dev := g.r.device
		g.r.device = fake_dev
		g.s.live = 3
		_, e := upload(&g.s, recs)
		testing.expect_value(t, e, Error.Wrong_Device)
		testing.expect_value(t, g.s.live, 0)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Wrong_Device)
		testing.expect_value(t, encode(&g.s, nil, 0, 1), Error.Wrong_Device)
		g.r.device = real_dev
		// The renderer's pipeline was replaced.
		real_pipe := g.r.pipeline
		g.r.pipeline = fake_pipe
		_, e = upload(&g.s, recs)
		testing.expect_value(t, e, Error.Wrong_Pipeline)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Wrong_Pipeline)
		testing.expect_value(t, encode(&g.s, nil, 0, 1), Error.Wrong_Pipeline)
		g.r.pipeline = real_pipe
		// Device precedes pipeline when both differ.
		g.r.device, g.r.pipeline = fake_dev, fake_pipe
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Wrong_Device)
		g.r.device, g.r.pipeline = real_dev, real_pipe
		// The captured values themselves substituted.
		saved_dev, saved_pipe := g.s.device, g.s.pipeline
		g.s.device = fake_dev
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Wrong_Device)
		g.s.device = saved_dev
		g.s.pipeline = fake_pipe
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Wrong_Pipeline)
		g.s.pipeline = saved_pipe
		g.s.live = 0
		_, e = upload(&g.s, recs)
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.None)
	}

	@(test)
	allocation_integrity :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		if !live_store(t, &g, 3) {
			return
		}
		recs := zeros(1)
		defer delete(recs)
		buffer, mapped, capacity := g.s.buffer, g.s.mapped, g.s.capacity
		g.s.mapped = nil
		check_alloc(t, &g, "nil mapping", .Mapping)
		restore_alloc(&g, buffer, mapped, capacity)
		g.s.capacity = -1
		check_alloc(t, &g, "negative capacity", .Overflow)
		restore_alloc(&g, buffer, mapped, capacity)
		g.s.capacity = 0
		check_alloc(t, &g, "zero capacity with buffer", .Mapping)
		restore_alloc(&g, buffer, mapped, capacity)
		g.s.capacity = int(buffer->length()) + 1
		check_alloc(t, &g, "capacity above the actual length", .Mapping)
		restore_alloc(&g, buffer, mapped, capacity)
		g.s.buffer = nil
		check_alloc(t, &g, "capacity without buffer", .Mapping)
		restore_alloc(&g, buffer, mapped, capacity)
		g.s.buffer, g.s.capacity = nil, 0
		check_alloc(t, &g, "mapping without buffer", .Mapping)
		restore_alloc(&g, buffer, mapped, capacity)
		test_set_limit(capacity - 1)
		check_alloc(t, &g, "capacity above the device limit", .Device_Limit)
		test_clear_limit()
		check_alloc(t, &g, "buffer on another device", .Wrong_Device, .Reuse_Foreign)
		check_alloc(t, &g, "buffer not shared", .Mapping, .Reuse_Mode)
		restore_alloc(&g, buffer, mapped, capacity)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.None)
	}

	restore_alloc :: proc(g: ^Rig, b: ^MTL.Buffer, mp: rawptr, c: int) {
		g.s.buffer, g.s.mapped, g.s.capacity, g.s.live = b, mp, c, 3
	}

	// All three operations report the same allocation error, and upload clears live. A fault is
	// re-armed before each operation because it fires once.
	check_alloc :: proc(t: ^testing.T, g: ^Rig, name: string, want: Error, fault := Fault_Kind.None) {
		g.s.live = 3
		test_arm(fault)
		_, e := upload(&g.s, nil)
		testing.expectf(t, e == want, "%s: upload %v, want %v", name, e, want)
		testing.expectf(t, g.s.live == 0, "%s: upload kept live", name)
		g.s.live = 3
		test_arm(fault)
		testing.expectf(t, validate_range(&g.s, 0, 1) == want, "%s: validate", name)
		test_arm(fault)
		testing.expectf(t, encode(&g.s, nil, 0, 1) == want, "%s: encode", name)
		testing.expectf(t, !test_armed(), "%s: the injected fault was not consumed", name)
		test_arm(.None)
	}

	@(test)
	upload_growth_and_counters :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		recs := zeros(600)
		defer delete(recs)
		Step :: struct {
			n:        int,
			delta:    Delta,
			capacity: int,
			released: int,
		}
		steps := [?]Step {
			{1, {1, 1, 32}, 4096, 0},
			{128, {0, 1, 4096}, 4096, 0},
			{129, {1, 1, 4128}, 8192, 1},
			{256, {0, 1, 8192}, 8192, 1},
			{257, {1, 1, 8224}, 16384, 2},
			{3, {0, 1, 96}, 16384, 2},
			{0, {}, 16384, 2},
			{500, {0, 1, 16000}, 16384, 2},
		}
		copies := 0
		for st, i in steps {
			d, e := upload(&g.s, recs[:st.n])
			testing.expectf(t, e == .None, "step %d: %v", i, e)
			testing.expectf(t, d == st.delta, "step %d: delta %v want %v", i, d, st.delta)
			testing.expectf(t, g.s.capacity == st.capacity, "step %d: capacity %d want %d", i, g.s.capacity, st.capacity)
			testing.expectf(t, g.s.live == st.n, "step %d: live %d", i, g.s.live)
			testing.expectf(t, g.h.released == st.released, "step %d: released %d want %d", i, g.h.released, st.released)
			if st.n > 0 {
				copies += 1
			}
			testing.expectf(t, g.h.copies == copies, "step %d: copies %d want %d", i, g.h.copies, copies)
		}
		testing.expect_value(t, g.h.acquired, 3)
		destroy(&g.s)
		testing.expect_value(t, g.h.released, 3)
	}

	@(test)
	upload_candidate_failures :: proc(t: ^testing.T) {
		Case :: struct {
			fault: Fault_Kind,
			want:  Error,
		}
		cases := [?]Case {
			{.Nil_Buffer, .Allocation},
			{.Cand_Foreign, .Wrong_Device},
			{.Cand_Mode, .Mapping},
			{.Cand_Short, .Allocation},
			{.Cand_Nil_Contents, .Mapping},
		}
		for c in cases {
			g: Rig
			defer rig_down(t, &g)
			if !rig_up(t, &g) {
				return
			}
			recs := zeros(300)
			defer delete(recs)
			// Creation: nothing is published and the retry succeeds.
			test_arm(c.fault)
			d, e := upload(&g.s, recs[:4])
			testing.expectf(t, e == c.want, "%v at creation: %v", c.fault, e)
			testing.expectf(t, d == (Delta{}), "%v at creation: delta %v", c.fault, d)
			testing.expectf(t, g.s.buffer == nil && g.s.mapped == nil && g.s.capacity == 0 && g.s.live == 0, "%v at creation: state", c.fault)
			testing.expectf(t, g.h.fired == 1, "%v at creation: fired %d", c.fault, g.h.fired)
			testing.expectf(t, g.h.acquired == g.h.released, "%v at creation: leaked candidate", c.fault)
			testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Invalid_Range)
			d, e = upload(&g.s, recs[:4])
			testing.expect_value(t, e, Error.None)
			testing.expect_value(t, d, Delta{1, 1, 128})
			// Growth: the old allocation stays, the prefix is invalid and the retry succeeds.
			old_buffer, old_mapped := g.s.buffer, g.s.mapped
			base_acq, base_rel := g.h.acquired, g.h.released
			test_arm(c.fault)
			d, e = upload(&g.s, recs[:200])
			testing.expectf(t, e == c.want, "%v at growth: %v", c.fault, e)
			testing.expectf(t, d == (Delta{}), "%v at growth: delta %v", c.fault, d)
			testing.expectf(t, g.s.buffer == old_buffer && g.s.mapped == old_mapped && g.s.capacity == 4096 && g.s.live == 0, "%v at growth: state", c.fault)
			testing.expectf(t, g.h.acquired - base_acq == 1 && g.h.released - base_rel == 1, "%v at growth: candidate not released exactly once", c.fault)
			testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Invalid_Range)
			d, e = upload(&g.s, recs[:200])
			testing.expect_value(t, e, Error.None)
			testing.expect_value(t, d, Delta{1, 1, 6400})
			testing.expect_value(t, g.s.capacity, 8192)
			testing.expect_value(t, validate_range(&g.s, 0, 200), Error.None)
		}
	}

	@(test)
	upload_empty_and_nil_data :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		q0 := g.h.queries
		d, e := upload(&g.s, nil)
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, d, Delta{})
		testing.expect_value(t, g.s.capacity, 0)
		testing.expect(t, g.s.buffer == nil, "empty upload allocated")
		testing.expect_value(t, g.h.queries - q0, 1) // the device limit is queried even for an empty upload
		testing.expect_value(t, count_events(&g, .Create), 0)
		// nil data with a positive length is rejected before any allocation or copy.
		d, e = upload(&g.s, nil_data(3))
		testing.expect_value(t, e, Error.Invalid_Data)
		testing.expect_value(t, d, Delta{})
		testing.expect_value(t, count_events(&g, .Create), 0)
		testing.expect_value(t, count_events(&g, .Copy), 0)
		testing.expect_value(t, g.h.copies, 0)
		// Sizing errors precede the data check.
		test_set_limit(64)
		_, e = upload(&g.s, nil_data(3))
		testing.expect_value(t, e, Error.Device_Limit)
		test_clear_limit()
		// An empty nil-data slice never reads the pointer, also with an allocation present.
		if !live_store(t, &g, 5) {
			return
		}
		d, e = upload(&g.s, nil_data(0))
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, d, Delta{})
		testing.expect_value(t, g.s.live, 0)
		testing.expect_value(t, g.s.capacity, 4096)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Invalid_Range)
		// Nil data with an existing allocation fails the same way and clears live.
		if !live_store(t, &g, 5) {
			return
		}
		_, e = upload(&g.s, nil_data(2))
		testing.expect_value(t, e, Error.Invalid_Data)
		testing.expect_value(t, g.s.live, 0)
		testing.expect_value(t, g.s.capacity, 4096)
	}

	@(test)
	device_limit_small_odd_zero_negative :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		recs := zeros(8)
		defer delete(recs)
		// A limit below the 4096 floor and not a multiple of the stride: capacity is the limit.
		test_set_limit(100)
		d, e := upload(&g.s, recs[:3])
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, d, Delta{1, 1, 96})
		testing.expect_value(t, g.s.capacity, 100)
		testing.expect_value(t, validate_range(&g.s, 0, 3), Error.None)
		d, e = upload(&g.s, recs[:4])
		testing.expect_value(t, e, Error.Device_Limit)
		testing.expect_value(t, d, Delta{})
		testing.expect_value(t, g.s.capacity, 100)
		testing.expect_value(t, g.s.live, 0)
		destroy(&g.s)
		testing.expect_value(t, init(&g.s, &g.r), Error.None)
		test_set_limit(0)
		_, e = upload(&g.s, nil)
		testing.expect_value(t, e, Error.None)
		_, e = upload(&g.s, recs[:1])
		testing.expect_value(t, e, Error.Device_Limit)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Invalid_Range)
		// A negative query result is an overflow before any arithmetic.
		test_set_limit(-1)
		_, e = upload(&g.s, recs[:1])
		testing.expect_value(t, e, Error.Overflow)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Overflow)
		test_clear_limit()
		testing.expect_value(t, g.h.acquired, 1)
	}

	@(test)
	read_rejections_have_no_native_effect :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		_, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		// Empty prefix: every range is Invalid_Range, even after a failed initial state.
		testing.expect_value(t, encode(&g.s, enc, 0, 1), Error.Invalid_Range)
		// An invalid encoder precedes an empty range.
		testing.expect_value(t, encode(&g.s, nil, 0, 1), Error.Invalid_Encoder)
		if !live_store(t, &g, 20) {
			return
		}
		capture_reset(&g)
		Range :: [2]int
		bad := [?]Range {
			{-1, 1}, {0, -1}, {0, 0}, {1, 1}, {7, 1}, {9, 1}, {21, 1}, {24, 1}, {16, 5}, {8, 13}, {0, 21},
			{0, max(int)}, {max(int), 1}, {min(int), 1}, {0, min(int)}, {8, max(int)}, {max(int) - 7, 1},
			{int(max(u32)), 1}, {int(max(u32)) + 1, 1}, {0, int(max(u32)) + 1}, {20, 1},
		}
		for r in bad {
			testing.expectf(t, validate_range(&g.s, r[0], r[1]) == .Invalid_Range, "validate %v", r)
			testing.expectf(t, encode(&g.s, enc, r[0], r[1]) == .Invalid_Range, "encode %v", r)
		}
		testing.expect_value(t, g.h.n, 0)
		// Valid spans: repeated, offset, edge.
		good := [?]Range{{0, 1}, {0, 20}, {8, 12}, {16, 4}, {8, 1}, {0, 1}}
		for r in good {
			testing.expectf(t, validate_range(&g.s, r[0], r[1]) == .None, "validate %v", r)
		}
		testing.expect_value(t, g.h.n, 0) // validate_range issues no command
		for r in good {
			testing.expectf(t, encode(&g.s, enc, r[0], r[1]) == .None, "encode %v", r)
		}
		testing.expect_value(t, count_events(&g, .Draw), len(good))
		testing.expect_value(t, g.h.n, 3 * len(good))
		testing.expect_value(t, g.s.live, 20) // reads never mutate
	}

	@(test)
	encoder_device_rejection :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		if !live_store(t, &g, 8) {
			return
		}
		_, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		capture_reset(&g)
		// The range is valid, only the reported encoder device differs (comparison identity only).
		testing.expect_value(t, validate_range(&g.s, 0, 8), Error.None)
		test_set_encoder_foreign(true)
		e := encode(&g.s, enc, 0, 8)
		testing.expectf(t, e == .Wrong_Device, "encoder device rejection: got %v", e)
		testing.expectf(t, g.h.n == 0, "encoder device rejection issued %d native calls", g.h.n)
		// Device rejection precedes range validation.
		testing.expect_value(t, encode(&g.s, enc, 3, 99), Error.Wrong_Device)
		testing.expect_value(t, g.h.n, 0)
		// Nil is still reported first.
		testing.expect_value(t, encode(&g.s, nil, 0, 8), Error.Invalid_Encoder)
		test_set_encoder_foreign(false)
		testing.expect_value(t, encode(&g.s, enc, 0, 8), Error.None)
		testing.expect_value(t, g.h.n, 3)
	}

	@(test)
	warm_paths_do_not_allocate :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		recs := zeros(200)
		defer delete(recs)
		if !live_store(t, &g, 200) {
			return
		}
		_, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		acquired, copies := g.h.acquired, g.h.copies
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = mem.tracking_allocator(&track)
			for _ in 0 ..< 50 {
				_, e := upload(&g.s, recs[:150]) // warm reuse
				if e != .None {
					testing.expect_value(t, e, Error.None)
					break
				}
				if validate_range(&g.s, 8, 100) != .None || encode(&g.s, enc, 8, 100) != .None {
					testing.expect(t, false, "warm read failed")
					break
				}
			}
		}
		testing.expect_value(t, track.total_allocation_count, 0)
		testing.expect_value(t, track.total_free_count, 0)
		testing.expect_value(t, g.h.acquired, acquired) // no creation on reuse
		testing.expect_value(t, g.h.copies - copies, 50) // one copy per rebuild
		// A cached frame re-encodes with no upload at all.
		copies = g.h.copies
		for _ in 0 ..< 10 {
			testing.expect_value(t, encode(&g.s, enc, 0, 150), Error.None)
		}
		testing.expect_value(t, g.h.copies, copies)
		testing.expect_value(t, g.h.acquired, acquired)
	}

	@(test)
	destroy_is_idempotent :: proc(t: ^testing.T) {
		destroy(nil)
		z: Store
		destroy(&z)
		testing.expect(t, z == (Store{}), "destroy of zero storage")
		// Uninitialized storage with stale pointers must never be messaged or released.
		junk := Store {
			buffer   = (^MTL.Buffer)(rawptr(FOREIGN_PTR)),
			mapped   = rawptr(FOREIGN_PTR),
			capacity = 64,
			live     = 2,
		}
		destroy(&junk)
		testing.expect(t, junk == (Store{}), "destroy of garbage storage")
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		if !live_store(t, &g, 10) {
			return
		}
		destroy(&g.s)
		testing.expect(t, g.s == (Store{}), "destroy zeroes every field")
		testing.expect_value(t, g.h.released, 1)
		destroy(&g.s)
		testing.expect_value(t, g.h.released, 1)
		// Destroy does not consult the renderer at all.
		testing.expect_value(t, init(&g.s, &g.r), Error.None)
		if !live_store(t, &g, 10) {
			return
		}
		real_dev := g.r.device
		g.r.device = (^MTL.Device)(rawptr(FOREIGN_PTR))
		g.r.state = .Draining
		destroy(&g.s)
		g.r.device = real_dev
		testing.expect_value(t, g.h.released, 2)
		// Reinit after destroy starts from fresh counters and capacity.
		g.r.state = .Ready
		testing.expect_value(t, init(&g.s, &g.r), Error.None)
		testing.expect_value(t, g.s.capacity, 0)
		testing.expect_value(t, validate_range(&g.s, 0, 1), Error.Invalid_Range)
	}
}
