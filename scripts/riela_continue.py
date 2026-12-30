"""Follow a local Riela migration across confirmed session and local worker timeouts."""
from collections import deque
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import raven_output


def worker_timeout(name, events):
    """Retry only a terminated local agent. Never advance past an unfinished step."""
    if len(events) < 3:
        return
    stop, end, error = events[-3:]
    session = end.get("sessionId")
    entry = end.get("currentStepId")
    if (not isinstance(session, str) or not re.fullmatch(re.escape(name) + r"-session-[0-9]+", session)
            or entry not in ("implement", "test") or end.get("workflowId") != name
            or end.get("type") != "session_completed" or end.get("exitCode") != 1
            or end.get("status") != "failed"):
        return
    if (error.get("sessionId") != session or error.get("target") != name
            or error.get("exitCode") != 1 or error.get("status") != "failed"
            or error.get("persistedSession") is not True or error.get("failureKind") != "nodeTimeout"
            or not str(error.get("error")).startswith(
                'AdapterExecutionError(code: RielaCore.AdapterExecutionErrorCode.timeout, '
                'message: "local agent process exceeded deadline and was terminated",')):
        return
    count = end.get("nodeExecutions")
    if type(count) is not int or count < 1:
        return
    if (stop.get("type") == "backend_event" and stop.get("backendEventChannel") == "lifecycle"
            and stop.get("backendEventType") == "stop" and stop.get("sessionId") == session
            and stop.get("workflowId") == name and stop.get("status") == "running"
            and stop.get("stepId") == stop.get("currentStepId") == stop.get("nodeId") == entry
            and stop.get("nodeExecutions") == count
            and stop.get("executionId")):
        return session, entry


def restart(name, events, retried=None, *, has_proof_gate=False):
    timeout = worker_timeout(name, events)
    if timeout:
        # Stop on a second timeout of the same worker without any intervening step.
        if retried == timeout[1] and events[-2].get("nodeExecutions", 0) <= 1:
            return
        return timeout
    if len(events) < 4:
        return
    step, budget, end, error = events[-4:]
    session = end.get("sessionId", "")
    if not re.fullmatch(re.escape(name) + r"-session-[0-9]+", session):
        return
    if any(e.get("sessionId") != session for e in events[-4:]):
        return
    # A resumed CLI session emits session_failure rather than run_result.
    # Bind its exception text to the immediately preceding budget diagnostic.
    if error.get("type") == "session_failure":
        diagnostic = budget.get("loopBudgetDiagnostic")
        if (error.get("exitCode") != 1
                or error.get("error") != f'loopBudgetExceeded("{diagnostic}")'
                or any(e.get("workflowId") != name for e in (step, budget, end))):
            return
    elif (error.get("failureKind") != "budgetExceeded" or error.get("target") != name
          or error.get("persistedSession") is not True or error.get("status") != "failed"):
        return
    if (step.get("type") != "step_completed" or budget.get("type") != "budget_exceeded"
            or budget.get("loopBudgetAction") != "fail"
            or not str(budget.get("loopBudgetDiagnostic")).startswith("loop budget exceeded: session wall-clock ")
            or not budget.get("loopBudgetElapsedMs", 0) > budget.get("loopBudgetMaxWallClockMs", 0) > 0
            or end.get("type") != "session_completed" or end.get("status") != "failed"
            or end.get("workflowId") != name or end.get("exitCode") != 1):
        return
    entry = end.get("currentStepId")
    if not entry or any(e.get("currentStepId") != entry for e in (step, budget)):
        return
    if has_proof_gate and entry in ("prove", "design-review"):
        # A proof stamp and audit transcript belong to the previous session.
        # Recheck the design inputs before asking for a new verdict.
        return session, "prove"
    if entry in ("review", "accepted"):
        entry = "verify"
    if entry in ("design", "design-revision", "design-review", "implement", "test", "verify"):
        return session, entry


def signature(directory):
    return [(p.relative_to(directory), hashlib.sha256(p.read_bytes()).digest())
            for p in sorted(directory.rglob("*")) if p.is_file() and "__pycache__" not in p.parts]


def follow(name, pid):
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name) or pid <= 1:
        raise ValueError("invalid workflow or PID")
    defs = Path(".riela/workflows")
    source = defs / name
    graph = json.loads((source / "workflow.json").read_text())
    if graph["workflowId"] != name or graph["loop"]["kind"] != "design-implement-review":
        raise ValueError("unsupported workflow")
    has_proof_gate = any(step["id"] == "prove" for step in graph["steps"])
    original = signature(source)
    state = raven_output.home() / ("continue-" + name)
    state.mkdir(exist_ok=True)
    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        files = subprocess.check_output(["lsof", "-a", "-p", str(pid), "-d", "cwd,1", "-Fn"], text=True)
        cwd, log = [Path(s[1:]) for s in files.splitlines() if s.startswith("n")]
        cmd = subprocess.check_output(["ps", "-p", str(pid), "-o", "command="], text=True).split()
        owned = cmd[1:4] == ["workflow", "run", name] or (
            cmd[1:3] == ["session", "resume"] and len(cmd) >= 4
            and re.fullmatch(re.escape(name) + r"-session-[0-9]+", cmd[3]))
        if (not cwd.samefile(Path.cwd()) or not log.is_file() or Path(cmd[0]).name != "riela"
                or not owned):
            raise ValueError("unrelated process")
        stamp = log.stat()
        print("following", name, pid, log, flush=True)
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(15)
        if not os.path.samestat(stamp, log.stat()) or log.stat().st_size < stamp.st_size:
            raise ValueError("log replaced")
        retried = None
        while True:
            with log.open() as stream:
                events = [json.loads(s) for s in deque(stream, 4)]
            pending = restart(name, events, retried, has_proof_gate=has_proof_gate)
            if not pending or original != signature(source):
                print("no automatic continuation", log, flush=True)
                return
            session, entry = pending
            retried = entry if worker_timeout(name, events) else None
            claim = state / session
            claim.mkdir()
            log = claim / "run.jsonl"
            print("continuing", session, entry, log, flush=True)
            command = ["riela", "workflow", "run", name, "--entry-step", entry,
                       "--workflow-definition-dir", str(defs), "--working-dir", str(Path.cwd()),
                       "--max-steps", "800", "--max-loop-iterations", "200", "--output", "jsonl"]
            with log.open("x") as out, (claim / "stderr").open("x") as err:
                result = subprocess.run(command, stdout=out, stderr=err)
            if result.returncode != 1:
                raise SystemExit(result.returncode)


if __name__ == "__main__":
    follow(sys.argv[1], int(sys.argv[2]))
