module geometry {
  // Phase describes the outstanding boundary even if the owner has stopped.
  // 0 front, 1 sample, 2 initial resize, 3 attempt opportunity,
  // 4 renderer, 5 drawable, 6 abandonment, 7 changed resize, 8 draw, 9 attach.
  pure val limit = 3
  type S = { phase:int, live:bool, dead:bool, failed:bool, valid:bool,
    gen:int, confirmed:int, stale:bool, dirty:bool, cached:int, rev:int,
    verifying:int, token:int, staged:int, stageGen:int, fronts:int, samples:int, resizes:int,
    borrows:int, acquisitions:int,
    abandons:int, draws:int, attaches:int, submitted:int, negative:int }
  var s:S
  var prev:S
  var op:str
  var arg:int
  pure val start = { phase:0, live:true, dead:false, failed:false, valid:false,
    gen:1, confirmed:0, stale:false, dirty:false, cached:0, rev:0, token:0,
    verifying:0, staged:0, stageGen:0, fronts:1, samples:0, resizes:0, borrows:0, acquisitions:0, abandons:0, draws:0, attaches:0, submitted:0, negative:0 }
  pure def usable(x:S):bool = x.live and not(x.dead)
  pure def stop(x:S):S = { ...x, live:false, valid:false, confirmed:0, staged:0, stageGen:0 }
  pure def bump(x:S):S = { ...x, gen: if (x.gen < limit) x.gen+1 else limit,
    dead:x.gen == limit, valid:x.valid and x.gen < limit, confirmed:0,
    stale:true, dirty:true, staged:0, stageGen:0 }
  pure def publish(x:S,m:int,p:int):S = { ...x, cached:m, rev:x.rev+1, valid:true,
    confirmed:0, stale:false, phase:p, token:0, staged:0, stageGen:0, resizes:x.resizes+1 }
  pure def abandon(x:S):S =
    { ...x, phase:6, token:0, abandons:x.abandons+1 }
  pure def move(x:S,a:str,m:int):S =
    if (a == "stop") stop(x)
    else if (a == "notify" and usable(x)) bump(x)
    else if (a == "verify_begin" and usable(x)) { ...bump(x), verifying:x.verifying+1 }
    else if (a == "verify_ok" and x.verifying > 0) { ...x, verifying:x.verifying-1 }
    else if (a == "verify_fail" and x.verifying > 0)
      { ...stop(x), verifying:x.verifying-1 }
    else if (a == "request" and usable(x)) { ...x, dirty:true }
    else if (a == "front" and x.phase == 0)
      if (usable(x)) { ...x, phase:1, token:x.gen, samples:x.samples+1 } else { ...x, phase:3, token:0 }
    else if (a == "sample" and x.phase == 1) {
      val returned = { ...x, phase:3, token:0 }
      if (not(x.live)) returned
      else if (m == 0) stop({ ...returned, failed:true })
      else if (usable(x) and x.token == x.gen) publish(x,m,2)
      else { ...returned, dirty:x.dirty or usable(x) }
    }
    else if (a == "resize_return" and (x.phase == 2 or x.phase == 7))
      { ...x, phase:3, token:0, dirty:x.dirty or (x.phase == 2 and usable(x)) }
    else if (a == "frame" and x.phase == 3 and usable(x) and x.dirty and x.verifying == 0)
      { ...x, phase:4, token:x.gen, borrows:x.borrows+1 }
    else if (a == "renderer_return" and x.phase == 4)
      if (usable(x) and x.token == x.gen)
        { ...x, phase:5, acquisitions:x.acquisitions+1 }
      else { ...x, phase:3, token:0 }
    else if (a == "drawable_return" and x.phase == 5)
      if (not(usable(x)) or x.token != x.gen or m == 0) abandon(x)
      else if (m == x.cached)
        { ...x, phase:8, token:0, confirmed:x.gen, stale:false, dirty:false, draws:x.draws+1 }
      else {
        val y = bump(x)
        if (y.dead) abandon(y)
        else abandon({ ...y, staged:m, stageGen:y.gen })
      }
    else if (a == "abandon_return" and x.phase == 6)
      if (usable(x) and x.staged != 0 and x.stageGen == x.gen) publish(x,x.staged,7)
      else { ...x, phase:3, staged:0, stageGen:0 }
    else if (a == "draw_return" and x.phase == 8)
      if (usable(x)) { ...x, phase:9, attaches:x.attaches+1 }
      else { ...x, phase:3, abandons:x.abandons+1, negative:x.negative+1 }
    else if (a == "attach_return" and x.phase == 9)
      if (usable(x)) { ...x, phase:3, submitted:x.submitted+1 }
      else { ...x, phase:3, abandons:x.abandons+1, negative:x.negative+1 }
    else x

  action init = all { s'=start, prev'=start, op'="init", arg'=0 }
  action act(a:str,m:int):bool = all { prev'=s, op'=a, arg'=m, s'=move(s,a,m) }
  action frame = act("frame",0)
  action notify = act("notify",0)
  action front = act("front",0)
  action renderer = act("renderer_return",0)
  action drawable(m:int):bool = act("drawable_return",m)
  action abandoned = act("abandon_return",0)
  action resized = act("resize_return",0)
  action drawn = act("draw_return",0)
  action attached = act("attach_return",0)
  action stopped = act("stop",0)
  action verifyBegin = act("verify_begin",0)
  action verifyOk = act("verify_ok",0)
  action verifyFail = act("verify_fail",0)
  action step = {
    nondet m = Set(0,1,2).oneOf()
    any { frame, notify, front, renderer, drawable(m), abandoned, resized, stopped, drawn, attached,
      act("request",0), act("sample",m),
      all { s.phase == 3, verifyBegin }, verifyOk, verifyFail }
  }

  val verifyEntering = op == "verify_begin" and usable(prev)
  val verifyReturning = (op == "verify_ok" or op == "verify_fail") and prev.verifying > 0
  val delivered = (op == "notify" and usable(prev)) or verifyEntering
  val candidate = op == "drawable_return" and prev.phase == 5
  val fresh = usable(prev) and prev.token == prev.gen and arg != 0
  val matching = candidate and fresh and arg == prev.cached
  val stagedPublication = op == "abandon_return" and prev.phase == 6 and usable(prev) and
    prev.staged != 0 and prev.stageGen == prev.gen
  val samplePublication = op == "sample" and prev.phase == 1 and fresh
  val drawReturn = op == "draw_return" and prev.phase == 8
  val attachReturn = op == "attach_return" and prev.phase == 9
  val discardDraw = (drawReturn or attachReturn) and not(usable(prev))
  val terminalStartupReturn =
    (op == "front" and prev.phase == 0 and not(usable(prev))) or
    (op == "sample" and prev.phase == 1 and (not(usable(prev)) or arg == 0)) or
    (op == "resize_return" and prev.phase == 2 and not(usable(prev)))
  val metricsFailure = op == "sample" and prev.phase == 1 and prev.live and arg == 0
  val safe = and {
    s.gen >= prev.gen, s.gen <= limit, s.gen > 0,
    s.valid == (usable(s) and s.cached != 0),
    s.confirmed == 0 or (s.confirmed == s.gen and not(s.stale) and s.valid and
      (s.phase == 3 or s.phase == 4 or s.phase == 5 or s.phase == 6 or s.phase == 8 or s.phase == 9)),
    (s.phase == 2 or s.phase == 7) implies (s.confirmed == 0 and s.token == 0),
    (s.staged != 0) == (s.stageGen != 0),
    (s.staged != 0) implies (s.phase == 6 and s.stageGen == s.gen and usable(s) and
      s.confirmed == 0 and s.stale),
    (op == "frame" and (prev.phase != 3 or prev.verifying > 0)) implies (s == prev),
    s.verifying == prev.verifying + (if (verifyEntering) 1 else if (verifyReturning) -1 else 0),
    verifyReturning implies (s.dirty == prev.dirty and s.confirmed == 0),
    (verifyReturning and (op == "verify_fail" or not(prev.live))) implies not(s.live),
    (s.phase < 3) implies (s.borrows == 0 and s.acquisitions == 0 and s.draws == 0),
    (delivered or (candidate and fresh and arg != prev.cached)) implies
      (s.confirmed == 0 and s.dirty and s.stale and
        (if (prev.gen == limit) s.dead else s.gen == prev.gen+1)),
    s.borrows == prev.borrows + (if (op == "frame" and prev.phase == 3 and
      usable(prev) and prev.dirty and prev.verifying == 0) 1 else 0),
    s.acquisitions == prev.acquisitions + (if (op == "renderer_return" and
      prev.phase == 4 and usable(prev) and prev.token == prev.gen) 1 else 0),
    s.abandons == prev.abandons + (if ((candidate and not(matching)) or discardDraw) 1 else 0),
    s.draws == prev.draws + (if (matching) 1 else 0),
    s.attaches == prev.attaches + (if (drawReturn and usable(prev)) 1 else 0),
    s.submitted == prev.submitted + (if (attachReturn and usable(prev)) 1 else 0),
    s.negative == prev.negative + (if (discardDraw) 1 else 0),
    matching implies (s.confirmed == prev.gen and not(s.stale) and not(s.dirty)),
    (s.confirmed != 0 and s.confirmed != prev.confirmed) implies matching,
    (samplePublication or stagedPublication) implies
      (s.cached == (if (samplePublication) arg else prev.staged) and s.confirmed == 0),
    s.rev == prev.rev + (if (samplePublication or stagedPublication) 1 else 0),
    s.fronts == 1, s.resizes == s.rev,
    s.samples == prev.samples + (if (op == "front" and prev.phase == 0 and usable(prev)) 1 else 0),
    terminalStartupReturn implies (s.phase == 3 and s.token == 0 and s.dirty == prev.dirty),
    s.failed == (prev.failed or metricsFailure),
    metricsFailure implies not(s.live),
    prev.dead implies (s.dead and s.confirmed == 0 and s.rev == prev.rev and
      s.draws == prev.draws and s.acquisitions == prev.acquisitions),
    not(prev.live) implies (not(s.live) and s.rev == prev.rev and s.draws == prev.draws)
  }

  action ready = front.then(act("sample",1)).expect(safe and s.valid and s.confirmed == 0)
    .then(resized)
  action atLimit = notify.then(notify).expect(safe and s.gen == limit and not(s.dead))
  action acquire = frame.then(renderer)
  run startupTest = init.then(act("request",0)).then(frame)
    .expect(safe and s.dirty and s.borrows == 0)
    .then(front).then(frame).expect(safe and s.acquisitions == 0)
    .then(act("sample",1)).expect(safe and s.rev == 1 and s.confirmed == 0)
    .then(notify).then(frame).expect(safe and s.stale and s.borrows == 0)
    .then(resized).expect(safe and s.rev == 1 and s.stale and s.dirty)
  val noFrames = s.borrows == 0 and s.acquisitions == 0 and s.abandons == 0 and
    s.draws == 0 and s.attaches == 0 and s.submitted == 0 and s.negative == 0
  run stoppedFrontTest = init.then(stopped)
    .expect(safe and s.phase == 0 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 0 and s.resizes == 0 and noFrames)
    .then(front)
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 0 and s.resizes == 0 and noFrames)
  run stoppedSampleTest = init.then(front).then(stopped)
    .expect(safe and s.phase == 1 and s.token == 1 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(act("sample",0))
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run cleanFailureTest = init.then(front)
    .expect(safe and s.phase == 1 and s.token == 1 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(act("sample",0))
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and s.failed and not(s.live) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run stoppedInitialResizeTest = init.then(front).then(act("sample",1)).then(stopped)
    .expect(safe and s.phase == 2 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 1 and s.fronts == 1 and s.samples == 1 and s.resizes == 1 and noFrames)
    .then(resized)
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 1 and s.fronts == 1 and s.samples == 1 and s.resizes == 1 and noFrames)
  run failureTest = init.then(front).then(notify).then(act("sample",0))
    .expect(safe and s.failed and not(s.live) and s.rev == 0 and s.phase == 3 and s.token == 0 and s.dirty and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(act("sample",1)).then(frame).expect(safe and s.borrows == 0 and s.rev == 0)
  run exhaustedStartupSampleTest = init.then(front).then(atLimit).then(notify)
    .expect(safe and s.dead and s.phase == 1 and s.token == 1 and s.dirty and noFrames)
    .then(act("sample",1)).then(frame)
    .expect(safe and s.live and s.phase == 3 and s.token == 0 and s.dirty and not(s.failed)
      and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run raceTest = init.then(front).then(notify).then(act("sample",1))
    .expect(safe and s.rev == 0 and s.dirty)
    .then(acquire).then(drawable(1)).then(abandoned)
    .expect(safe and s.phase == 7 and s.confirmed == 0 and s.rev == 1)
    .then(resized).then(acquire).then(drawable(1))
    .expect(safe and s.confirmed == 3 and s.draws == 1 and s.abandons == 1)
  run equalTest = init.then(ready).then(acquire).then(drawable(1)).then(drawn).then(attached).then(notify)
    .expect(safe and s.confirmed == 0 and s.stale and s.gen == 2)
    .then(acquire).then(drawable(1))
    .expect(safe and s.confirmed == 2 and s.rev == 1 and s.draws == 2)
  run rendererRaceTest = init.then(ready).then(frame).then(notify).then(renderer)
    .expect(safe and s.phase == 3 and s.borrows == 1 and s.acquisitions == 0 and s.abandons == 0)
    .then(acquire).then(drawable(1)).expect(safe and s.confirmed == 2)
  run staleTest = init.then(ready).then(acquire).then(notify).then(drawable(1))
    .expect(safe and s.phase == 6 and s.abandons == 1 and s.stale and s.confirmed == 0)
    .then(abandoned).expect(safe and s.rev == 1 and s.draws == 0)
  run abandonTest = init.then(ready).then(acquire).then(drawable(2))
    .expect(safe and s.staged == 2 and s.stageGen == 2 and s.cached == 1 and s.rev == 1)
    .then(notify).expect(safe and s.staged == 0 and s.gen == 3)
    .then(abandoned).expect(safe and s.rev == 1 and s.stale)
    .then(acquire).then(drawable(1)).expect(safe and s.confirmed == 3 and s.rev == 1)
  run resizeTest = init.then(ready).then(acquire).then(drawable(2)).then(abandoned)
    .expect(safe and s.phase == 7 and s.cached == 2 and s.confirmed == 0 and s.rev == 2)
    .then(frame).expect(safe and s.acquisitions == 1)
    .then(notify).expect(safe and s.phase == 7 and s.stale and s.confirmed == 0)
    .then(resized).expect(safe and s.stale and s.confirmed == 0 and s.dirty)
    .then(acquire).expect(safe and s.token == 3 and s.confirmed == 0)
    .then(drawable(2)).expect(safe and s.confirmed == 3 and s.rev == 2 and s.draws == 1)
  run discoveryLimitTest = init.then(ready).then(atLimit).then(acquire).then(drawable(2))
    .expect(safe and s.dead and s.staged == 0 and s.abandons == 1)
    .then(abandoned).then(frame).expect(safe and s.rev == 1 and s.acquisitions == 1)
  run acquisitionLimitTest = init.then(ready).then(atLimit).then(acquire).then(notify)
    .expect(safe and s.dead and s.phase == 5 and s.token == limit)
    .then(drawable(1)).expect(safe and s.abandons == 1 and s.draws == 0)
    .then(abandoned).then(frame).expect(safe and s.phase == 3 and s.acquisitions == 1)
  action oldSubmission = ready.then(acquire).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.submitted == 1 and s.negative == 0 and s.attaches == 1)
  run drawLimitTest = init.then(oldSubmission).then(atLimit).then(acquire).then(drawable(1))
    .then(notify).expect(safe and s.dead and s.phase == 8 and s.draws == 2 and s.submitted == 1)
    .then(drawn).then(attached).expect(safe and s.phase == 3 and s.submitted == 1 and
      s.attaches == 1 and s.abandons == 1 and s.negative == 1)
  run attachLimitTest = init.then(oldSubmission).then(atLimit).then(acquire).then(drawable(1)).then(drawn)
    .then(notify).expect(safe and s.dead and s.phase == 9 and s.draws == 2 and s.submitted == 1)
    .then(attached).then(attached).expect(safe and s.phase == 3 and s.submitted == 1 and
      s.attaches == 2 and s.abandons == 1 and s.negative == 1)
  run stagedLimitTest = init.then(ready).then(notify).then(acquire).then(drawable(2))
    .expect(safe and s.stageGen == limit and s.staged == 2 and not(s.dead))
    .then(notify).expect(safe and s.dead and s.phase == 6 and s.staged == 0)
    .then(abandoned).expect(safe and s.rev == 1 and s.abandons == 1)
  run stoppedCandidateTest = init.then(ready).then(acquire).then(stopped)
    .expect(safe and s.phase == 5 and not(s.live))
    .then(drawable(2)).expect(safe and s.abandons == 1 and s.staged == 0)
    .then(abandoned).then(drawable(2)).then(frame)
    .expect(safe and s.abandons == 1 and s.draws == 0 and s.rev == 1)
  run stoppedStageTest = init.then(ready).then(acquire).then(drawable(2)).then(stopped)
    .expect(safe and s.staged == 0 and s.phase == 6)
    .then(abandoned).expect(safe and s.rev == 1 and s.abandons == 1 and not(s.valid))

  val verificationCounts = s.phase == 3 and s.dirty and s.stale and s.confirmed == 0 and
    s.borrows == 1 and s.acquisitions == 1 and s.rev == 1 and s.resizes == 1 and
    s.abandons == 0 and s.draws == 1 and s.attaches == 1 and s.submitted == 1 and s.negative == 0
  action fencedProbe = frame.expect(safe and s == prev and verificationCounts)
  run verifyEqualTest = init.then(oldSubmission).then(verifyBegin)
    .expect(safe and s.verifying == 1 and s.gen == 2 and verificationCounts)
    .then(fencedProbe).then(verifyOk)
    .expect(safe and s.verifying == 0 and verificationCounts)
    .then(acquire).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.confirmed == 2 and s.rev == 1 and s.resizes == 1 and
      s.borrows == 2 and s.acquisitions == 2 and s.abandons == 0 and s.draws == 2 and s.submitted == 2)
  run verifyChangedTest = init.then(oldSubmission).then(verifyBegin)
    .then(fencedProbe).then(verifyOk).then(acquire).then(drawable(2)).then(abandoned)
    .expect(safe and s.cached == 2 and s.rev == 2 and s.confirmed == 0 and s.submitted == 1)
    .then(resized).then(acquire).then(drawable(2)).then(drawn).then(attached)
    .expect(safe and s.confirmed == 3 and s.rev == 2 and s.resizes == 2 and
      s.borrows == 3 and s.acquisitions == 3 and s.abandons == 1 and s.draws == 2 and s.submitted == 2)
  run verifyNestedTest = init.then(oldSubmission).then(verifyBegin).then(verifyBegin)
    .expect(safe and s.verifying == 2 and s.gen == 3 and verificationCounts)
    .then(fencedProbe).then(verifyOk)
    .expect(safe and s.verifying == 1 and verificationCounts)
    .then(fencedProbe).then(verifyOk).then(acquire).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.confirmed == 3 and s.verifying == 0 and s.rev == 1 and s.submitted == 2)
  run verifyFailureTest = init.then(oldSubmission).then(verifyBegin)
    .then(fencedProbe).then(verifyFail)
    .expect(safe and not(s.live) and s.verifying == 0 and verificationCounts)
    .then(fencedProbe)
  run verifyStoppedTest = init.then(oldSubmission).then(verifyBegin)
    .then(fencedProbe).then(verifyBegin).then(stopped).then(verifyOk)
    .expect(safe and not(s.live) and s.verifying == 1 and s.gen == 3 and verificationCounts)
    .then(fencedProbe).then(verifyOk).then(fencedProbe)
    .expect(safe and not(s.live) and s.verifying == 0)
}
