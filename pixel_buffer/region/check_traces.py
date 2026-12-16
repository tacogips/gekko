"""Generate and replay region traces. Does not grant overall workflow approval."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
REGION = ROOT / "pixel_buffer/region"
SPEC = REGION / "region.qnt"
RAVEN = ROOT / ".raven/raven"
DIRECTED = {"retryTest": 14, "discardTest": 12, "submitTest": 15, "rollbackTest": 12}
SEEDS = (41, 73)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(log, argv, cwd=ROOT, expected=0, timeout=1800):
    args = list(map(str, argv))
    print(json.dumps(dict(argv=args, cwd=str(cwd), log=log.name, expected=expected,
                          env={k: os.getenv(k) for k in ("MISE_JOBS", "TMPDIR", "TMP", "TEMP")})),
          file=log, flush=True)
    start = time.monotonic()
    with subprocess.Popen(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          start_new_session=True) as proc:
        try:
            data = proc.communicate(timeout=timeout)[0]
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            data = proc.communicate()[0]
            print(data.decode(errors="replace"), "TIMEOUT", proc.returncode,
                  time.monotonic() - start, file=log, flush=True)
            raise
    output = data.decode(errors="replace")
    print(output, "exit", proc.returncode, "seconds", time.monotonic() - start, file=log, flush=True)
    if proc.returncode != expected:
        raise RuntimeError(f"exit {proc.returncode}, expected {expected}: {args[0]} ({log.name})")
    return output


def inspect_trace(path, steps, counts):
    raw = path.read_bytes()
    itf = json.loads(raw)
    require(itf["#meta"]["status"] == "ok", f"failed trace {path}")
    states = itf["states"]
    require(len(states) == steps + 1, f"wrong trace length {path}")
    require(states[0]["act"]["op"] == "init", f"missing initialization {path}")
    for previous, state in zip(states, states[1:]):
        require(state["legal"] is True, f"illegal transition {path}")
        op = state["act"]["op"]
        st = int(state["result"]["st"]["#bigint"])
        counts[f"{op}/{st}"] += 1
        if op == "draw" and st == 0:
            if state["binding"] == previous["binding"]:
                counts["skip"] += 1
            else:
                counts["orientation/" + state["act"]["code"]["#bigint"]] += 1
        if op == "cancel" and state["disposition"]["#bigint"] == "4":
            counts["shared-discard"] += 1
        if op == "poll" and st == 21 and previous["disposition"]["#bigint"] == "1":
            counts["pending-repeat"] += 1
    return hashlib.sha256(raw).hexdigest()


def generate(work, log):
    names = re.findall(r"^\s*run\s+(\w+)\s*=", SPEC.read_text(), re.M)
    require(sorted(names) == sorted(DIRECTED), "directed trace inventory drift")
    run(log, [RAVEN, "quint", "check", SPEC])
    quint = ["mise", "exec", "--", "quint"]
    files = {}
    for name, length in DIRECTED.items():
        pattern = work / (name + ".{}.itf.json")
        output = run(log, [*quint, "test", SPEC, "--backend", "rust", "--seed", 41,
                           "--match", f"^{name}$", "--max-samples", 1, "--out-itf", pattern])
        paths = list(work.glob(name + "*.itf.json"))
        require(len(paths) == 1 and "1 passing" in output, f"missing directed test {name}")
        files[paths[0]] = length
    for seed in SEEDS:
        folder = work / str(seed)
        folder.mkdir()
        # The pinned Rust evaluator splits output names at dots. Use a relative template.
        output = run(log, [*quint, "run", SPEC, "--backend", "rust", "--init", "init",
                           "--step", "step", "--invariant", "safe", "--seed", seed,
                           "--max-samples", 100, "--n-traces", 100, "--max-steps", 50,
                           "--out-itf", "random.{}.itf.json"], cwd=folder)
        paths = sorted(folder.glob("*.itf.json"))
        require(len(paths) == 100 and "Checked invariants: safe" in output, f"seed {seed}")
        files.update(dict.fromkeys(paths, 50))
    return files


def audit(files, log):
    counts = Counter()
    for path, steps in files.items():
        digest = inspect_trace(path, steps, counts)
        print(path, steps, digest, file=log)
    required = {"skip", "shared-discard", "pending-repeat", "acquire/10", "draw/16",
                "draw/18", "draw/14", "draw/20", "poll/22", "poll/0", "cancel/17",
                "destroy/3", "acquire/13", "open/13", "draw/8", "draw/6", "draw/4"}
    required.update(f"orientation/{i}" for i in range(8))
    print(json.dumps(counts, sort_keys=True), file=log, flush=True)
    require(required <= counts.keys(), f"missing transition coverage {required - counts.keys()}")


def controls(work, exe, trace, log):
    # Only run after every unmodified trace passes on this exact executable.
    for name, diagnostic in (
        ("status", "field status: expected 10 actual 0"),
        ("ticket", "field regs[0].generation: expected 40 actual 1"),
        ("clip", "field path: expected 1 actual 0"),
        ("extra", "Unexpected_Field: act/extra"),
        ("empty", "kind BAD_TRACE"),
        ("init-only", "region: no transitions"),
    ):
        test = json.loads(trace.read_bytes())
        row = test["states"][4]
        if name == "status":
            row["result"]["st"]["#bigint"] = "10"
        elif name == "ticket":
            row["regs"][0]["g"]["#bigint"] = "40"
        elif name == "clip":
            row["act"]["clip"]["w"]["#bigint"] = "0"
        elif name == "extra":
            row["act"]["extra"] = True
        else:
            test["states"] = test["states"][:int(name == "init-only")]
        dest = work / f"{exe.name}-{name}.invalid.json"
        dest.write_text(json.dumps(test))
        output = run(log, [exe, dest], expected=1)
        require(diagnostic in output, f"{name} rejected for wrong reason")
        if name in ("status", "ticket", "clip"):
            require("step 4 action draw kind STATE_MISMATCH" in output, f"{name} wrong step")

            if name == "ticket":
                small = work / f"{exe.name}-ticket.min.json"
                run(log, [RAVEN, "quint", "shrink", dest, small, "--runner", exe])
                require(len(json.loads(small.read_bytes())["states"]) == 5, "wrong failing prefix")
                reduced = run(log, [exe, small], expected=1)
                require(diagnostic in reduced and "step 4 action draw kind STATE_MISMATCH" in reduced,
                        "shrunk failure changed")

def replay(work, files, log):
    submit = next(p for p in files if p.name.startswith("submitTest"))
    for mode in ("debug", "speed"):
        exe = work / ("replay-" + mode)
        run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/region/replay",
                  "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                  "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"])
        output = run(log, [exe, *files])
        require(f"Replayed {len(files)} traces (pixel-buffer-region) leaks=0 bad_frees=0" in output
                and f"COVERAGE traces={len(files)} steps={sum(files.values())}" in output.splitlines(),
                f"incomplete {mode} replay")
        controls(work, exe, submit, log)


def check_traces(evidence):
    """Return only the two completed stage logs for the outer workflow."""
    work = evidence / "traces"
    work.mkdir()
    with (work / "quint.log").open("x") as log:
        files = generate(work, log)
        audit(files, log)
    with (work / "replay.log").open("x") as log:
        replay(work, files, log)
    return {"quint": "traces/quint.log", "replay": "traces/replay.log"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    out = parser.parse_args().evidence.resolve(strict=True)
    require(out.is_relative_to(ROOT / ".raven"), "use a fresh directory under .raven")
    base = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip()
    with tempfile.TemporaryDirectory(dir=base, prefix="run.") as scratch:
        os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS="1")
        print(json.dumps(check_traces(out)))
