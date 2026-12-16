"""Compare the independent integer oracle to production region decisions."""
from hashlib import sha256
from itertools import product
from random import Random
import re
import sys

from check_traces import ROOT, REGION, RAVEN, require, run

SEED = 69374795
U64 = (1 << 64) - 1
LO, HI = -(1 << 63), (1 << 63) - 1
READY = (1, 2, 1, 1, 1, 2, 0, 0, 0)
BASE = (4, 2, 0, 0, 4, 2, 0, 0, 4, 2, 0, 0, 0)
THEOREMS = {
    "Geometry": ("Region", "endpoint_check scissor_exact skip_exact narrow cell_index clip_invariant "
                 "center_ratio clipped_center_ratio bounded_center full_identity all_orientations"),
    "Region": ("RegionModel", "axes_clip_invariant axes_sample_bounds clipped_axes_start_bounds intersection_bounds "
               "intersection_input_bounds invalid_target invalid_orientation invalid_dimensions endpoint_overflow "
               "empty_intersection visible_plan visible_plan_containment"),
    "Draw": ("RegionDraw", "fault_ok gate_ok success rollback stale_first encoder_rollback"),
}


def keys():
    cases = set()
    for x, y, cx, cy, o, px, py in product(range(-1, 2), range(-1, 2), range(-1, 2),
                                          range(-1, 2), range(8), range(3), range(2)):
        cases.add((3, 2, x, y, 3, 2, cx, cy, 2, 2, o, px, py) + READY)
    for o, xy, rect in product(range(8), [(0, 0), (3, 1), (HI, LO)], [
            (LO, 0, HI, 1), (HI-1, 0, 1, 1), (HI, 0, 1, 1), (1-HI, 0, HI, HI),
            (0, 0, HI, HI), (0, 0, 1, 2), (0, 0, 4, 1), (-2, 0, 6, 2)]):
        cases.add((4, 2, *rect, 0, 0, 4, 2, o, *xy) + READY)
        cases.add((4, 2, 0, 0, 4, 2, *rect, o, *xy) + READY)
    cases.add((4, 2, 0, 0, 2, 2, 2, 0, 2, 2, 0, 2, 0) + READY)
    for index in range(13):
        values = (0, 1, 16384, 16385, U64) if index < 2 else (8, 255) if index == 10 else (LO, -1, 0, 1, HI)
        for value in values:
            cases.add(BASE[:index] + (value,) + BASE[index+1:] + READY)
    for phase, ticket, pre, fault, geom in product(range(4), [
            (1, 2, 0), (0, 2, 0), (1, 0, 0), (1, 1, 0), (1, 2, 1), (U64, U64, 2**32-1)],
            range(6), range(6), [BASE, BASE[:8] + (0,) + BASE[9:],
                                 (0, 0, HI, LO, -1, 0, HI, HI, 1, 2, 255, 0, 0)]):
        cases.add(geom + (1, 2, phase, int(phase != 0), *ticket, pre, fault))
    cases.add(BASE + (0, 0, 0, 0, 1, 0, 0, 5, 5))
    cases.add(BASE + (U64, U64, 1, 2, U64, U64, 0, 0, 0))
    rng = Random(SEED)
    for _ in range(1024):
        cases.add((16, 16, *(rng.randint(-8, 25) for _ in range(8)), rng.randrange(8),
                   rng.randrange(16), rng.randrange(16)) + READY)
    return {" ".join(map(str, row)) for row in cases}


def parse(text, inputs):
    require(text.endswith("\n"), "truncated row")
    result = {}
    for row in text[:-1].split("\n"):
        key, sep, values = row.partition(" | ")
        require(sep and key in inputs and key not in result, f"duplicate or unknown key {key}")
        fields = values.split(" ")
        require(len(fields) == 34, "wrong result width")
        for index, value in enumerate(fields):
            require(len(value) <= 20 and re.fullmatch(r"0|-?[1-9][0-9]*", value), "noncanonical integer")
            lo, hi = 0, U64
            if index in (6, 9):
                lo, hi = -2, 2
            elif index in (1, 17, 19):
                hi = 1
            elif index in (0, 16, 18):
                hi = 22
            elif index in (2, 3, 4, 5):
                hi = 16384
            elif index in (7, 8, 10, 11):
                hi = HI
            elif index in (20, 22):
                hi = 3 if index == 20 else 2
            require(lo <= int(value) <= hi, f"overflow in field {index}")
        result[key] = fields
    require(result.keys() == inputs, "missing inputs")
    return result


def compare(expected, actual):
    require(actual.keys() == expected.keys(), "key set changed")
    for key, fields in expected.items():
        require(len(fields) == len(actual[key]) == 34, "truncated result")
        for index, (a, b) in enumerate(zip(fields, actual[key])):
            require(a == b, f"{key} field {index} expected {a} actual {b}")


def proofs(work, log):
    lean = run(log, ["mise", "where", "github:leanprover/lean4"]).strip() + "/bin/lean"
    require("version 4.36.0," in run(log, [lean, "--version"]), "wrong Lean")
    names = []
    for stem, (ns, inventory) in THEOREMS.items():
        file = (REGION / (stem + ".lean")).relative_to(ROOT)
        require(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", file.read_text()), f"unsafe proof {file}")
        text = run(log, ["env", "RAVEN_TOOL_LEAN=" + lean, RAVEN, "lean", "prove", file])
        require(f"axiom audit ok: {file} " in text, "missing Raven audit")
        run(log, [lean, "-DwarningAsError=true", "-o", work / (stem+".olean"), file])
        names.extend("Gekko.PixelBuffer." + ns + "." + n for n in inventory.split())
    audit = work / "Audit.lean"
    audit.write_text("".join(f"import {stem}\n" for stem in THEOREMS) +
                     "".join(f"#print axioms {name}\n" for name in names))
    cmd = ["env", f"LEAN_PATH={work}", lean, "-DwarningAsError=true"]
    output = run(log, [*cmd, audit])
    for name in names:
        match = re.search(rf"'{re.escape(name)}' (?:does not depend on any axioms|depends on axioms: \[([^\]]*)\])", output)
        require(match and (not match[1] or set(match[1].split(", ")) <= {"propext", "Classical.choice", "Quot.sound"}),
                f"missing or unapproved dependencies for {name}")
    print(f"audited {len(names)} named theorems", file=log)
    return cmd


def vectors(work, log, lean):
    run(log, [sys.executable, "-B", REGION / "test_vectors.py"])
    inputs = keys()
    require(len(inputs) == 7942, "unexpected input count")
    table = work / "keys.txt"
    table.write_text("".join(k + "\n" for k in sorted(inputs)))
    digest = sha256(table.read_bytes()).hexdigest()
    print(f"seed={SEED} rows={len(inputs)} sha256={digest}", file=log)
    expected = None
    for name in ("oracle", "debug", "speed"):
        if name == "oracle":
            cmd = [*lean, "--run", REGION / "Oracle.lean", table]
        else:
            exe = work / ("vectors-" + name)
            run(log, ["mise", "exec", "--", "odin", "build", REGION / "vectors", "-vet", "-strict-style",
                      "-warnings-as-errors", "-debug" if name == "debug" else "-o:speed", f"-out:{exe}"])
            cmd = [exe, table]
        text = run(log, cmd)
        require(sha256(table.read_bytes()).hexdigest() == digest, "input table changed")
        (work / (name + ".txt")).write_text(text)
        actual = parse(text, inputs)
        if expected is None:
            expected = actual
        else:
            compare(expected, actual)
            run(log, [sys.executable, "-B", REGION / "test_vectors.py", exe])
        print(name, len(actual), sha256(text.encode()).hexdigest(), file=log, flush=True)


def check_vectors(evidence):
    work = evidence / "vectors"
    work.mkdir()
    with (work / "lean.log").open("x") as log:
        lean = proofs(work, log)
    with (work / "vectors.log").open("x") as log:
        vectors(work, log, lean)
    return {"lean": "vectors/lean.log", "vectors": "vectors/vectors.log"}
