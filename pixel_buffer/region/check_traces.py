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
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import odin_build
import raven_output
sys.path.insert(0, str(ROOT / "pixel_buffer"))
try:
    from raven_paths import evidence_path, project_tool
finally:
    sys.path.pop(0)

REGION = ROOT / "pixel_buffer/region"
SPEC = REGION / "region.qnt"
RAVEN = raven_output.RAVEN
DIRECTED = {"retryTest": 14, "discardTest": 12, "submitTest": 15, "rollbackTest": 14}
SEEDS = (41, 73)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(log, argv, cwd=ROOT, expected=0, timeout=1800):
    if expected == 0:
        argv = odin_build.shared(argv, cwd)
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
    def unique_object(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, f"duplicate JSON key {key!r} in {path}")
            result[key] = value
        return result

    def invalid_constant(value):
        raise ValueError(f"invalid JSON constant {value} in {path}")

    itf = json.loads(raw, object_pairs_hook=unique_object, parse_constant=invalid_constant)
    def bigint(value):
        require(isinstance(value, dict) and set(value) == {"#bigint"},
                f"malformed bigint in {path}")
        text = value["#bigint"]
        require(isinstance(text, str) and re.fullmatch(r"0|-?[1-9][0-9]*", text) is not None,
                f"noncanonical bigint in {path}")
        return int(text)

    require(itf["#meta"]["status"] == "ok", f"failed trace {path}")
    states = itf["states"]
    require(len(states) == steps + 1, f"wrong trace length {path}")
    require(states[0]["act"]["op"] == "init", f"missing initialization {path}")
    require(states[0]["legal"] is True, f"illegal initialization {path}")
    for previous, state in zip(states, states[1:]):
        require(state["legal"] is True, f"illegal transition {path}")
        op = state["act"]["op"]
        require(op != "init", f"repeated initialization {path}")
        st = bigint(state["result"]["st"])
        counts[f"{op}/{st}"] += 1
        if op == "draw" and st == 0:
            if state["binding"] == previous["binding"]:
                counts["skip"] += 1
            else:
                counts[f"orientation/{bigint(state['act']['code'])}"] += 1
        if op == "cancel" and bigint(state["disposition"]) == 4:
            counts["shared-discard"] += 1
        if op == "poll" and st == 21 and bigint(previous["disposition"]) == 1:
            counts["pending-repeat"] += 1
    return hashlib.sha256(raw).hexdigest()


def audit_quint_output(output, directed=None):
    lines = [line.strip() for line in output.splitlines()]
    if directed is not None:
        # Treat malformed result records as records too; otherwise a valid
        # summary can hide an additional truncated or failed test result.
        tests = [line for line in lines if re.match(r"(?:ok|fail)(?:\s|$)", line)]
        summaries = [line for line in lines if re.match(r"\d+\s+(?:passing|failing)\b", line)]
        names = [directed] if isinstance(directed, str) else list(directed)
        expected = [f"ok {name} passed 1 test(s)" for name in names]
        require(sorted(tests) == sorted(expected) and len(summaries) == 1
                and re.fullmatch(rf"{len(names)} passing \(\d+ms\)", summaries[0]) is not None,
                f"invalid directed Quint output {directed}")
    else:
        invariants = [line for line in lines if line.startswith("Checked invariants")]
        verdicts = [line for line in lines if re.match(r"\[(?:ok|error|fail)\b", line)]
        require(invariants == ["Checked invariants: safe"] and len(verdicts) == 1
                and re.fullmatch(r"\[ok\] No violation found \(\d+ms at \d+ traces/second\)\.",
                                 verdicts[0]) is not None,
                "invalid Quint invariant output")


def generate(work, log):
    names = re.findall(r"^\s*run\s+(\w+)\s*=", SPEC.read_text(), re.M)
    require(sorted(names) == sorted(DIRECTED), "directed trace inventory drift")
    run(log, [RAVEN, "quint", "check", SPEC])
    quint = project_tool("quint")
    files = {}
    for name, length in DIRECTED.items():
        pattern = name + ".{}.itf.json"
        output = run(log, [quint, "test", SPEC, "--backend", "rust", "--seed", 41,
                           "--match", f"^{name}$", "--max-samples", 1, "--out-itf", pattern], cwd=work)
        paths = list(work.glob(name + "*.itf.json"))
        require(len(paths) == 1, f"missing directed test {name}")
        audit_quint_output(output, name)
        files[paths[0]] = length
    for seed in SEEDS:
        folder = work / str(seed)
        folder.mkdir()
        # The pinned Rust evaluator splits output names at dots. Use a relative template.
        output = run(log, [quint, "run", SPEC, "--backend", "rust", "--init", "init",
                           "--step", "step", "--invariant", "safe", "--seed", seed,
                           "--max-samples", 100, "--n-traces", 100, "--max-steps", 50,
                           "--out-itf", "random.{}.itf.json"], cwd=folder)
        paths = sorted(folder.glob("*.itf.json"))
        require(len(paths) == 100, f"seed {seed}")
        audit_quint_output(output)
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


CONTROL_FIELDS = {
    "status": ["field status: expected 10 actual 0"],
    "ticket": ["field regs[0].generation: expected 40 actual 1"],
    "clip": ["field path: expected 1 actual 0", "field fx.ca: expected 1 actual 0",
             "field tot.ca: expected 1 actual 0", "field sl[0].ph: expected Bound actual Ready",
             "field batch: expected 1 actual 0", "field draws: expected 1 actual 0",
             "field opened: expected 1 actual 0", "field ended: expected 1 actual 0",
             "field box.width: expected 4 actual 0", "field box.height: expected 4 actual 0",
             "field binding[0]: expected 1 actual 0"],
}


def audit_control_fields(output, name):
    lines = output.splitlines()
    fields = CONTROL_FIELDS[name]
    require(len(lines) == len(fields) + 5
            and bool(re.fullmatch(r".+ step 4 action draw kind STATE_MISMATCH", lines[0]))
            and bool(re.fullmatch(r"  trace: source=.+ state_index=4", lines[1]))
            and lines[2].startswith('  action: Action{op = "draw", ')
            and lines[2].endswith("}")
            and lines[3] == "  detail: implementation state differs from the model"
            and lines[4:-1] == ["  " + field for field in fields]
            and bool(re.fullmatch(r"  replay: .+", lines[-1])),
            f"{name} unexpected replay discrepancy")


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
            audit_control_fields(output, name)

            if name == "ticket":
                small = work / f"{exe.name}-ticket.min.json"
                run(log, [RAVEN, "quint", "shrink", dest, small, "--runner", exe])
                require(len(json.loads(small.read_bytes())["states"]) == 5, "wrong failing prefix")
                reduced = run(log, [exe, small], expected=1)
                audit_control_fields(reduced, name)

def audit_replay_output(output, trace_count, step_count, mode):
    lines = output.splitlines()
    require(lines == [f"Replayed {trace_count} traces (pixel-buffer-region) leaks=0 bad_frees=0",
                      f"COVERAGE traces={trace_count} steps={step_count}"],
            f"incomplete {mode} replay")


def replay(work, files, log):
    submit = next(p for p in files if p.name.startswith("submitTest"))
    for mode, flag in check_modes.select(("debug", "-debug"), ("speed", "-o:speed")):
        exe = work / ("replay-" + mode)
        run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/region/replay",
                  "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                  flag, f"-out:{exe}"])
        output = run(log, [exe, *files])
        audit_replay_output(output, len(files), sum(files.values()), mode)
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
    parser.add_argument("evidence")
    out = evidence_path(ROOT, parser.parse_args().evidence)
    require(out.is_dir(), "use a fresh directory under Raven home")
    base = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip()
    with tempfile.TemporaryDirectory(dir=base, prefix="run.") as scratch:
        os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS="1")
        print(json.dumps(check_traces(out)))
