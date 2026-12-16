"""Differential scope replay. Pool, geometry and native checks are separate."""
from collections import Counter
import json
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "pixel_buffer/region"))
from check_traces import RAVEN, audit_quint_output, require, run

SPEC = Path(__file__).with_name("scope.qnt").resolve()
DIRECTED = {"failureTest": 10, "borrowTest": 22, "rendererDamageTest": 15,
            "cellDamageTest": 10}


def require_distinct(states, seen, path):
    key = json.dumps(states, sort_keys=True, separators=(",", ":"))
    require(key not in seen, f"duplicate random trace {path}")
    seen.add(key)


def generate(work, log):
    run(log, [RAVEN, "quint", "check", SPEC])
    files = []
    for name, steps in DIRECTED.items():
        out = run(log, ["quint", "test", SPEC, "--backend", "rust", "--seed", 41,
                        "--match", f"^{name}$", "--max-samples", 1,
                        "--out-itf", name+".{}.itf.json"], cwd=work)
        audit_quint_output(out, name)
        path, = work.glob(name+"*.itf.json")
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


def replay(work, log, files):
    for mode in ("debug", "speed"):
        exe = work / mode
        run(log, ["odin", "build", "pixel_buffer/pass/lifetime/replay", "-vet",
                  "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                  "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"])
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
    work = Path(tempfile.mkdtemp(prefix="scope.", dir=ROOT / ".raven"))
    print(work, flush=True)
    with (work / "check.log").open("w") as log:
        replay(work, log, generate(work, log))
    print("scope replay passed in debug and speed")
