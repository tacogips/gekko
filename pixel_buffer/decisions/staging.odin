package gekko_pixel_buffer_decisions

// Pure fixed-width staging planner and bounded retirement-gated staging state machine for the
// Copy path of pixel_buffer. No IO, allocator, GPU, CoreVideo, or test imports.
//
// The same mathematical contract is proved in pixel_buffer/optimization/Staging.lean,
// verified by keyed vector comparison (optimization/vectors), and replayed against
// pixel_buffer/optimization/staging.qnt (optimization/replay).

COPY_IDLE_MAX_BYTES :: u64(64 * 1024 * 1024) // 64 MiB idle cache cap per pool

Staging_Kind :: enum u8 {
	None   = 0,
	Linear = 1,
	Tiled  = 2,
}

Staging_Phase :: enum u8 {
	Empty  = 0,
	Idle   = 1,
	In_Use = 2,
}

Staging_Prep_Mode :: enum u8 {
	Unavailable = 0,
	Hit         = 1,
	Alloc_Empty = 2,
	Alloc_Evict = 3,
}

Staging_Plan :: struct {
	kind:          Staging_Kind,
	width:         u64,
	height:        u64,
	row_bytes:     u64,
	dst_pitch:     u64,
	backing_bytes: u64,
	contiguous:    bool,
}

Staging_Entry :: struct {
	phase:         Staging_Phase,
	kind:          Staging_Kind,
	width:         u64,
	height:        u64,
	dst_pitch:     u64,
	backing_bytes: u64,
	owner_slot:    u32,
	owner_gen:     u64,
	last_used_seq: u64,
}

Staging_State :: struct {
	capacity:           int,
	next_seq:           u64,
	in_use_count:       u64,
	idle_count:         u64,
	idle_bytes:         u64,
	live_bytes:         u64,
	high_water_entries: u64,
	high_water_bytes:   u64,
	entries:            [MAX_SLOTS]Staging_Entry,
}

Staging_Prep :: struct {
	mode:        Staging_Prep_Mode,
	index:       u32,
	evict_bytes: u64,
}

Staging_Effects :: struct {
	allocated:       u64,
	released:        u64,
	reused:          u64,
	evicted:         u64,
	parked:          u64,
	allocated_bytes: u64,
	released_bytes:  u64,
	release_mask:    u32, // bit i set iff staging.entries[i] just became Empty and native must release staging_res[i]
}

@(private = "file")
valid_capacity :: #force_inline proc "contextless" (c: int) -> bool {
	return c >= 1 && c <= MAX_SLOTS
}

@(private = "file")
valid_plan :: proc "contextless" (p: Staging_Plan) -> bool {
	if p.width < 1 || p.width > MAX_AXIS || p.height < 1 || p.height > MAX_AXIS {
		return false
	}
	row := 4 * p.width
	if p.row_bytes != row {
		return false
	}
	#partial switch p.kind {
	case .Linear:
		return p.dst_pitch >= row && p.dst_pitch <= COPY_PITCH_LIMIT && p.dst_pitch % 4 == 0 && p.backing_bytes == p.dst_pitch * p.height
	case .Tiled:
		return p.dst_pitch == row && p.backing_bytes == row * p.height && !p.contiguous
	}
	return false
}

@(private = "file")
sub_sat :: #force_inline proc "contextless" (a, b: u64) -> u64 {
	return a - b if a >= b else 0
}

// Compute the Copy staging plan for a validated (or arbitrary) Copy geometry and device limits.
// Invalid Copy inputs return the exact zero Staging_Plan (kind = .None).
plan_copy_staging :: proc "contextless" (
	w, h, src_pitch: u64,
	unified: bool,
	linear_align, max_buffer_len: u64,
	force_tiled: bool,
) -> Staging_Plan {
	if w < 1 || w > MAX_AXIS || h < 1 || h > MAX_AXIS {
		return {}
	}
	row := 4 * w
	if src_pitch < row || src_pitch > COPY_PITCH_LIMIT || src_pitch % 4 != 0 {
		return {}
	}
	align_ok := linear_align >= 4 && linear_align <= COPY_PITCH_LIMIT && (linear_align & (linear_align - 1)) == 0
	if !force_tiled && unified && align_ok {
		dst_pitch := ((row + linear_align - 1) / linear_align) * linear_align
		backing := dst_pitch * h
		if dst_pitch >= row && dst_pitch <= COPY_PITCH_LIMIT && backing <= max_buffer_len {
			return Staging_Plan {
				kind          = .Linear,
				width         = w,
				height        = h,
				row_bytes     = row,
				dst_pitch     = dst_pitch,
				backing_bytes = backing,
				contiguous    = src_pitch == row && dst_pitch == row,
			}
		}
	}
	return Staging_Plan {
		kind          = .Tiled,
		width         = w,
		height        = h,
		row_bytes     = row,
		dst_pitch     = row,
		backing_bytes = row * h,
		contiguous    = false,
	}
}

staging_open :: proc "contextless" (st: ^Staging_State, capacity: int) {
	st^ = {}
	if valid_capacity(capacity) {
		st.capacity = capacity
	}
}

// Read-only preparation: never mutates `st`.
// Priority 1: matching Idle entry (MRU, lowest index tie-break).
// Priority 2: lowest Empty entry.
// Priority 3: LRU Idle entry to evict (lowest index tie-break).
// Otherwise: Unavailable.
staging_prepare :: proc "contextless" (st: ^Staging_State, plan: Staging_Plan) -> Staging_Prep {
	if !valid_capacity(st.capacity) || !valid_plan(plan) {
		return {mode = .Unavailable}
	}
	hit_idx := -1
	hit_seq: u64
	for i in 0 ..< st.capacity {
		e := st.entries[i]
		if e.phase == .Idle && e.kind == plan.kind && e.width == plan.width && e.height == plan.height && e.dst_pitch == plan.dst_pitch {
			if hit_idx < 0 || e.last_used_seq > hit_seq {
				hit_idx = i
				hit_seq = e.last_used_seq
			}
		}
	}
	if hit_idx >= 0 {
		return {mode = .Hit, index = u32(hit_idx), evict_bytes = 0}
	}
	for i in 0 ..< st.capacity {
		if st.entries[i].phase == .Empty {
			return {mode = .Alloc_Empty, index = u32(i), evict_bytes = 0}
		}
	}
	evict_idx := -1
	evict_seq: u64
	for i in 0 ..< st.capacity {
		e := st.entries[i]
		if e.phase == .Idle {
			if evict_idx < 0 || e.last_used_seq < evict_seq {
				evict_idx = i
				evict_seq = e.last_used_seq
			}
		}
	}
	if evict_idx >= 0 {
		return {mode = .Alloc_Evict, index = u32(evict_idx), evict_bytes = st.entries[evict_idx].backing_bytes}
	}
	return {mode = .Unavailable}
}

staging_evict_for_miss :: proc "contextless" (st: ^Staging_State, prep: Staging_Prep) -> Staging_Effects {
	if !valid_capacity(st.capacity) || prep.mode != .Alloc_Evict || u64(prep.index) >= u64(st.capacity) {
		return {}
	}
	e := &st.entries[prep.index]
	if e.phase != .Idle {
		return {}
	}
	bytes := e.backing_bytes
	e^ = {}
	st.idle_count = sub_sat(st.idle_count, 1)
	st.idle_bytes = sub_sat(st.idle_bytes, bytes)
	st.live_bytes = sub_sat(st.live_bytes, bytes)
	return Staging_Effects {
		released       = 1,
		evicted        = 1,
		released_bytes = bytes,
		release_mask   = u32(1) << prep.index,
	}
}

staging_commit :: proc "contextless" (st: ^Staging_State, prep: Staging_Prep, plan: Staging_Plan, slot: u32, gen: u64) -> Staging_Effects {
	if !valid_capacity(st.capacity) || !valid_plan(plan) || u64(prep.index) >= u64(st.capacity) || u64(slot) >= u64(st.capacity) || gen == 0 {
		return {}
	}
	for i in 0 ..< st.capacity {
		if st.entries[i].phase == .In_Use && st.entries[i].owner_slot == slot {
			return {}
		}
	}
	e := &st.entries[prep.index]
	#partial switch prep.mode {
	case .Hit:
		if e.phase != .Idle || e.kind != plan.kind || e.width != plan.width || e.height != plan.height || e.dst_pitch != plan.dst_pitch || e.backing_bytes != plan.backing_bytes {
			return {}
		}
		e.phase = .In_Use
		e.owner_slot = slot
		e.owner_gen = gen
		st.idle_count = sub_sat(st.idle_count, 1)
		st.in_use_count += 1
		st.idle_bytes = sub_sat(st.idle_bytes, e.backing_bytes)
		return {reused = 1}
	case .Alloc_Empty, .Alloc_Evict:
		if e.phase != .Empty {
			return {}
		}
		e^ = Staging_Entry {
			phase         = .In_Use,
			kind          = plan.kind,
			width         = plan.width,
			height        = plan.height,
			dst_pitch     = plan.dst_pitch,
			backing_bytes = plan.backing_bytes,
			owner_slot    = slot,
			owner_gen     = gen,
			last_used_seq = 0,
		}
		st.in_use_count += 1
		st.live_bytes += plan.backing_bytes
		st.high_water_entries = max(st.high_water_entries, st.in_use_count + st.idle_count)
		st.high_water_bytes = max(st.high_water_bytes, st.live_bytes)
		return {allocated = 1, allocated_bytes = plan.backing_bytes}
	}
	return {}
}

staging_abort :: proc "contextless" (
	st: ^Staging_State,
	prep: Staging_Prep,
	allocated_fresh: bool,
	invalid_reused: bool,
	plan: Staging_Plan,
) -> Staging_Effects {
	if !valid_capacity(st.capacity) || u64(prep.index) >= u64(st.capacity) || (allocated_fresh && invalid_reused) {
		return {}
	}
	if allocated_fresh {
		if (prep.mode != .Alloc_Empty && prep.mode != .Alloc_Evict) || st.entries[prep.index].phase != .Empty || !valid_plan(plan) {
			return {}
		}
		return Staging_Effects {
			allocated       = 1,
			released        = 1,
			allocated_bytes = plan.backing_bytes,
			released_bytes  = plan.backing_bytes,
			release_mask    = 0,
		}
	}
	if invalid_reused {
		if prep.mode != .Hit || st.entries[prep.index].phase != .Idle {
			return {}
		}
		bytes := st.entries[prep.index].backing_bytes
		st.entries[prep.index] = {}
		st.idle_count = sub_sat(st.idle_count, 1)
		st.idle_bytes = sub_sat(st.idle_bytes, bytes)
		st.live_bytes = sub_sat(st.live_bytes, bytes)
		return Staging_Effects {
			released       = 1,
			released_bytes = bytes,
			release_mask   = u32(1) << prep.index,
		}
	}
	return {}
}

staging_retire :: proc "contextless" (st: ^Staging_State, entry_idx: u32, slot: u32, gen: u64) -> Staging_Effects {
	if !valid_capacity(st.capacity) || u64(entry_idx) >= u64(st.capacity) || u64(slot) >= u64(st.capacity) || gen == 0 {
		return {}
	}
	e := &st.entries[entry_idx]
	if e.phase != .In_Use || e.owner_slot != slot || e.owner_gen != gen {
		return {}
	}
	bytes := e.backing_bytes
	if bytes > COPY_IDLE_MAX_BYTES {
		e^ = {}
		st.in_use_count = sub_sat(st.in_use_count, 1)
		st.live_bytes = sub_sat(st.live_bytes, bytes)
		return Staging_Effects {
			released       = 1,
			released_bytes = bytes,
			release_mask   = u32(1) << entry_idx,
		}
	}
	fx: Staging_Effects
	for _ in 0 ..< st.capacity {
		if st.idle_bytes <= COPY_IDLE_MAX_BYTES - bytes {
			break
		}
		vic_idx := -1
		vic_seq: u64
		for i in 0 ..< st.capacity {
			cand := st.entries[i]
			if cand.phase == .Idle {
				if vic_idx < 0 || cand.last_used_seq < vic_seq {
					vic_idx = i
					vic_seq = cand.last_used_seq
				}
			}
		}
		if vic_idx < 0 {
			break
		}
		vb := st.entries[vic_idx].backing_bytes
		st.entries[vic_idx] = {}
		st.idle_count = sub_sat(st.idle_count, 1)
		st.idle_bytes = sub_sat(st.idle_bytes, vb)
		st.live_bytes = sub_sat(st.live_bytes, vb)
		fx.released += 1
		fx.evicted += 1
		fx.released_bytes += vb
		fx.release_mask |= u32(1) << u32(vic_idx)
	}
	seq := st.next_seq + 1 if st.next_seq < max(u64) else max(u64)
	st.next_seq = seq
	e.phase = .Idle
	e.owner_slot = 0
	e.owner_gen = 0
	e.last_used_seq = seq
	st.in_use_count = sub_sat(st.in_use_count, 1)
	st.idle_count += 1
	st.idle_bytes += bytes
	fx.parked = 1
	return fx
}

staging_close :: proc "contextless" (st: ^Staging_State) -> Staging_Effects {
	if !valid_capacity(st.capacity) {
		st^ = {}
		return {}
	}
	if st.in_use_count != 0 {
		return {}
	}
	fx: Staging_Effects
	for i in 0 ..< st.capacity {
		if st.entries[i].phase == .Idle {
			fx.released += 1
			fx.released_bytes += st.entries[i].backing_bytes
			fx.release_mask |= u32(1) << u32(i)
		}
	}
	st^ = {}
	return fx
}

// Structural well-formedness for coupled pool ledger + staging state + zero-safe slot map.
staging_invariant :: proc "contextless" (
	pool: ^State,
	st: ^Staging_State,
	slot_to_entry_plus1: ^[MAX_SLOTS]u32,
) -> (ok: bool, why: string) {
	if pool_ok, pool_why := invariant(pool); !pool_ok {
		return false, pool_why
	}
	if pool.active_owner == 0 {
		if st.capacity != 0 || st.in_use_count != 0 || st.idle_count != 0 || st.idle_bytes != 0 || st.live_bytes != 0 {
			return false, "closed pool has non-empty staging"
		}
		for i in 0 ..< MAX_SLOTS {
			if st.entries[i] != {} {
				return false, "closed pool has populated staging entry"
			}
			if slot_to_entry_plus1 != nil && slot_to_entry_plus1[i] != 0 {
				return false, "closed pool has non-zero slot mapping"
			}
		}
		return true, ""
	}
	if st.capacity != pool.capacity || !valid_capacity(st.capacity) {
		return false, "staging capacity mismatch"
	}
	in_use: u64
	idle: u64
	idle_b: u64
	live_b: u64
	seen_owners: u32
	for i in 0 ..< MAX_SLOTS {
		e := st.entries[i]
		if i >= st.capacity {
			if e != {} {
				return false, "staging entry beyond capacity is not clear"
			}
			continue
		}
		switch e.phase {
		case .Empty:
			if e != {} {
				return false, "empty staging entry has non-zero fields"
			}
		case .Idle:
			if e.kind != .Linear && e.kind != .Tiled {
				return false, "idle staging entry has invalid kind"
			}
			if e.owner_slot != 0 || e.owner_gen != 0 {
				return false, "idle staging entry has owner"
			}
			if e.backing_bytes == 0 || e.backing_bytes > COPY_IDLE_MAX_BYTES {
				return false, "idle staging entry backing bytes out of range"
			}
			idle += 1
			idle_b += e.backing_bytes
			live_b += e.backing_bytes
		case .In_Use:
			if e.kind != .Linear && e.kind != .Tiled {
				return false, "in-use staging entry has invalid kind"
			}
			if u64(e.owner_slot) >= u64(st.capacity) || e.owner_gen == 0 {
				return false, "in-use staging entry has invalid owner"
			}
			if e.backing_bytes == 0 {
				return false, "in-use staging entry has zero backing bytes"
			}
			bit := u32(1) << e.owner_slot
			if seen_owners & bit != 0 {
				return false, "duplicate owner slot in staging table"
			}
			seen_owners |= bit
			sl := pool.slots[e.owner_slot]
			if sl.phase == .Vacant || sl.path != .Copy || sl.gen != e.owner_gen {
				return false, "in-use staging entry does not match live copy slot"
			}
			if slot_to_entry_plus1 != nil && slot_to_entry_plus1[e.owner_slot] != u32(i) + 1 {
				return false, "in-use staging entry disagrees with slot mapping"
			}
			in_use += 1
			live_b += e.backing_bytes
		}
	}
	if in_use != st.in_use_count || idle != st.idle_count {
		return false, "staging entry count mismatch"
	}
	if in_use + idle > u64(st.capacity) {
		return false, "staging occupancy exceeds capacity"
	}
	if idle_b != st.idle_bytes || live_b != st.live_bytes {
		return false, "staging byte count mismatch"
	}
	if st.idle_bytes > COPY_IDLE_MAX_BYTES {
		return false, "staging idle bytes exceed cap"
	}
	if in_use + idle > st.high_water_entries || st.live_bytes > st.high_water_bytes {
		return false, "staging live usage exceeds high water"
	}
	if slot_to_entry_plus1 != nil {
		for s in 0 ..< MAX_SLOTS {
			m := slot_to_entry_plus1[s]
			sl := pool.slots[s]
			if s >= pool.capacity || sl.phase == .Vacant || sl.path != .Copy {
				if m != 0 {
					return false, "non-copy or vacant slot mapped to staging entry"
				}
			} else {
				if m == 0 || u64(m - 1) >= u64(st.capacity) {
					return false, "live copy slot missing valid staging entry"
				}
				e := st.entries[m - 1]
				if e.phase != .In_Use || e.owner_slot != u32(s) || e.owner_gen != sl.gen {
					return false, "live copy slot mapped to wrong staging entry"
				}
			}
		}
	}
	return true, ""
}
