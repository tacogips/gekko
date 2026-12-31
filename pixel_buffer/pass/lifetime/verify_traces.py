"""Differential scope replay. Pool, geometry and native checks are separate."""
from collections import Counter
import json
import os
import shutil
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.append(str(ROOT / "scripts"))
import fault_controls
import check_modes  # noqa: E402

def isolated_work(prefix):
    """Private TMPDIR run dir via scripts/odin_paths.py; work under GEKKO_PASS_EVIDENCE when set."""
    import subprocess as _sp
    base = _sp.check_output([sys.executable, '-B', 'scripts/odin_paths.py'], cwd=ROOT, text=True).strip()
    evidence = os.environ.get('GEKKO_PASS_EVIDENCE')
    parent = Path(evidence) if evidence and Path(evidence).is_dir() else raven_output.home()
    try:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=base)
    except OSError:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=parent)
    os.environ.update(TMPDIR=scratch.name, TMP=scratch.name, TEMP=scratch.name)
    return scratch, Path(tempfile.mkdtemp(prefix=prefix, dir=parent))

sys.path.insert(0, str(ROOT / "pixel_buffer/region"))
from check_traces import RAVEN, audit_quint_output, require, run

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

SPEC = Path(__file__).with_name("scope.qnt").resolve()
DIRECTED = {"failureTest": 10, "borrowTest": 22, "rendererDamageTest": 15,
            "cellDamageTest": 10}


def require_distinct(states, seen, path):
    key = json.dumps(states, sort_keys=True, separators=(",", ":"))
    require(key not in seen, f"duplicate random trace {path}")
    seen.add(key)


def generate(work, log):
    print(f"proofs of {SPEC.relative_to(ROOT)}: verify:formal", flush=True)
    directed = work / "directed"
    directed.mkdir()
    match = "^(" + "|".join(DIRECTED) + ")$"
    out = run(log, ["quint", "test", SPEC, "--backend", "rust", "--seed", 41,
                    "--match", match, "--max-samples", 1,
                    "--out-itf", "{test}.itf.json"], cwd=directed)
    audit_quint_output(out, DIRECTED)
    traces = {p.name.removesuffix(".itf.json"): p for p in directed.glob("*.itf.json")}
    require(traces.keys() == DIRECTED.keys(), f"unexpected directed traces: {sorted(traces)}")
    files = []
    for name, steps in DIRECTED.items():
        path = traces[name]
        require(len(load(path)) == steps+1, f"bad length {name}")
        files.append(path)
    for seed in (41, 73):
        folder = work / str(seed)
        folder.mkdir()
        out = run(log, ["quint", "run", SPEC, "--backend", "rust", "--init", "init",
                        "--step", "step", "--invariant", "safe", "--seed", seed,
                        "--max-samples", 100, "--n-traces", 100, "--max-steps", 50,
                        "--out-itf", "random.{}.itf.json"], cwd=folder)
        audit_quint_output(out)
        paths = sorted(folder.glob("*.itf.json"))
        require(len(paths) == 100, f"incomplete seed {seed}")
        counts = Counter()
        sequences = set()
        for path in paths:
            states = load(path)
            require(len(states) == 51, f"short trace {path}")
            require_distinct(states, sequences, path)
            for row in states[1:]:
                action = row["act"]
                op = action["op"]
                st = int(row["status"]["#bigint"])
                counts[(op, st)] += 1
                if row["consumed"]:
                    counts["consumed"] += 1
                if op == "reserve" and st == 0 and row["cur"]["serial"]["#bigint"] != "1":
                    counts["reuse"] += 1
        for witness in [("paint",0), ("draw",0), ("reserve",3), ("open",20),
                        ("finish",3), ("draw",16), ("paint",1), "consumed", "reuse"]:
            require(counts[witness] > 0, f"missing {witness} seed {seed}")
        print(seed, counts, file=log, flush=True)
        files.extend(paths)
    return files


def load(path):
    def unique_object(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, f"duplicate JSON key {key} in {path}")
            result[key] = value
        return result

    def reject_constant(value):
        raise ValueError(f"invalid JSON constant {value} in {path}")

    obj = json.loads(path.read_bytes(), object_pairs_hook=unique_object,
                     parse_constant=reject_constant)
    require(obj["#meta"]["status"] == "ok", str(path))
    return obj["states"]


def audit_replay_output(output, traces, steps, mode):
    require(output.splitlines() == [
        f"Replayed {traces} traces (pass-lifetime) leaks=0 bad_frees=0",
        f"COVERAGE traces={traces} steps={steps}",
    ], f"incomplete {mode} replay")


def audit_stale_failure(output, exe, trace):
    require(output.splitlines() == [
        f"{trace} step 12 action draw kind STATE_MISMATCH",
        f"  trace: source={SPEC} state_index=12",
        '  action: Action{op = "draw", who = 3, raw = 0}',
        "  detail: implementation state differs from the model",
        "  field status: expected 16 actual 0",
        "  field cur.ph: expected 2 actual 4",
        f"  replay: {exe} {trace}",
    ], "unexpected stale serial replay failure")


STALE_GUARD = "if !v.id_matches {return .Stale}"


def stale_control(work, log, trace):
    """Remove the serial check in a disposable production copy only."""
    require(trace.name.startswith("borrowTest."), "expected borrowTest")
    states = load(trace)
    require(len(states) == DIRECTED["borrowTest"] + 1 and
            states[12]["prev"]["serial"]["#bigint"] == "2" and
            states[12]["status"]["#bigint"] == "16", "missing reuse witness")
    inputs = trace.read_bytes()
    tree = work / "serial-control"
    replay_dir = Path("pixel_buffer/pass/lifetime/replay")
    for folder in (replay_dir, Path("pixel_buffer/decisions"), Path("vendor/raven/quint-odin")):
        shutil.copytree(ROOT / folder, tree / folder)
    target = tree / "pixel_buffer/decisions/pass_capability.odin"
    original = target.read_bytes()
    anchor = STALE_GUARD.encode()
    require(original.count(anchor) == 1, "ambiguous serial guard")
    for stage in ("clean", "mutant", "restored"):
        mutant = stage == "mutant"
        source = original.replace(anchor, b"if !v.id_matches {return .Ok}") if mutant else original
        exe = tree / stage
        if mutant:
            target.write_bytes(source)
        try:
            require(target.read_bytes() == source, "serial guard copy changed")
            build = run(log, ["odin", "build", tree / replay_dir, "-vet", "-strict-style",
                              "-warnings-as-errors", "-debug", f"-out:{exe}"])
            require(not build, "unexpected serial control build diagnostics")
            output = run(log, [exe, trace], expected=int(mutant))
            if mutant:
                audit_stale_failure(output, exe, trace)
            else:
                audit_replay_output(output, 1, DIRECTED["borrowTest"], stage)
            require(trace.read_bytes() == inputs and target.read_bytes() == source,
                    "serial control input drift")
        finally:
            if mutant:
                target.write_bytes(original)
    print("borrowTest step 12 stale serial rejected and restored", flush=True)


def replay(work, log, files):
    for mode, flag in check_modes.select(("debug", "-debug"), ("speed", "-o:speed")):
        exe = work / mode
        run(log, ["odin", "build", "pixel_buffer/pass/lifetime/replay", "-vet",
                  "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                  flag, f"-out:{exe}"])
        result = run(log, [exe, *files])
        audit_replay_output(result, len(files), 10000+sum(DIRECTED.values()), mode)
        for name, diagnostic in (("extra", "Unexpected_Field: act/extra"),
                                 ("empty", "kind BAD_TRACE"),
                                 ("init-only", "scope: no transitions")):
            trace = json.loads(files[0].read_bytes())
            if name == "extra":
                trace["states"][8]["act"]["extra"] = True
            else:
                trace["states"] = trace["states"][:int(name == "init-only")]
            bad = work / (name+".invalid.json")
            bad.write_text(json.dumps(trace))
            require(diagnostic in run(log, [exe, bad], expected=1), name)
        for field in ("ended", "consumed", "previous"):
            trace = json.loads(files[0].read_bytes())
            row = trace["states"][8]
            if field == "ended":
                row["cur"]["ended"] = {"#bigint":"0"}
            elif field == "consumed":
                row["consumed"] = False
            else:
                row["prev"]["active"] = {"#bigint":"1"}
            bad = work / (field+".invalid.json")
            bad.write_text(json.dumps(trace))
            failure = run(log, [exe, bad], expected=1)
            key = "prev.active" if field == "previous" else "cur.ended" if field == "ended" else field
            require("step 8 action end kind STATE_MISMATCH" in failure and
                    f"field {key}:" in failure, f"wrong control failure {field}")
        audit_replay_output(run(log, [exe, *files]), len(files), 10000+sum(DIRECTED.values()), mode)


if __name__ == "__main__":
    scratch, work = isolated_work("scope.")
    print(work, flush=True)
    try:
        with (work / "check.log").open("w") as log:
            files = generate(work, log)
            replay(work, log, files)
            fault_controls.gate("verify:pass-lifetime", len(files), [
                fault_controls.Anchor("stale serial", "pixel_buffer/decisions/pass_capability.odin", STALE_GUARD)
            ], lambda: stale_control(work, log, next(p for p in files if p.name.startswith("borrowTest."))), root=ROOT)
    finally:
        scratch.cleanup()
    modes = dict(check_modes.select(("debug", "-debug"), ("speed", "-o:speed")))
    print(f"scope replay passed in {' and '.join(modes)}")
