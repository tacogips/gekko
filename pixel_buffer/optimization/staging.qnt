// Coupled finite model of the pixel_buffer lease lifecycle and copy staging cache
// (pixel_buffer/optimization/design.md, Sections 3, 4, and 5.3).
//
// Models capacity in {1, 2, 3} with exact production COPY_IDLE_MAX_BYTES = 67,108,864 (64 MiB),
// zero-safe slot_to_entry_plus1 mapping, production-scale geometry palette G0..G5, and a
// full-lifetime content-corruption oracle (written_frame_id vs slot_expected_frame across all
// live Copy phases Ready, Bound, and In_Flight).
//
// pixel_buffer/optimization/replay drives the real Odin dec.apply, dec.plan_copy_staging, and
// dec.staging_* procedures from the action record `act` alone and checks exact state, effect,
// release_mask, slot_to_entry_plus1, frame_id, and physical/logical ledger equality at every step.
module staging {
  type Fx = {
    epoch: int, pa: int, pr: int, ia: int, ir: int,
    ma: int, mr: int, ca: int, cr: int, sub: int, fl: int
  }
  type Sl = { ph: int, gen: int, path: int }
  type Tk = { o: int, g: int, s: int }
  type PoolS = { last: int, owner: int, cap: int, sl: List[Sl] }
  type PoolR = { s: PoolS, st: int, idx: int, tk: Tk, path: int, fx: Fx }

  type Plan = {
    kind: int, width: int, height: int, row_bytes: int,
    dst_pitch: int, backing_bytes: int, contiguous: bool
  }
  type Prep = { mode: int, index: int, evict_bytes: int }
  type StEntry = {
    phase: int, kind: int, width: int, height: int, dst_pitch: int,
    backing_bytes: int, owner_slot: int, owner_gen: int, last_used_seq: int
  }
  type StState = {
    cap: int, next_seq: int, in_use: int, idle: int,
    idle_bytes: int, live_bytes: int, hw_entries: int, hw_bytes: int,
    entries: List[StEntry]
  }
  type StFx = {
    allocated: int, released: int, reused: int, evicted: int, parked: int,
    allocated_bytes: int, released_bytes: int, release_mask: int
  }

  type Action = {
    op: str,
    capArg: int,
    srcPath: int,
    geom: int,
    forceTiled: bool,
    fault: int,
    slot: int,
    stale: bool,
    cmd: int
  }

  // ---- constants (exact production values) ----------------------------------------
  pure val COPY_IDLE_MAX_BYTES: int = 67108864
  pure val MAX_AXIS: int = 16384
  pure val COPY_PITCH_LIMIT: int = 65536
  pure val LINEAR_ALIGN: int = 16
  pure val MAX_BUFFER_LEN: int = 21474836480
  pure val MAXU: int = 18446744073709551615

  pure val noFx: Fx = {
    epoch: 0, pa: 0, pr: 0, ia: 0, ir: 0,
    ma: 0, mr: 0, ca: 0, cr: 0, sub: 0, fl: 0
  }
  pure val vac: Sl = { ph: 0, gen: 0, path: 0 }
  pure val tk0: Tk = { o: 0, g: 0, s: 0 }
  pure val closedPool: PoolS = { last: 0, owner: 0, cap: 0, sl: [vac, vac, vac] }

  pure val zeroPlan: Plan = {
    kind: 0, width: 0, height: 0, row_bytes: 0,
    dst_pitch: 0, backing_bytes: 0, contiguous: false
  }
  pure val zeroPrep: Prep = { mode: 0, index: 0, evict_bytes: 0 }
  pure val emptyEntry: StEntry = {
    phase: 0, kind: 0, width: 0, height: 0, dst_pitch: 0,
    backing_bytes: 0, owner_slot: 0, owner_gen: 0, last_used_seq: 0
  }
  pure val closedSt: StState = {
    cap: 0, next_seq: 0, in_use: 0, idle: 0,
    idle_bytes: 0, live_bytes: 0, hw_entries: 0, hw_bytes: 0,
    entries: [emptyEntry, emptyEntry, emptyEntry]
  }
  pure val zeroStFx: StFx = {
    allocated: 0, released: 0, reused: 0, evicted: 0, parked: 0,
    allocated_bytes: 0, released_bytes: 0, release_mask: 0
  }

  pure val initAct: Action = {
    op: "init", capArg: 0, srcPath: 1, geom: 0, forceTiled: false,
    fault: 0, slot: 0, stale: false, cmd: 0
  }

  // ---- state variables ------------------------------------------------------------
  var act: Action
  var status: int
  var idx: int
  var tk: Tk
  var path: int
  var fx: Fx
  var tot: Fx
  var pool: PoolS
  var st: StState
  var prep: Prep
  var st_fx: StFx
  var slot_to_entry_plus1: List[int]
  var next_frame_id: int
  var written_frame_id: List[int]
  var slot_expected_frame: List[int]
  var phys_alloc: int
  var phys_rel: int
  var phys_alloc_bytes: int
  var phys_rel_bytes: int
  var log_up_acq: int
  var log_up_rel: int

  // ---- pure helpers ---------------------------------------------------------------
  pure def b2i(b: bool): int = if (b) 1 else 0

  pure def bitOf(i: int): int =
    if (i == 0) 1 else if (i == 1) 2 else if (i == 2) 4 else 0

  // Disjoint or idempotent bitmask OR over 3 bits (0..7).
  pure def bitOr3(a: int, b: int): int = {
    val b0 = if ((a % 2 == 1) or (b % 2 == 1)) 1 else 0
    val b1 = if (((a / 2) % 2 == 1) or ((b / 2) % 2 == 1)) 2 else 0
    val b2 = if (((a / 4) % 2 == 1) or ((b / 4) % 2 == 1)) 4 else 0
    b0 + b1 + b2
  }

  pure def addFx(a: Fx, b: Fx): Fx = {
    epoch: a.epoch + b.epoch, pa: a.pa + b.pa, pr: a.pr + b.pr,
    ia: a.ia + b.ia, ir: a.ir + b.ir, ma: a.ma + b.ma, mr: a.mr + b.mr,
    ca: a.ca + b.ca, cr: a.cr + b.cr, sub: a.sub + b.sub, fl: a.fl + b.fl
  }

  pure def addStFx(a: StFx, b: StFx): StFx = {
    allocated: a.allocated + b.allocated,
    released: a.released + b.released,
    reused: a.reused + b.reused,
    evicted: a.evicted + b.evicted,
    parked: a.parked + b.parked,
    allocated_bytes: a.allocated_bytes + b.allocated_bytes,
    released_bytes: a.released_bytes + b.released_bytes,
    release_mask: bitOr3(a.release_mask, b.release_mask)
  }

  // Concrete production-scale geometry palette G0..G5.
  pure def geomW(g: int): int =
    if (g == 0) 1920
    else if (g == 1) 3840
    else if (g == 2) 4096
    else if (g == 3) 5120
    else if (g == 4) 1280
    else 7

  pure def geomH(g: int): int =
    if (g == 0) 1080
    else if (g == 1) 2160
    else if (g == 2) 4096
    else if (g == 3) 4096
    else if (g == 4) 720
    else 5

  pure def geomSrcPitch(g: int): int = 4 * geomW(g)

  pure def planCopy(g: int, forceTiled: bool): Plan = {
    val w = geomW(g)
    val h = geomH(g)
    val sp = geomSrcPitch(g)
    val row = 4 * w
    val dpLin = ((row + LINEAR_ALIGN - 1) / LINEAR_ALIGN) * LINEAR_ALIGN
    val bbLin = dpLin * h
    if (not(forceTiled) and dpLin <= COPY_PITCH_LIMIT and bbLin <= MAX_BUFFER_LEN) {
      kind: 1, width: w, height: h, row_bytes: row,
      dst_pitch: dpLin, backing_bytes: bbLin,
      contiguous: (sp == row and dpLin == row)
    } else {
      kind: 2, width: w, height: h, row_bytes: row,
      dst_pitch: row, backing_bytes: row * h,
      contiguous: false
    }
  }

  // ---- 3-slot pool lifecycle (matching pixel_buffer/decisions/decisions.odin) -----
  pure def rej(s: PoolS, c: int): PoolR = { s: s, st: c, idx: 0, tk: tk0, path: 0, fx: noFx }
  pure def setSlot(s: PoolS, i: int, v: Sl): PoolS = { ...s, sl: s.sl.replaceAt(i, v) }
  pure def vacOf(x: Sl): Sl = { ph: 0, gen: x.gen, path: 0 }
  pure def relFx(x: Sl, cm: int, sub: int): Fx =
    { ...noFx, ir: 1, mr: 1, cr: cm, sub: sub, fl: if (x.path == 1) 1 else 0 }

  pure def pickSlot(s: PoolS): int =
    if (s.cap > 0 and s.sl.nth(0).ph == 0 and s.sl.nth(0).gen < MAXU) 0
    else if (s.cap > 1 and s.sl.nth(1).ph == 0 and s.sl.nth(1).gen < MAXU) 1
    else if (s.cap > 2 and s.sl.nth(2).ph == 0 and s.sl.nth(2).gen < MAXU) 2
    else 3

  pure def anyVacant(s: PoolS): bool =
    (s.cap > 0 and s.sl.nth(0).ph == 0) or
    (s.cap > 1 and s.sl.nth(1).ph == 0) or
    (s.cap > 2 and s.sl.nth(2).ph == 0)

  pure def anyLive(s: PoolS): bool =
    s.sl.nth(0).ph != 0 or s.sl.nth(1).ph != 0 or s.sl.nth(2).ph != 0

  pure def gateTicket(s: PoolS, t: Tk): int =
    if (t.o != s.owner) 1
    else if (t.s < 0 or t.s >= s.cap) 16
    else if (t.g == 0) 16
    else if (t.g != s.sl.nth(t.s).gen) 16
    else if (s.sl.nth(t.s).ph == 0) 17
    else 0

  pure def afStatus(af: int): int =
    if (af == 1) 12 else if (af == 2) 13 else if (af == 3) 14 else if (af == 4) 7 else 15

  pure def poolOpen(s: PoolS, capArg: int): PoolR =
    if (s.owner != 0) rej(s, 3)
    else if (capArg < 1 or capArg > 3) rej(s, 4)
    else if (s.last == MAXU) rej(s, 11)
    else {
      s: { last: s.last + 1, owner: s.last + 1, cap: capArg, sl: [vac, vac, vac] },
      st: 0, idx: 0, tk: tk0, path: 0,
      fx: { ...noFx, epoch: 1, pa: 5 }
    }

  pure def poolDestroy(s: PoolS): PoolR =
    if (s.owner == 0) rej(s, 0)
    else if (anyLive(s)) rej(s, 3)
    else {
      s: { last: s.last, owner: 0, cap: 0, sl: [vac, vac, vac] },
      st: 0, idx: 0, tk: tk0, path: 0,
      fx: { ...noFx, pr: 5 }
    }

  pure def poolAcquire(s: PoolS, layPath: int, afail: int, part: bool): PoolR =
    if (s.owner == 0) rej(s, 2)
    else {
      val i = pickSlot(s)
      if (i == 3) rej(s, if (anyVacant(s)) 11 else 10)
      else if (afail != 0) {
        s: s, st: afStatus(afail), idx: 0, tk: tk0, path: 0,
        fx: { ...noFx, ia: 1, ir: 1, ma: b2i(part), mr: b2i(part), fl: if (layPath == 1) 1 else 0 }
      } else {
        val g = s.sl.nth(i).gen + 1
        {
          s: setSlot(s, i, { ph: 1, gen: g, path: layPath }),
          st: 0, idx: i, tk: { o: s.owner, g: g, s: i }, path: layPath,
          fx: { ...noFx, ia: 1, ma: 1 }
        }
      }
    }

  pure def poolDraw(s: PoolS, t: Tk): PoolR =
    if (s.owner == 0) rej(s, 2)
    else {
      val gt = gateTicket(s, t)
      if (gt != 0) rej(s, gt)
      else {
        val x = s.sl.nth(t.s)
        if (x.ph != 1) rej(s, 18)
        else {
          s: setSlot(s, t.s, { ph: 2, gen: x.gen, path: x.path }),
          st: 0, idx: 0, tk: tk0, path: x.path,
          fx: { ...noFx, ca: 1 }
        }
      }
    }

  pure def poolCancel(s: PoolS, t: Tk, cmd: int): PoolR =
    if (s.owner == 0) rej(s, 2)
    else {
      val gt = gateTicket(s, t)
      if (gt != 0) rej(s, gt)
      else {
        val x = s.sl.nth(t.s)
        if (x.ph == 1)
          { s: setSlot(s, t.s, vacOf(x)), st: 0, idx: 0, tk: tk0, path: 0, fx: relFx(x, 0, 0) }
        else if (x.ph == 2 and cmd == 0)
          { s: setSlot(s, t.s, vacOf(x)), st: 0, idx: 0, tk: tk0, path: 0, fx: relFx(x, 1, 0) }
        else rej(s, 18)
      }
    }

  pure def poolPoll(s: PoolS, t: Tk, cmd: int): PoolR =
    if (s.owner == 0) rej(s, 2)
    else {
      val gt = gateTicket(s, t)
      if (gt != 0) rej(s, gt)
      else {
        val x = s.sl.nth(t.s)
        if (x.ph == 1) rej(s, 18)
        else if (cmd == 1)
          (if (x.ph == 2)
            { s: setSlot(s, t.s, { ph: 3, gen: x.gen, path: x.path }), st: 21, idx: 0, tk: tk0, path: 0,
              fx: { ...noFx, sub: 1 } }
           else rej(s, 21))
        else if (cmd == 2 or cmd == 3)
          { s: setSlot(s, t.s, vacOf(x)), st: if (cmd == 2) 0 else 22, idx: 0, tk: tk0, path: 0,
            fx: relFx(x, 1, if (x.ph == 2) 1 else 0) }
        else rej(s, 21)
      }
    }

  // ---- staging state machine (matching pixel_buffer/decisions/staging.odin) -------
  pure def stOpen(c: int): StState =
    if (c >= 1 and c <= 3) { ...closedSt, cap: c } else closedSt

  pure def matchesPlan(e: StEntry, p: Plan): bool =
    e.phase == 1 and e.kind == p.kind and e.width == p.width and
    e.height == p.height and e.dst_pitch == p.dst_pitch

  pure def findHit(s: StState, p: Plan): int = {
    val m0 = s.cap > 0 and matchesPlan(s.entries.nth(0), p)
    val m1 = s.cap > 1 and matchesPlan(s.entries.nth(1), p)
    val m2 = s.cap > 2 and matchesPlan(s.entries.nth(2), p)
    val b0 = if (m0) 0 else -1
    val b1 = if (m1 and (b0 < 0 or s.entries.nth(1).last_used_seq > s.entries.nth(b0).last_used_seq)) 1 else b0
    if (m2 and (b1 < 0 or s.entries.nth(2).last_used_seq > s.entries.nth(b1).last_used_seq)) 2 else b1
  }

  pure def findEmpty(s: StState): int =
    if (s.cap > 0 and s.entries.nth(0).phase == 0) 0
    else if (s.cap > 1 and s.entries.nth(1).phase == 0) 1
    else if (s.cap > 2 and s.entries.nth(2).phase == 0) 2
    else -1

  pure def findLruIdle(s: StState): int = {
    val i0 = s.cap > 0 and s.entries.nth(0).phase == 1
    val i1 = s.cap > 1 and s.entries.nth(1).phase == 1
    val i2 = s.cap > 2 and s.entries.nth(2).phase == 1
    val b0 = if (i0) 0 else -1
    val b1 = if (i1 and (b0 < 0 or s.entries.nth(1).last_used_seq < s.entries.nth(b0).last_used_seq)) 1 else b0
    if (i2 and (b1 < 0 or s.entries.nth(2).last_used_seq < s.entries.nth(b1).last_used_seq)) 2 else b1
  }

  pure def stPrepare(s: StState, p: Plan): Prep =
    if (s.cap < 1 or s.cap > 3 or p.kind == 0) zeroPrep
    else {
      val hi = findHit(s, p)
      if (hi >= 0) { mode: 1, index: hi, evict_bytes: 0 }
      else {
        val ei = findEmpty(s)
        if (ei >= 0) { mode: 2, index: ei, evict_bytes: 0 }
        else {
          val vi = findLruIdle(s)
          if (vi >= 0) { mode: 3, index: vi, evict_bytes: s.entries.nth(vi).backing_bytes }
          else zeroPrep
        }
      }
    }

  pure def stEvictForMiss(s: StState, pr: Prep): (StState, StFx) =
    if (s.cap < 1 or s.cap > 3 or pr.mode != 3 or pr.index < 0 or pr.index >= s.cap) (s, zeroStFx)
    else {
      val e = s.entries.nth(pr.index)
      if (e.phase != 1) (s, zeroStFx)
      else {
        val b = e.backing_bytes
        val s2 = {
          ...s,
          entries: s.entries.replaceAt(pr.index, emptyEntry),
          idle: s.idle - 1,
          idle_bytes: s.idle_bytes - b,
          live_bytes: s.live_bytes - b
        }
        val f2 = { ...zeroStFx, released: 1, evicted: 1, released_bytes: b, release_mask: bitOf(pr.index) }
        (s2, f2)
      }
    }

  pure def stCommit(s: StState, pr: Prep, p: Plan, slot: int, gen: int): (StState, StFx) =
    if (s.cap < 1 or s.cap > 3 or p.kind == 0 or pr.index < 0 or pr.index >= s.cap or slot < 0 or slot >= s.cap or gen == 0)
      (s, zeroStFx)
    else if (pr.mode == 1) {
      val e = s.entries.nth(pr.index)
      if (not(matchesPlan(e, p)) or e.backing_bytes != p.backing_bytes) (s, zeroStFx)
      else {
        val e2 = { ...e, phase: 2, owner_slot: slot, owner_gen: gen }
        val s2 = {
          ...s,
          entries: s.entries.replaceAt(pr.index, e2),
          idle: s.idle - 1,
          in_use: s.in_use + 1,
          idle_bytes: s.idle_bytes - e.backing_bytes
        }
        (s2, { ...zeroStFx, reused: 1 })
      }
    } else if (pr.mode == 2 or pr.mode == 3) {
      val e = s.entries.nth(pr.index)
      if (e.phase != 0) (s, zeroStFx)
      else {
        val e2: StEntry = {
          phase: 2, kind: p.kind, width: p.width, height: p.height,
          dst_pitch: p.dst_pitch, backing_bytes: p.backing_bytes,
          owner_slot: slot, owner_gen: gen, last_used_seq: 0
        }
        val in2 = s.in_use + 1
        val live2 = s.live_bytes + p.backing_bytes
        val occ2 = in2 + s.idle
        val s2 = {
          ...s,
          entries: s.entries.replaceAt(pr.index, e2),
          in_use: in2,
          live_bytes: live2,
          hw_entries: if (occ2 > s.hw_entries) occ2 else s.hw_entries,
          hw_bytes: if (live2 > s.hw_bytes) live2 else s.hw_bytes
        }
        (s2, { ...zeroStFx, allocated: 1, allocated_bytes: p.backing_bytes })
      }
    } else (s, zeroStFx)

  pure def stAbort(s: StState, pr: Prep, af: bool, ir: bool, p: Plan): (StState, StFx) =
    if (s.cap < 1 or s.cap > 3 or pr.index < 0 or pr.index >= s.cap or (af and ir))
      (s, zeroStFx)
    else if (af)
      (if (p.kind == 0) (s, zeroStFx)
       else (s, { ...zeroStFx, allocated: 1, released: 1, allocated_bytes: p.backing_bytes, released_bytes: p.backing_bytes }))
    else if (ir) {
      val e = s.entries.nth(pr.index)
      if (pr.mode != 1 or e.phase != 1) (s, zeroStFx)
      else {
        val b = e.backing_bytes
        val s2 = {
          ...s,
          entries: s.entries.replaceAt(pr.index, emptyEntry),
          idle: s.idle - 1,
          idle_bytes: s.idle_bytes - b,
          live_bytes: s.live_bytes - b
        }
        (s2, { ...zeroStFx, released: 1, released_bytes: b, release_mask: bitOf(pr.index) })
      }
    } else (s, zeroStFx)

  // One budget-eviction step inside staging_retire (at most 3 iterations for cap <= 3).
  pure def evictOneIdle(s: StState, f: StFx, needBytes: int): (StState, StFx) =
    if (s.idle_bytes + needBytes <= COPY_IDLE_MAX_BYTES) (s, f)
    else {
      val v = findLruIdle(s)
      if (v < 0) (s, f)
      else {
        val vb = s.entries.nth(v).backing_bytes
        val s2 = {
          ...s,
          entries: s.entries.replaceAt(v, emptyEntry),
          idle: s.idle - 1,
          idle_bytes: s.idle_bytes - vb,
          live_bytes: s.live_bytes - vb
        }
        val f2 = addStFx(f, { ...zeroStFx, released: 1, evicted: 1, released_bytes: vb, release_mask: bitOf(v) })
        (s2, f2)
      }
    }

  pure def stRetire(s: StState, entryIdx: int, slot: int, gen: int): (StState, StFx) =
    if (s.cap < 1 or s.cap > 3 or entryIdx < 0 or entryIdx >= s.cap or slot < 0 or slot >= s.cap or gen == 0)
      (s, zeroStFx)
    else {
      val e = s.entries.nth(entryIdx)
      if (e.phase != 2 or e.owner_slot != slot or e.owner_gen != gen) (s, zeroStFx)
      else {
        val b = e.backing_bytes
        if (b > COPY_IDLE_MAX_BYTES) {
          val s2 = {
            ...s,
            entries: s.entries.replaceAt(entryIdx, emptyEntry),
            in_use: s.in_use - 1,
            live_bytes: s.live_bytes - b
          }
          (s2, { ...zeroStFx, released: 1, released_bytes: b, release_mask: bitOf(entryIdx) })
        } else {
          val step1 = evictOneIdle(s, zeroStFx, b)
          val step2 = evictOneIdle(step1._1, step1._2, b)
          val step3 = evictOneIdle(step2._1, step2._2, b)
          val sa = step3._1
          val fa = step3._2
          val seq = if (sa.next_seq < MAXU) sa.next_seq + 1 else MAXU
          val e2 = { ...sa.entries.nth(entryIdx), phase: 1, owner_slot: 0, owner_gen: 0, last_used_seq: seq }
          val sb = {
            ...sa,
            next_seq: seq,
            entries: sa.entries.replaceAt(entryIdx, e2),
            in_use: sa.in_use - 1,
            idle: sa.idle + 1,
            idle_bytes: sa.idle_bytes + b
          }
          (sb, { ...fa, parked: 1 })
        }
      }
    }

  pure def stClose(s: StState): (StState, StFx) =
    if (s.cap < 1 or s.cap > 3) (closedSt, zeroStFx)
    else if (s.in_use != 0) (s, zeroStFx)
    else {
      val f0 = if (s.cap > 0 and s.entries.nth(0).phase == 1)
                 { ...zeroStFx, released: 1, released_bytes: s.entries.nth(0).backing_bytes, release_mask: 1 }
               else zeroStFx
      val f1 = if (s.cap > 1 and s.entries.nth(1).phase == 1)
                 addStFx(f0, { ...zeroStFx, released: 1, released_bytes: s.entries.nth(1).backing_bytes, release_mask: 2 })
               else f0
      val f2 = if (s.cap > 2 and s.entries.nth(2).phase == 1)
                 addStFx(f1, { ...zeroStFx, released: 1, released_bytes: s.entries.nth(2).backing_bytes, release_mask: 4 })
               else f1
      (closedSt, f2)
    }

  pure def clearWrittenByMask(wf: List[int], mask: int): List[int] = [
    if (mask % 2 == 1) 0 else wf.nth(0),
    if ((mask / 2) % 2 == 1) 0 else wf.nth(1),
    if ((mask / 4) % 2 == 1) 0 else wf.nth(2)
  ]

  // ---- initial state --------------------------------------------------------------
  action init = all {
    act' = initAct,
    status' = 0,
    idx' = 0,
    tk' = tk0,
    path' = 0,
    fx' = noFx,
    tot' = noFx,
    pool' = closedPool,
    st' = closedSt,
    prep' = zeroPrep,
    st_fx' = zeroStFx,
    slot_to_entry_plus1' = [0, 0, 0],
    next_frame_id' = 0,
    written_frame_id' = [0, 0, 0],
    slot_expected_frame' = [0, 0, 0],
    phys_alloc' = 0,
    phys_rel' = 0,
    phys_alloc_bytes' = 0,
    phys_rel_bytes' = 0,
    log_up_acq' = 0,
    log_up_rel' = 0
  }

  // ---- coupled transition matching pool.odin exactly ------------------------------
  action applyAction(a: Action): bool = {
    val slt = if (a.slot >= 0 and a.slot < 3) a.slot else 0
    val liveSl = pool.sl.nth(slt)
    val ticket: Tk = {
      o: pool.owner,
      g: if (a.stale) (if (liveSl.gen > 1) liveSl.gen - 1 else liveSl.gen + 1) else liveSl.gen,
      s: slt
    }

    if (a.op == "open") {
      val r = poolOpen(pool, a.capArg)
      val st2 = if (r.st == 0) stOpen(a.capArg) else st
      all {
        act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
        fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
        st' = st2, prep' = zeroPrep, st_fx' = zeroStFx,
        slot_to_entry_plus1' = if (r.st == 0) [0, 0, 0] else slot_to_entry_plus1,
        next_frame_id' = next_frame_id,
        written_frame_id' = if (r.st == 0) [0, 0, 0] else written_frame_id,
        slot_expected_frame' = if (r.st == 0) [0, 0, 0] else slot_expected_frame,
        phys_alloc' = phys_alloc, phys_rel' = phys_rel,
        phys_alloc_bytes' = phys_alloc_bytes, phys_rel_bytes' = phys_rel_bytes,
        log_up_acq' = log_up_acq, log_up_rel' = log_up_rel
      }
    } else if (a.op == "destroy") {
      val r = poolDestroy(pool)
      val cl = if (r.fx.pr > 0) stClose(st) else (st, zeroStFx)
      val st2 = cl._1
      val sf2 = cl._2
      all {
        act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
        fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
        st' = st2, prep' = zeroPrep, st_fx' = sf2,
        slot_to_entry_plus1' = if (r.fx.pr > 0) [0, 0, 0] else slot_to_entry_plus1,
        next_frame_id' = next_frame_id,
        written_frame_id' = if (r.fx.pr > 0) [0, 0, 0] else written_frame_id,
        slot_expected_frame' = if (r.fx.pr > 0) [0, 0, 0] else slot_expected_frame,
        phys_alloc' = phys_alloc + sf2.allocated,
        phys_rel' = phys_rel + sf2.released,
        phys_alloc_bytes' = phys_alloc_bytes + sf2.allocated_bytes,
        phys_rel_bytes' = phys_rel_bytes + sf2.released_bytes,
        log_up_acq' = log_up_acq, log_up_rel' = log_up_rel
      }
    } else if (a.op == "acquire") {
      if (a.srcPath == 1) {
        // Direct path: never touches staging.
        val af = if (a.fault != 0) 2 else 0
        val r = poolAcquire(pool, 1, af, af != 0)
        all {
          act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
          fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
          st' = st, prep' = zeroPrep, st_fx' = zeroStFx,
          slot_to_entry_plus1' = slot_to_entry_plus1,
          next_frame_id' = next_frame_id,
          written_frame_id' = written_frame_id,
          slot_expected_frame' = slot_expected_frame,
          phys_alloc' = phys_alloc, phys_rel' = phys_rel,
          phys_alloc_bytes' = phys_alloc_bytes, phys_rel_bytes' = phys_rel_bytes,
          log_up_acq' = log_up_acq, log_up_rel' = log_up_rel
        }
      } else {
        // Copy path: Step 1 preflight -> Step 3 plan/prepare -> Step 4 evict_for_miss ->
        // Step 5/7/8 alloc/check/upload -> Step 9 commit (or rollback via staging_abort).
        val pre = poolAcquire(pool, 2, 0, false)
        if (pre.st != 0) {
          all {
            act' = a, status' = pre.st, idx' = pre.idx, tk' = pre.tk, path' = pre.path,
            fx' = pre.fx, tot' = addFx(tot, pre.fx), pool' = pre.s,
            st' = st, prep' = zeroPrep, st_fx' = zeroStFx,
            slot_to_entry_plus1' = slot_to_entry_plus1,
            next_frame_id' = next_frame_id,
            written_frame_id' = written_frame_id,
            slot_expected_frame' = slot_expected_frame,
            phys_alloc' = phys_alloc, phys_rel' = phys_rel,
            phys_alloc_bytes' = phys_alloc_bytes, phys_rel_bytes' = phys_rel_bytes,
            log_up_acq' = log_up_acq, log_up_rel' = log_up_rel
          }
        } else {
          val p = planCopy(a.geom, a.forceTiled)
          val pr = stPrepare(st, p)
          val ev = if (pr.mode == 3) stEvictForMiss(st, pr) else (st, zeroStFx)
          val st1 = ev._1
          val evFx = ev._2
          val wf1 = clearWrittenByMask(written_frame_id, evFx.release_mask)
          val isHit = pr.mode == 1
          if (a.fault == 0) {
            val cm = stCommit(st1, pr, p, pre.idx, pre.tk.g)
            val st2 = cm._1
            val sf = addStFx(evFx, cm._2)
            val fid = next_frame_id + 1
            all {
              act' = a, status' = pre.st, idx' = pre.idx, tk' = pre.tk, path' = pre.path,
              fx' = pre.fx, tot' = addFx(tot, pre.fx), pool' = pre.s,
              st' = st2, prep' = pr, st_fx' = sf,
              slot_to_entry_plus1' = slot_to_entry_plus1.replaceAt(pre.idx, pr.index + 1),
              next_frame_id' = fid,
              written_frame_id' = wf1.replaceAt(pr.index, fid),
              slot_expected_frame' = slot_expected_frame.replaceAt(pre.idx, fid),
              phys_alloc' = phys_alloc + sf.allocated,
              phys_rel' = phys_rel + sf.released,
              phys_alloc_bytes' = phys_alloc_bytes + sf.allocated_bytes,
              phys_rel_bytes' = phys_rel_bytes + sf.released_bytes,
              log_up_acq' = log_up_acq + 1,
              log_up_rel' = log_up_rel
            }
          } else {
            // Fault 1: pre-alloc fail on miss (Allocation, partial=false) or access on hit.
            // Fault 2: Step 8 access fail (Access, partial=true; fresh=true on miss, keep Idle on hit).
            // Fault 3: Step 7 check_copy_texture fail (Device, partial=true; fresh on miss, invalid_reused on hit).
            val afail = if (a.fault == 1 and not(isHit)) 1 else if (a.fault == 3) 3 else 5
            val part = not(a.fault == 1 and not(isHit))
            val allocFresh = part and not(isHit)
            val invReused = isHit and a.fault == 3
            val ab = stAbort(st1, pr, allocFresh, invReused, p)
            val st2 = ab._1
            val sf = addStFx(evFx, ab._2)
            val r = poolAcquire(pool, 2, afail, part)
            val wf2 = clearWrittenByMask(wf1, ab._2.release_mask)
            all {
              act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
              fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
              st' = st2, prep' = pr, st_fx' = sf,
              slot_to_entry_plus1' = slot_to_entry_plus1,
              next_frame_id' = next_frame_id,
              written_frame_id' = wf2,
              slot_expected_frame' = slot_expected_frame,
              phys_alloc' = phys_alloc + sf.allocated,
              phys_rel' = phys_rel + sf.released,
              phys_alloc_bytes' = phys_alloc_bytes + sf.allocated_bytes,
              phys_rel_bytes' = phys_rel_bytes + sf.released_bytes,
              log_up_acq' = log_up_acq + b2i(part),
              log_up_rel' = log_up_rel + b2i(part)
            }
          }
        }
      }
    } else if (a.op == "draw") {
      val r = poolDraw(pool, ticket)
      all {
        act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
        fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
        st' = st, prep' = zeroPrep, st_fx' = zeroStFx,
        slot_to_entry_plus1' = slot_to_entry_plus1,
        next_frame_id' = next_frame_id,
        written_frame_id' = written_frame_id,
        slot_expected_frame' = slot_expected_frame,
        phys_alloc' = phys_alloc, phys_rel' = phys_rel,
        phys_alloc_bytes' = phys_alloc_bytes, phys_rel_bytes' = phys_rel_bytes,
        log_up_acq' = log_up_acq, log_up_rel' = log_up_rel
      }
    } else {
      // cancel or poll
      val r = if (a.op == "cancel") poolCancel(pool, ticket, a.cmd) else poolPoll(pool, ticket, a.cmd)
      val retired = r.fx.mr > 0
      val ep1 = slot_to_entry_plus1.nth(slt)
      val retireCopy = retired and ep1 > 0
      val ret = if (retireCopy) stRetire(st, ep1 - 1, slt, r.s.sl.nth(slt).gen) else (st, zeroStFx)
      val st2 = ret._1
      val sf2 = ret._2
      val wf2 = clearWrittenByMask(written_frame_id, sf2.release_mask)
      all {
        act' = a, status' = r.st, idx' = r.idx, tk' = r.tk, path' = r.path,
        fx' = r.fx, tot' = addFx(tot, r.fx), pool' = r.s,
        st' = st2, prep' = zeroPrep, st_fx' = sf2,
        slot_to_entry_plus1' = if (retired) slot_to_entry_plus1.replaceAt(slt, 0) else slot_to_entry_plus1,
        next_frame_id' = next_frame_id,
        written_frame_id' = wf2,
        slot_expected_frame' = if (retired) slot_expected_frame.replaceAt(slt, 0) else slot_expected_frame,
        phys_alloc' = phys_alloc + sf2.allocated,
        phys_rel' = phys_rel + sf2.released,
        phys_alloc_bytes' = phys_alloc_bytes + sf2.allocated_bytes,
        phys_rel_bytes' = phys_rel_bytes + sf2.released_bytes,
        log_up_acq' = log_up_acq,
        log_up_rel' = log_up_rel + b2i(retireCopy)
      }
    }
  }

  // ---- invariants (I1-I6 + full-lifetime content-corruption oracle) ---------------
  val liveSlots = 0.to(2).filter(i => pool.sl.nth(i).ph != 0)
  val heldSlots = 0.to(2).filter(i => pool.sl.nth(i).ph >= 2)
  val inUseEntries = 0.to(2).filter(k => st.entries.nth(k).phase == 2)
  val idleEntries = 0.to(2).filter(k => st.entries.nth(k).phase == 1)
  val idleBytesSum = 0.to(2).fold(0, (acc, k) =>
    acc + (if (st.entries.nth(k).phase == 1) st.entries.nth(k).backing_bytes else 0))
  val liveBytesSum = 0.to(2).fold(0, (acc, k) =>
    acc + (if (st.entries.nth(k).phase != 0) st.entries.nth(k).backing_bytes else 0))

  val safe: bool = and {
    // Pool WF
    pool.owner <= pool.last,
    pool.cap >= 0 and pool.cap <= 3,
    st.cap == pool.cap,
    (pool.owner == 0) == (pool.cap == 0),
    // I1: closed emptiness
    (pool.owner == 0) implies (
      st.in_use == 0 and st.idle == 0 and st.idle_bytes == 0 and st.live_bytes == 0 and
      slot_to_entry_plus1 == [0, 0, 0] and slot_expected_frame == [0, 0, 0] and written_frame_id == [0, 0, 0] and
      0.to(2).forall(i => pool.sl.nth(i) == vac and st.entries.nth(i) == emptyEntry)
    ),
    // I2 & I3: capacity bound, exact sums, idle byte budget
    st.in_use == inUseEntries.size(),
    st.idle == idleEntries.size(),
    st.in_use + st.idle <= st.cap,
    st.idle_bytes == idleBytesSum,
    st.live_bytes == liveBytesSum,
    st.idle_bytes <= COPY_IDLE_MAX_BYTES,
    st.in_use + st.idle <= st.hw_entries,
    st.live_bytes <= st.hw_bytes,
    0.to(2).forall(i => (i >= st.cap) implies (
      pool.sl.nth(i) == vac and st.entries.nth(i) == emptyEntry and
      slot_to_entry_plus1.nth(i) == 0 and slot_expected_frame.nth(i) == 0
    )),
    // I4: 1-to-1 live Copy bijection & full-lifetime content-corruption oracle
    0.to(2).forall(s => {
      val sl = pool.sl.nth(s)
      val ep1 = slot_to_entry_plus1.nth(s)
      val exp = slot_expected_frame.nth(s)
      if (sl.ph == 0) {
        sl.path == 0 and ep1 == 0 and exp == 0
      } else if (sl.path == 1) {
        sl.gen > 0 and ep1 == 0 and exp == 0
      } else {
        sl.path == 2 and sl.gen > 0 and ep1 >= 1 and ep1 <= st.cap and exp > 0 and
        st.entries.nth(ep1 - 1).phase == 2 and
        st.entries.nth(ep1 - 1).owner_slot == s and
        st.entries.nth(ep1 - 1).owner_gen == sl.gen and
        written_frame_id.nth(ep1 - 1) == exp
      }
    }),
    0.to(2).forall(k => {
      val e = st.entries.nth(k)
      if (e.phase == 2) {
        k < st.cap and e.owner_slot >= 0 and e.owner_slot < st.cap and e.owner_gen > 0 and
        pool.sl.nth(e.owner_slot).ph >= 1 and pool.sl.nth(e.owner_slot).path == 2 and
        pool.sl.nth(e.owner_slot).gen == e.owner_gen and
        slot_to_entry_plus1.nth(e.owner_slot) == k + 1 and
        written_frame_id.nth(k) == slot_expected_frame.nth(e.owner_slot)
      } else if (e.phase == 1) {
        k < st.cap and e.owner_slot == 0 and e.owner_gen == 0 and
        e.backing_bytes > 0 and e.backing_bytes <= COPY_IDLE_MAX_BYTES
      } else {
        e == emptyEntry
      }
    }),
    // I6: physical & logical conservation
    tot.pa - tot.pr == 5 * b2i(pool.owner != 0),
    tot.ia - tot.ir == liveSlots.size(),
    tot.ma - tot.mr == liveSlots.size(),
    tot.ca - tot.cr == heldSlots.size(),
    phys_alloc - phys_rel == st.in_use + st.idle,
    phys_alloc_bytes - phys_rel_bytes == st.live_bytes,
    log_up_acq - log_up_rel == st.in_use
  }

  // ---- action constructors --------------------------------------------------------
  pure def openA(c: int): Action = { ...initAct, op: "open", capArg: c }
  pure val destroyA: Action = { ...initAct, op: "destroy" }
  pure def acqDirect(f: int): Action = { ...initAct, op: "acquire", srcPath: 1, fault: f }
  pure def acqCopy(g: int, tiled: bool, f: int): Action =
    { ...initAct, op: "acquire", srcPath: 2, geom: g, forceTiled: tiled, fault: f }
  pure def drawA(s: int): Action = { ...initAct, op: "draw", slot: s }
  pure def cancelA(s: int, c: int): Action = { ...initAct, op: "cancel", slot: s, cmd: c }
  pure def pollA(s: int, c: int): Action = { ...initAct, op: "poll", slot: s, cmd: c }

  // ---- guided random exploration --------------------------------------------------
  action step = {
    nondet r = 0.to(99).oneOf()
    nondet cArg = 1.to(3).oneOf()
    nondet s = 0.to(2).oneOf()
    nondet g = 0.to(5).oneOf()
    nondet tiled = Set(false, true).oneOf()
    nondet flt = 0.to(3).oneOf()
    nondet staleFlg = Set(false, true).oneOf()
    val sl = pool.sl.nth(s)
    val a =
      if (pool.owner == 0)
        (if (r < 80) openA(cArg) else if (r < 90) acqCopy(g, tiled, 0) else destroyA)
      else if (r < 6) destroyA
      else if (s >= pool.cap) acqCopy(g, tiled, if (r < 25) flt else 0)
      else if (sl.ph == 0)
        (if (r < 18) acqDirect(if (r < 4) 1 else 0)
         else if (r < 85) acqCopy(g, tiled, if (r < 35) flt else 0)
         else { ...pollA(s, 2), stale: staleFlg })
      else if (sl.ph == 1)
        (if (r < 55) drawA(s)
         else if (r < 75) cancelA(s, 0)
         else if (r < 90) acqCopy(g, tiled, if (r < 80) flt else 0)
         else { ...drawA(s), stale: true })
      else if (sl.ph == 2)
        (if (r < 30) pollA(s, 1)
         else if (r < 55) pollA(s, 2)
         else if (r < 68) pollA(s, 3)
         else if (r < 82) cancelA(s, 0)
         else if (r < 92) cancelA(s, 1)
         else acqCopy(g, tiled, 0))
      else
        (if (r < 55) pollA(s, 2)
         else if (r < 72) pollA(s, 3)
         else if (r < 85) pollA(s, 1)
         else cancelA(s, 0))
    applyAction(a)
  }

  // ---- 8 directed witnesses (replayed in Odin) ------------------------------------

  // 1. Cold Linear alloc -> draw -> complete -> park -> warm reuse hit (0 new allocs) -> destroy drain.
  run steadyReuseTest =
    init.expect(safe)
      .then(applyAction(openA(2))).expect(safe and status == 0 and st.cap == 2)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and prep.mode == 2 and st_fx.allocated == 1)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 1))).expect(safe and status == 21 and pool.sl.nth(0).ph == 3)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0 and st_fx.parked == 1 and st.idle == 1)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and prep.mode == 1 and st_fx.reused == 1 and st_fx.allocated == 0)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0 and st_fx.parked == 1)
      .then(applyAction(destroyA)).expect(safe and status == 0 and st_fx.released == 1 and phys_alloc == phys_rel)

  // 2. Multi-in-flight (cap=3) + reverse retirement + reuse of B while A and C remain live.
  run multiInFlightReverseRetireTest =
    init.expect(safe)
      .then(applyAction(openA(3))).expect(safe and status == 0)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and idx == 0)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and idx == 1)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and idx == 2)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(drawA(1))).expect(safe and status == 0)
      .then(applyAction(drawA(2))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 1))).expect(safe and status == 21)
      .then(applyAction(pollA(1, 1))).expect(safe and status == 21)
      .then(applyAction(pollA(2, 1))).expect(safe and status == 21)
      // Complete B (slot 1) first while A (slot 0) and C (slot 2) stay In_Flight.
      .then(applyAction(pollA(1, 2))).expect(safe and status == 0 and st_fx.parked == 1 and st.in_use == 2 and st.idle == 1)
      // Acquire D: must reuse B's Idle entry without touching A or C.
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and idx == 1 and prep.mode == 1 and st_fx.reused == 1)
      .then(applyAction(drawA(1))).expect(safe and status == 0)
      // Complete C (slot 2), then D (slot 1), then A (slot 0).
      .then(applyAction(pollA(2, 2))).expect(safe and status == 0)
      .then(applyAction(pollA(1, 2))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0 and st.in_use == 0 and st.idle == 3)
      .then(applyAction(destroyA)).expect(safe and status == 0 and st_fx.released == 3)

  // 3. Alternating sizes + LRU miss eviction + Linear vs Tiled G5 (7x5) distinction.
  run alternatingSizesEvictionTest =
    init.expect(safe)
      .then(applyAction(openA(2))).expect(safe and status == 0)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st.idle == 1)
      .then(applyAction(acqCopy(4, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st.idle == 2)
      // Table full of Idle G0 (oldest) and G4 (newer). Acquiring G5 Linear evicts G0 (index 0).
      .then(applyAction(acqCopy(5, false, 0))).expect(safe and status == 0 and prep.mode == 3 and st_fx.evicted == 1 and st_fx.allocated == 1)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0)
      // Acquiring G5 Tiled misses Linear G5 (different kind & dst_pitch) and evicts G4 (index 1).
      .then(applyAction(acqCopy(5, true, 0))).expect(safe and status == 0 and prep.mode == 3 and st_fx.evicted == 1)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0)
      .then(applyAction(destroyA)).expect(safe and status == 0 and st_fx.released == 2)

  // 4. Exact 64 MiB boundary, 2-victim LRU budget eviction at cap=3, and 80 MiB oversize immediate release.
  run oversizeAndMultiVictimCapTest =
    init.expect(safe)
      .then(applyAction(openA(3))).expect(safe and status == 0)
      // Acquire two G1 (3840x2160, 33,177,600 B each) and one G2 (4096x4096, 67,108,864 B = exact 64 MiB).
      .then(applyAction(acqCopy(1, false, 0))).expect(safe and status == 0 and idx == 0)
      .then(applyAction(acqCopy(1, false, 0))).expect(safe and status == 0 and idx == 1)
      .then(applyAction(acqCopy(2, false, 0))).expect(safe and status == 0 and idx == 2)
      // Park both G1 entries (total idle = 66,355,200 <= 67,108,864).
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st_fx.parked == 1 and st_fx.evicted == 0)
      .then(applyAction(cancelA(1, 0))).expect(safe and status == 0 and st_fx.parked == 1 and st_fx.evicted == 0)
      // Retire G2 (exact 64 MiB): must evict BOTH Idle G1 victims (evicted == 2) and land at exact 64 MiB!
      .then(applyAction(cancelA(2, 0))).expect(safe and status == 0 and st_fx.evicted == 2 and st_fx.parked == 1 and st.idle_bytes == COPY_IDLE_MAX_BYTES)
      // Now acquire and retire G0 (1920x1080): budget-evicts G2 (1 victim).
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st_fx.evicted == 1 and st_fx.parked == 1)
      // Acquire G3 (5120x4096, 80 MiB > 64 MiB) and retire: immediate release (parked == 0, released == 1).
      .then(applyAction(acqCopy(3, false, 0))).expect(safe and status == 0)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0 and st_fx.parked == 0 and st_fx.released == 1 and st_fx.evicted == 0)
      .then(applyAction(destroyA)).expect(safe and status == 0)

  // 5. Ready cancel, Bound NotEnqueued discard cancel, submitted Bound cancel rejection, GPU_Error retirement.
  run discardAndReadyCancelTest =
    init.expect(safe)
      .then(applyAction(openA(2))).expect(safe and status == 0)
      // Ready cancel parks entry Idle.
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st_fx.parked == 1)
      // Bound NotEnqueued cancel discards command and parks entry Idle.
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and prep.mode == 1)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and fx.cr == 1 and st_fx.parked == 1)
      // Submitted Bound cancel rejected with Phase (18); GPU_Error (cmd=3) retires cleanly.
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and prep.mode == 1)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 1))).expect(safe and status == 18 and st.in_use == 1)
      .then(applyAction(pollA(0, 3))).expect(safe and status == 22 and st_fx.parked == 1 and st.in_use == 0)
      .then(applyAction(destroyA)).expect(safe and status == 0)

  // 6. Cold alloc fail, cold fresh abort, post-evict abort fresh, warm reuse access abort, warm reuse invalid evict.
  run faultAndPostEvictRollbackTest =
    init.expect(safe)
      .then(applyAction(openA(1))).expect(safe and status == 0)
      // Cold alloc failure (fault=1): Allocation(12), zero retained entries.
      .then(applyAction(acqCopy(0, false, 1))).expect(safe and status == 12 and st.in_use == 0 and st.idle == 0)
      // Cold fresh abort after alloc (fault=2): Access(15), allocated==1, released==1, release_mask==0.
      .then(applyAction(acqCopy(0, false, 2))).expect(safe and status == 15 and st_fx.allocated == 1 and st_fx.released == 1 and st_fx.release_mask == 0)
      // Warm G0 entry.
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st.idle == 1)
      // Warm hit + Access fault (fault=2): entry stays Idle!
      .then(applyAction(acqCopy(0, false, 2))).expect(safe and status == 15 and prep.mode == 1 and st.idle == 1 and st_fx == zeroStFx)
      // Warm hit + invalid check fault (fault=3): untrusted entry released (release_mask == 1), idle becomes 0.
      .then(applyAction(acqCopy(0, false, 3))).expect(safe and status == 14 and prep.mode == 1 and st.idle == 0 and st_fx.release_mask == 1)
      // Re-populate G0, then trigger miss-evict (G4) + post-evict abort fresh (fault=2)!
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st.idle == 1)
      .then(applyAction(acqCopy(4, false, 2))).expect(safe and status == 15 and prep.mode == 3 and st_fx.evicted == 1 and st_fx.allocated == 1 and st_fx.released == 2 and st.idle == 0)
      .then(applyAction(destroyA)).expect(safe and status == 0)

  // 7. Mixed Direct and Copy slots: Direct never touches staging entries or mapping.
  run mixedDirectAndCopyTest =
    init.expect(safe)
      .then(applyAction(openA(2))).expect(safe and status == 0)
      .then(applyAction(acqDirect(0))).expect(safe and status == 0 and idx == 0 and slot_to_entry_plus1.nth(0) == 0 and st.in_use == 0)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and idx == 1 and slot_to_entry_plus1.nth(1) == 1 and st.in_use == 1)
      .then(applyAction(drawA(0))).expect(safe and status == 0)
      .then(applyAction(drawA(1))).expect(safe and status == 0)
      .then(applyAction(pollA(1, 2))).expect(safe and status == 0 and st_fx.parked == 1)
      .then(applyAction(pollA(0, 2))).expect(safe and status == 0 and st_fx == zeroStFx and st.idle == 1)
      .then(applyAction(acqDirect(1))).expect(safe and status == 13 and st.idle == 1)
      .then(applyAction(destroyA)).expect(safe and status == 0 and st_fx.released == 1)

  // 8. Destroy while live returns Busy(3); destroy when empty drains Idle; reinit gets fresh epoch & empty cache.
  run destroyReinitTest =
    init.expect(safe)
      .then(applyAction(openA(2))).expect(safe and status == 0 and pool.owner == 1)
      .then(applyAction(acqCopy(0, true, 0))).expect(safe and status == 0)
      .then(applyAction(destroyA)).expect(safe and status == 3 and st.in_use == 1)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0 and st.idle == 1)
      .then(applyAction(destroyA)).expect(safe and status == 0 and pool.owner == 0 and st_fx.released == 1 and st.idle == 0)
      .then(applyAction(openA(2))).expect(safe and status == 0 and pool.owner == 2 and st.idle == 0 and st.live_bytes == 0)
      .then(applyAction(acqCopy(0, false, 0))).expect(safe and status == 0 and prep.mode == 2)
      .then(applyAction(cancelA(0, 0))).expect(safe and status == 0)
      .then(applyAction(destroyA)).expect(safe and status == 0 and phys_alloc == phys_rel and phys_alloc_bytes == phys_rel_bytes)
}
