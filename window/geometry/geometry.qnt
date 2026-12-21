module geometry {
  // Phase describes the outstanding boundary even if the owner has stopped.
  // 0 front, 1 sample, 2 initial resize, 3 idle,
  // 4 renderer, 5 drawable, 6 abandonment, 7 changed resize, 8 draw, 9 attach, 10 internal retry.
  pure val limit = 4
  type S = { phase:int, live:bool, dead:bool, failed:bool, valid:bool, legacyValid:bool,
    gen:int, confirmed:int, stale:bool, dirty:bool, cached:int, rev:int,
    verifying:int, token:int, staged:int, stageGen:int, fronts:int, samples:int, resizes:int,
    attempts:int, parked:bool, borrows:int, acquisitions:int,
    abandons:int, draws:int, attaches:int, submitted:int, negative:int }
  var s:S
  var prev:S
  var op:str
  var arg:int
  pure val start = { phase:0, live:true, dead:false, failed:false, valid:false, legacyValid:false,
    gen:1, confirmed:0, stale:false, dirty:false, cached:0, rev:0, token:0,
    verifying:0, staged:0, stageGen:0, attempts:0, parked:false, fronts:1, samples:0, resizes:0, borrows:0, acquisitions:0, abandons:0, draws:0, attaches:0, submitted:0, negative:0 }
  pure def usable(x:S):bool = x.live and not(x.dead)
  pure def stop(x:S):S = { ...x, live:false, valid:false, confirmed:0, staged:0, stageGen:0 }
  pure def bump(x:S):S = { ...x, gen: if (x.gen < limit) x.gen+1 else limit,
    dead:x.gen == limit, valid:x.valid and x.gen < limit,
    legacyValid:x.legacyValid and x.gen < limit, confirmed:0,
    stale:true, dirty:true, staged:0, stageGen:0 }
  pure def publish(x:S,m:int,p:int):S = { ...x, cached:m, rev:x.rev+1, valid:true, legacyValid:true,
    confirmed:0, stale:false, phase:p, token:0, staged:0, stageGen:0, resizes:x.resizes+1 }
  pure def abandon(x:S):S =
    { ...x, phase:6, token:0, abandons:x.abandons+1 }
  pure def endCycle(x:S):S =
    { ...x, phase:3, token:0, attempts:0 }
  pure def retryBoundary(x:S):S =
    if (not(usable(x))) endCycle(x)
    else if (x.attempts == 3) { ...endCycle(x), parked:true, dirty:true }
    else { ...x, phase:10, token:0 }
  pure def borrow(x:S):S =
    { ...x, phase:4, token:x.gen, attempts:x.attempts+1, borrows:x.borrows+1 }

  pure def startupHeld(x:S):bool = x.phase < 3
  pure def verificationInput(x:S,a:str):bool =
    if (a == "verify_begin") x.phase == 3 and usable(x) and x.verifying == 0
    else if (a == "verify_nested") x.phase == 3 and usable(x) and x.verifying == 1
    else if (a == "verify_ok" or a == "verify_fail") x.phase == 3 and x.verifying == 1
    else false

  // At an internal retry the next operation comes from the running loop.
  // With a verifier open, only its scripted nested delivery/probes can run.
  pure def supported(x:S,a:str):bool =
    if (Set("verify_begin","verify_nested","verify_nested_fail","verify_ok","verify_fail").contains(a)) verificationInput(x,a)
    else if (x.phase == 10) a == "retry"
    else if (x.verifying > 0) Set("frame","request","stop").contains(a)
    else if (a == "retry") false
    else if (a == "resume") x.phase == 3 and x.parked and usable(x)
    else if (a == "front") x.phase == 0
    else if (a == "sample") x.phase == 1
    else if (a == "resize_return") x.phase == 2 or x.phase == 7
    else if (a == "renderer_return") x.phase == 4
    else if (a == "drawable_return") x.phase == 5
    else if (a == "abandon_return") x.phase == 6
    else if (a == "draw_return") x.phase == 8
    else if (a == "attach_return") x.phase == 9
    else true
  pure def move(x:S,a:str,m:int):S =
    if (not(supported(x,a))) x
    else if (a == "stop") stop(x)
    else if (a == "notify" and usable(x)) bump(x)
    else if (a == "verify_begin") {
      val revoked = bump(x)
      if (revoked.dead) revoked else { ...revoked, verifying:1 }
    }
    else if (a == "verify_nested") bump(x)
    else if (a == "verify_ok" and x.verifying > 0) { ...x, verifying:0 }
    else if (a == "verify_fail" and x.verifying > 0)
      { ...stop(x), verifying:0 }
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
    else if (a == "resize_return")
      if (x.phase == 7) retryBoundary(x)
      else { ...x, phase:3, token:0, dirty:x.dirty or usable(x) }
    else if (a == "frame" and x.phase == 3 and usable(x) and x.dirty and not(x.parked) and x.verifying == 0)
      borrow(x)
    else if (a == "retry") borrow(x)
    else if (a == "resume") { ...x, parked:false }
    else if (a == "renderer_return" and x.phase == 4)
      if (usable(x) and x.token == x.gen)
        { ...x, phase:5, acquisitions:x.acquisitions+1 }
      else retryBoundary(x)
    else if (a == "drawable_return" and x.phase == 5)
      if (not(usable(x)) or x.token != x.gen) abandon(x)
      else if (m == x.cached)
        { ...x, phase:8, token:0, confirmed:x.gen, stale:false, dirty:false, draws:x.draws+1 }
      else {
        val y = bump(x)
        if (y.dead) abandon(y)
        else abandon({ ...y, staged:m, stageGen:y.gen })
      }
    else if (a == "abandon_return" and x.phase == 6)
      if (usable(x) and x.staged != 0 and x.stageGen == x.gen) publish(x,x.staged,7)
      else retryBoundary({ ...x, staged:0, stageGen:0 })
    else if (a == "draw_return" and x.phase == 8)
      if (usable(x)) { ...x, phase:9, attaches:x.attaches+1 }
      else { ...endCycle(x), abandons:x.abandons+1, negative:x.negative+1 }
    else if (a == "attach_return" and x.phase == 9)
      if (usable(x)) { ...endCycle(x), submitted:x.submitted+1 }
      else { ...endCycle(x), abandons:x.abandons+1, negative:x.negative+1 }
    else x

  action init = all { s'=start, prev'=start, op'="init", arg'=0 }
  action act(a:str,m:int):bool = all { supported(s,a), prev'=s, op'=a, arg'=m, s'=move(s,a,m) }
  action frame = act("frame",0)
  action notify = act("notify",0)
  action front = act("front",0)
  action renderer = act("renderer_return",0)
  action drawable(m:int):bool = all { m != 0, act("drawable_return",m) }
  action abandoned = act("abandon_return",0)
  action resized = act("resize_return",0)
  action drawn = act("draw_return",0)
  action attached = act("attach_return",0)
  action stopped = act("stop",0)
  action verifyBegin = act("verify_begin",0)
  action verifyNested = act("verify_nested",0)
  action verifyOk = act("verify_ok",0)
  action verifyFail = act("verify_fail",0)
  action step = {
    nondet candidateTuple = Set(1,2).oneOf()
    nondet sampleTuple = Set(0,1,2).oneOf()
    any { frame, act("retry",0), act("resume",0), notify, front, renderer, drawable(candidateTuple),
      abandoned, resized, stopped, drawn, attached, act("request",0), act("sample",sampleTuple),
      verifyBegin, verifyNested, verifyOk, verifyFail }
  }

  val verifiedDelivery = op == "verify_begin" and verificationInput(prev,op)
  val verifyEntering = verifiedDelivery and prev.gen < limit
  val verifyReturning = (op == "verify_ok" or op == "verify_fail") and verificationInput(prev,op)
  val delivered = (op == "notify" and usable(prev)) or verifiedDelivery or op == "verify_nested"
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
    s.legacyValid == (not(s.dead) and s.cached != 0),
    s.valid == (s.live and s.legacyValid),
    s.confirmed == 0 or (s.confirmed == s.gen and not(s.stale) and s.valid and
      (s.phase == 3 or s.phase == 4 or s.phase == 5 or s.phase == 6 or s.phase == 8 or s.phase == 9 or s.phase == 10)),
    (s.phase == 2 or s.phase == 7) implies (s.confirmed == 0 and s.token == 0),
    (s.staged != 0) == (s.stageGen != 0),
    (s.staged != 0) implies (s.phase == 6 and s.stageGen == s.gen and usable(s) and
      s.confirmed == 0 and s.stale),
    (op == "frame" and (prev.phase != 3 or prev.verifying > 0)) implies (s == prev),
    s.verifying == prev.verifying + (if (verifyEntering) 1 else if (verifyReturning) -1 else 0),
    (verifiedDelivery and prev.gen == limit) implies
      (s.verifying == 0 and s.live and s.dead and not(s.valid or s.legacyValid) and
        s.cached == prev.cached and s.borrows == prev.borrows and
        not(verificationInput(s,"verify_ok")) and not(verificationInput(s,"verify_fail"))),
    verifyReturning implies (s.dirty == prev.dirty and s.confirmed == 0),
    (verifyReturning and (op == "verify_fail" or not(prev.live))) implies not(s.live),
    (s.phase < 3) implies (s.borrows == 0 and s.acquisitions == 0 and s.draws == 0),
    (delivered or (candidate and fresh and arg != prev.cached)) implies
      (s.confirmed == 0 and s.dirty and s.stale and
        (if (prev.gen == limit) s.dead else s.gen == prev.gen+1)),
    s.attempts >= 0 and s.attempts <= 3,
    (s.phase < 4) == (s.attempts == 0),
    (s.phase == 10) implies (s.attempts < 3 and usable(s) and s.verifying == 0 and
      not(verificationInput(s,"verify_begin"))),
    s.verifying >= 0 and s.verifying <= 1,
    (s.verifying > 0) implies s.phase == 3,
    (op == "verify_nested") implies (s.verifying == 1 and s.phase == 3 and
      s.borrows == prev.borrows and s.live == prev.live),
    (s.parked) implies (s.phase == 3 and s.dirty),
    s.borrows == prev.borrows + (if ((op == "retry" and prev.phase == 10) or
      (op == "frame" and prev.phase == 3 and usable(prev) and prev.dirty and
      not(prev.parked) and prev.verifying == 0)) 1 else 0),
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
    terminalStartupReturn implies (not(startupHeld(s)) and s.phase == 3 and s.token == 0 and s.dirty == prev.dirty),
    s.failed == (prev.failed or metricsFailure),
    metricsFailure implies not(s.live),
    prev.dead implies (s.dead and s.confirmed == 0 and s.rev == prev.rev and
      s.draws == prev.draws and s.acquisitions == prev.acquisitions),
    not(prev.live) implies (not(s.live) and s.rev == prev.rev and s.draws == prev.draws)
  }

  action ready = front.then(act("sample",1)).expect(safe and s.valid and s.confirmed == 0)
    .then(resized)
  action atLimit = notify.then(notify).then(notify).expect(safe and s.gen == limit and not(s.dead))
  action acquire = frame.then(renderer)
  action retry = act("retry",0).then(renderer)
  run startupTest = init.then(act("request",0)).then(frame)
    .expect(safe and s.dirty and s.borrows == 0)
    .then(front).then(frame).expect(safe and s.acquisitions == 0)
    .then(act("sample",1)).expect(safe and s.rev == 1 and s.confirmed == 0)
    .then(notify).then(frame).expect(safe and s.stale and s.borrows == 0)
    .then(resized).expect(safe and s.rev == 1 and s.stale and s.dirty)
  val noFrames = s.borrows == 0 and s.acquisitions == 0 and s.abandons == 0 and
    s.draws == 0 and s.attaches == 0 and s.submitted == 0 and s.negative == 0
  run stoppedFrontTest = init.then(stopped)
    .expect(safe and s.phase == 0 and startupHeld(s) and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 0 and s.resizes == 0 and noFrames)
    .then(front)
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 0 and s.resizes == 0 and noFrames)
  run stoppedSampleTest = init.then(front).then(stopped)
    .expect(safe and s.phase == 1 and startupHeld(s) and s.token == 1 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(act("sample",0))
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run cleanFailureTest = init.then(front)
    .expect(safe and s.phase == 1 and startupHeld(s) and s.token == 1 and not(s.dirty) and not(s.failed) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(act("sample",0))
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and s.failed and not(s.live) and s.rev == 0 and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run stoppedInitialResizeTest = init.then(front).then(act("sample",1)).then(stopped)
    .expect(safe and s.phase == 2 and startupHeld(s) and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 1 and s.fronts == 1 and s.samples == 1 and s.resizes == 1 and noFrames)
    .then(resized)
    .expect(safe and s.phase == 3 and s.token == 0 and not(s.dirty) and not(s.failed) and s.rev == 1 and s.fronts == 1 and s.samples == 1 and s.resizes == 1 and noFrames)
  run failureTest = init.then(front).then(notify).then(act("sample",0))
    .expect(safe and s.failed and not(s.live) and s.rev == 0 and s.phase == 3 and s.token == 0 and s.dirty and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
    .then(frame).expect(safe and s.borrows == 0 and s.rev == 0)
  run exhaustedStartupSampleTest = init.then(front).then(atLimit).then(notify)
    .expect(safe and s.dead and s.phase == 1 and s.token == 1 and s.dirty and noFrames)
    .then(act("sample",1)).then(frame)
    .expect(safe and s.live and s.phase == 3 and s.token == 0 and s.dirty and not(s.failed)
      and s.fronts == 1 and s.samples == 1 and s.resizes == 0 and noFrames)
  run raceTest = init.then(front).then(notify).then(act("sample",1))
    .expect(safe and s.rev == 0 and s.dirty)
    .then(acquire).then(drawable(1)).then(abandoned)
    .expect(safe and s.phase == 7 and s.confirmed == 0 and s.rev == 1)
    .then(resized).then(retry).then(drawable(1))
    .expect(safe and s.confirmed == 3 and s.draws == 1 and s.abandons == 1)
  run equalTest = init.then(ready).then(acquire).then(drawable(1)).then(drawn).then(attached).then(notify)
    .expect(safe and s.confirmed == 0 and s.stale and s.gen == 2)
    .then(acquire).then(drawable(1))
    .expect(safe and s.confirmed == 2 and s.rev == 1 and s.draws == 2)
  run rendererRaceTest = init.then(ready).then(frame).then(notify).then(renderer)
    .expect(safe and s.phase == 10 and s.borrows == 1 and s.acquisitions == 0 and s.abandons == 0)
    .then(retry).then(drawable(1)).expect(safe and s.confirmed == 2)
  run staleTest = init.then(ready).then(acquire).then(notify).then(drawable(1))
    .expect(safe and s.phase == 6 and s.abandons == 1 and s.stale and s.confirmed == 0)
    .then(abandoned).expect(safe and s.rev == 1 and s.draws == 0)
  run abandonTest = init.then(ready).then(acquire).then(drawable(2))
    .expect(safe and s.staged == 2 and s.stageGen == 2 and s.cached == 1 and s.rev == 1)
    .then(notify).expect(safe and s.staged == 0 and s.gen == 3)
    .then(abandoned).expect(safe and s.rev == 1 and s.stale)
    .then(retry).then(drawable(1)).expect(safe and s.confirmed == 3 and s.rev == 1)
  run resizeTest = init.then(ready).then(acquire).then(drawable(2)).then(abandoned)
    .expect(safe and s.phase == 7 and s.cached == 2 and s.confirmed == 0 and s.rev == 2)
    .then(frame).expect(safe and s.acquisitions == 1)
    .then(notify).expect(safe and s.phase == 7 and s.stale and s.confirmed == 0)
    .then(resized).expect(safe and s.phase == 10 and s.attempts == 1 and
      not(verificationInput(s,"verify_begin")) and not(verificationInput(s,"verify_ok")) and
      not(verificationInput(s,"verify_fail")) and s.stale and s.confirmed == 0 and s.dirty)
    .then(retry).expect(safe and s.token == 3 and s.confirmed == 0)
    .then(drawable(2)).expect(safe and s.confirmed == 3 and s.rev == 2 and s.draws == 1)
  run verifiedNotificationLimitTest = init.then(oldSubmission).then(atLimit)
    .then(verifyBegin)
    .expect(safe and s.phase == 3 and s.live and s.dead and s.gen == limit and
      s.verifying == 0 and not(s.valid or s.legacyValid) and s.cached == 1 and s.rev == 1 and
      s.stale and s.dirty and s.confirmed == 0 and s.borrows == 1 and s.acquisitions == 1 and
      s.draws == 1 and s.submitted == 1 and not(supported(s,"verify_ok")) and
      not(supported(s,"verify_fail")))
    .then(frame).expect(safe and s == prev)
  run nestedVerifiedNotificationLimitTest = init.then(oldSubmission).then(notify).then(notify)
    .then(verifyBegin).expect(safe and s.gen == limit and not(s.dead) and s.verifying == 1)
    .then(verifyNested).expect(safe and s.dead and s.verifying == 1 and supported(s,"verify_ok"))
    .then(frame).expect(safe and s == prev)
    .then(verifyOk).expect(safe and s.verifying == 0 and s.live and s.dead and s.submitted == 1)
  run discoveryLimitTest = init.then(ready).then(atLimit).then(acquire).then(drawable(2))
    .expect(safe and s.dead and not(s.valid or s.legacyValid) and s.cached == 1 and s.staged == 0 and s.abandons == 1)
    .then(abandoned).then(frame).expect(safe and s.rev == 1 and s.acquisitions == 1)
  run acquisitionLimitTest = init.then(ready).then(atLimit).then(acquire).then(notify)
    .expect(safe and s.dead and not(s.valid or s.legacyValid) and s.cached == 1 and s.phase == 5 and s.token == limit)
    .then(drawable(1)).expect(safe and s.abandons == 1 and s.draws == 0)
    .then(abandoned).then(frame).expect(safe and s.phase == 3 and s.acquisitions == 1)
  action oldSubmission = ready.then(acquire).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.submitted == 1 and s.negative == 0 and s.attaches == 1)
  run drawLimitTest = init.then(oldSubmission).then(atLimit).then(acquire).then(drawable(1))
    .then(notify).expect(safe and s.dead and s.phase == 8 and s.draws == 2 and s.submitted == 1)
    .then(drawn).expect(safe and s.phase == 3 and s.submitted == 1 and
      s.attaches == 1 and s.abandons == 1 and s.negative == 1)
  run attachLimitTest = init.then(oldSubmission).then(atLimit).then(acquire).then(drawable(1)).then(drawn)
    .then(notify).expect(safe and s.dead and s.phase == 9 and s.draws == 2 and s.submitted == 1)
    .then(attached).expect(safe and s.phase == 3 and s.submitted == 1 and
      s.attaches == 2 and s.abandons == 1 and s.negative == 1)
  run stagedLimitTest = init.then(ready).then(notify).then(notify).then(acquire).then(drawable(2))
    .expect(safe and s.stageGen == limit and s.staged == 2 and not(s.dead))
    .then(notify).expect(safe and s.dead and s.phase == 6 and s.staged == 0)
    .then(abandoned).expect(safe and s.rev == 1 and s.abandons == 1)
  run stoppedCandidateTest = init.then(ready).then(acquire).then(stopped)
    .expect(safe and s.phase == 5 and not(s.live))
    .then(drawable(2)).expect(safe and s.abandons == 1 and s.staged == 0)
    .then(abandoned).then(frame)
    .expect(safe and s.abandons == 1 and s.draws == 0 and s.rev == 1)
  run stoppedStageTest = init.then(ready).then(acquire).then(drawable(2)).then(stopped)
    .expect(safe and s.staged == 0 and s.phase == 6)
    .then(abandoned).expect(safe and s.rev == 1 and s.abandons == 1 and not(s.valid))

  run verificationRetryBoundaryTest = init.then(ready).then(frame).then(notify).then(renderer)
    .expect(safe and s.phase == 10 and s.attempts == 1 and
      not(verificationInput(s,"verify_begin")) and not(verificationInput(s,"verify_ok")) and
      not(verificationInput(s,"verify_fail")))
    .then(retry).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.phase == 3 and s.attempts == 0 and
      verificationInput(s,"verify_begin") and not(verificationInput(s,"verify_ok")))
    .then(verifyBegin)
    .expect(safe and s.verifying == 1 and s.borrows == 2 and s.acquisitions == 1 and s.submitted == 1)
    .then(verifyOk).expect(safe and s.verifying == 0)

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
    .then(resized).then(retry).then(drawable(2)).then(drawn).then(attached)
    .expect(safe and s.confirmed == 3 and s.rev == 2 and s.resizes == 2 and
      s.borrows == 3 and s.acquisitions == 3 and s.abandons == 1 and s.draws == 2 and s.submitted == 2)
  action nestedProbe = verifyBegin.then(fencedProbe).then(verifyNested)
    .expect(safe and s.verifying == 1 and s.gen == 3 and verificationCounts and
      not(supported(s,"verify_begin")) and not(supported(s,"verify_nested_fail")))
    .then(fencedProbe)
  run verifyNestedTest = init.then(oldSubmission).then(nestedProbe)
    .then(verifyOk).then(acquire).then(drawable(1)).then(drawn).then(attached)
    .expect(safe and s.confirmed == 3 and s.verifying == 0 and s.rev == 1 and s.submitted == 2)
  run verifyNestedChangedTest = init.then(oldSubmission).then(nestedProbe)
    .then(verifyOk).then(acquire).then(drawable(2)).then(abandoned)
    .expect(safe and s.gen == limit and s.cached == 2 and s.confirmed == 0 and
      s.rev == 2 and s.abandons == 1 and s.submitted == 1)
    .then(resized).then(retry).then(drawable(2)).then(drawn).then(attached)
    .expect(safe and s.confirmed == limit and s.verifying == 0 and s.rev == 2 and
      s.resizes == 2 and s.borrows == 3 and s.acquisitions == 3 and
      s.abandons == 1 and s.draws == 2 and s.submitted == 2)
  run innerVerifierFailureRejectedTest = init.then(oldSubmission).then(verifyBegin)
    .expect(safe and not(supported(s,"verify_nested_fail")))
    .then(verifyNested)
    .expect(safe and s.verifying == 1 and not(supported(s,"verify_nested_fail")) and
      move(s,"verify_nested_fail",0) == s and supported(s,"verify_fail"))
    .then(verifyOk).expect(safe and s.verifying == 0 and s.live)
  run verifyFailureTest = init.then(oldSubmission).then(verifyBegin)
    .then(fencedProbe).then(verifyFail)
    .expect(safe and not(s.live) and s.verifying == 0 and verificationCounts)
    .then(fencedProbe)
  run verifyStoppedTest = init.then(oldSubmission).then(nestedProbe).then(stopped)
    .expect(safe and not(s.live) and s.verifying == 1 and s.gen == 3 and verificationCounts)
    .then(fencedProbe).then(verifyOk).then(fencedProbe)
    .expect(safe and not(s.live) and s.verifying == 0)

}

// Scheduling projection. Each active retry scripts a stale acquisition with
// a delivered invalidation. A settled submission may flush once to a passive
// display callback. The geometry module tracks candidate ownership separately.
module retry_schedule {
  type Cycle = { active:bool, parked:bool, dirty:bool, deferred:bool,
    displaying:bool, live:bool, waiting:bool, attempts:int, displays:int }
  var cycle:Cycle
  var prior:Cycle
  var event:str

  pure val start = { active:false, parked:false, dirty:true, deferred:false,
    displaying:true, live:true, waiting:false, attempts:0, displays:1 }

  pure def parkRetry(x:Cycle):Cycle =
    { ...x, parked:true, dirty:true, active:false, deferred:false }

  // Restrict scripted scope operations to realizable callback boundaries.
  // An explicit request in an occupied display scope is scripted only when
  // parked, where it cannot start another display.
  pure def supported(x:Cycle,e:str):bool =
    if (Set("retry","submit","skip","invalid_draw").contains(e)) x.active and x.live
    else if (e == "enter") not(x.active) or x.deferred
    else if (e == "display_return") x.displaying and not(x.active)
    else if (e == "wait") x.live and x.parked and not(x.displaying)
    else if (e == "request") not(x.active) and (not(x.displaying) or x.parked)
    else if (e == "stop") not(x.active)
    else true

  pure def advanceCycle(x:Cycle,e:str):Cycle =
    if (e == "enter" and x.live and x.dirty and not(x.waiting or x.parked or x.active))
      { ...x, active:true, attempts:1 }
    else if (e == "retry")
      if (x.attempts < 3) { ...x, attempts:x.attempts+1, deferred:true }
      else parkRetry(x)
    else if (e == "skip" or e == "invalid_draw")
      if (x.deferred) parkRetry(x)
      else { ...x, active:false }
    else if (e == "submit")
      { ...x, active:false, dirty:false, deferred:false,
        displays:x.displays + (if (x.deferred) 1 else 0) }
    else if (e == "display_return") { ...x, displaying:false }
    else if (e == "health_threshold" and x.dirty and x.live and
      not(x.active or x.displaying or x.waiting))
      { ...x, parked:false, displaying:true, displays:x.displays+1 }
    else if (e == "wait") { ...x, waiting:true }
    else if (e == "request" and x.live)
      if (x.parked) { ...x, dirty:true, waiting:false }
      else { ...x, dirty:true, waiting:false, displaying:true, displays:x.displays+1 }
    else if (e == "stop") { ...x, live:false }
    else x

  action init = all { cycle'=start, prior'=start, event'="init" }
  action act(e:str):bool = all {
    supported(cycle,e), cycle'=advanceCycle(cycle,e), prior'=cycle, event'=e
  }
  action step = {
    nondet e = Set("enter","retry","submit","skip","invalid_draw",
      "display_return","health_threshold","wait","request","stop")
      .filter(e => supported(cycle,e)).oneOf()
    act(e)
  }

  val transient = event == "skip" or event == "invalid_draw"
  val safe = and {
    cycle.attempts >= 0 and cycle.attempts <= 3,
    cycle.active implies cycle.attempts >= 1,
    (event == "enter" and not(prior.active) and cycle.active) implies cycle.attempts == 1,
    (event == "retry" and prior.attempts < 3) implies
      (cycle.active and cycle.attempts == prior.attempts+1 and cycle.displays == prior.displays),
    (event == "retry" and prior.attempts == 3) implies
      (cycle.parked and cycle.attempts == 3 and cycle.displays == prior.displays),
    (event == "submit" or transient) implies cycle.attempts == prior.attempts,
    cycle.deferred implies cycle.active,
    cycle.parked implies (cycle.dirty and not(cycle.active or cycle.deferred) and cycle.attempts >= 2),
    (transient and prior.deferred) implies
      (cycle.parked and not(cycle.active or cycle.deferred) and cycle.dirty and
        cycle.attempts == prior.attempts and cycle.displays == prior.displays),
    (transient and not(prior.deferred)) implies
      (not(cycle.active or cycle.parked) and cycle.dirty and cycle.displays == prior.displays),
    (prior.parked and (event == "enter" or
      (event == "health_threshold" and (prior.displaying or prior.waiting or not(prior.live)))))
      implies cycle == prior,
    (prior.parked and not(cycle.parked)) implies
      (event == "health_threshold" and prior.live and not(prior.displaying or prior.waiting) and
        cycle.displays == prior.displays+1),
    (event == "request" and prior.live and not(prior.parked)) implies
      (cycle.dirty and not(cycle.waiting) and cycle.displaying and cycle.displays == prior.displays+1),
    (event == "health_threshold" and prior.live and prior.dirty and
      not(prior.active or prior.displaying or prior.waiting)) implies
      (cycle.displaying and cycle.displays == prior.displays+1),
    cycle.displays >= prior.displays,
    not(prior.live) implies (not(cycle.live) and cycle.displays == prior.displays)
  }

  action park = act("enter").expect(safe and cycle.active and cycle.attempts == 1)
    .then(act("retry")).expect(safe and cycle.active and cycle.attempts == 2)
    .then(act("enter")).expect(safe and cycle == prior)
    .then(act("retry")).expect(safe and cycle.active and cycle.attempts == 3)
    .then(act("retry"))
    .expect(safe and cycle.parked and cycle.dirty and cycle.displays == 1)
  run sameStackRetryTest = init.then(park)
    .then(act("enter")).expect(safe and cycle == prior)
    .then(act("request")).then(act("health_threshold")).expect(safe and cycle == prior)
    .then(act("display_return")).then(act("health_threshold"))
    .expect(safe and not(cycle.parked) and cycle.displays == 2)
    .then(act("enter")).expect(safe and cycle.active and cycle.attempts == 1)
    .then(act("submit")).expect(safe and not(cycle.dirty) and cycle.attempts == 1)
  run parkedWaitingTest = init.then(park).then(act("display_return")).then(act("wait"))
    .then(act("health_threshold")).expect(safe and cycle == prior)
    .then(act("request")).then(act("health_threshold"))
    .expect(safe and cycle.displays == 2 and not(cycle.parked))
  run stoppedRetryTest = init.then(park).then(act("stop")).then(act("display_return"))
    .then(act("health_threshold")).then(act("enter"))
    .expect(safe and cycle.displays == 1 and not(cycle.active))
  action transientRecovery(e:str):bool = act("enter").then(act("retry")).then(act(e))
    .expect(safe and cycle.parked and cycle.attempts == 2 and cycle.displaying and cycle.displays == 1)
    .then(act("enter")).expect(safe and cycle == prior)
    .then(act("health_threshold")).expect(safe and cycle == prior)
    .then(act("display_return")).then(act("health_threshold"))
    .expect(safe and not(cycle.parked) and cycle.displays == 2)
    .then(act("enter")).then(act("submit"))
    .expect(safe and not(cycle.dirty) and cycle.attempts == 1 and cycle.displays == 2)
  run staleThenSkipTest = init.then(transientRecovery("skip"))
  run staleThenInvalidDrawTest = init.then(transientRecovery("invalid_draw"))
  run ordinaryDisplayRetryTest = init.then(act("enter"))
    .expect(safe and cycle.active and cycle.attempts == 1 and cycle.displays == 1)
    .then(act("submit")).then(act("display_return"))
    .expect(safe and not(cycle.dirty) and cycle.displays == 1)
    .then(act("request")).expect(safe and cycle.dirty and cycle.displaying and cycle.displays == 2)
    .then(act("enter")).then(act("skip")).then(act("display_return"))
    .expect(safe and not(cycle.parked) and cycle.dirty and not(cycle.displaying) and cycle.displays == 2)
    .then(act("health_threshold")).expect(safe and cycle.displaying and cycle.displays == 3)
}
