"""Verify the complete fixed lifetime grid with the pinned Lean and Odin tools."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
MODEL = HERE.parent / "PassLifetime.lean"
MAX = 2**64 - 1
FAMILIES = {
    "reserve": (0, MAX - 1, MAX),
    "admit": range(64),
    "enter": tuple(10*m+k for m in range(64) for k in (3, 4, 5)),
    "paint": range(8),
    "observe": range(8),
    "open": tuple(100*b+r for b in (0, 1) for r in range(23)),
    "take": (0, 1),
    "finish": (0, 1),
    "return": (0, 1, 22, 23, 255),
    "leave": tuple(10*r+m for r in (0, 1, 22, 23, 255) for m in range(4)),
}


def table(data):
    rows = {}
    for line in data.decode("ascii").splitlines(keepends=True):
        tag, *values = line.split()
        nums = tuple(map(int, values))
        if len(nums) != 10 or line != tag + " " + " ".join(map(str, nums)) + "\n":
            raise ValueError("malformed record " + repr(line))
        phase, prior, arg, after, last, active, first, owed, status, event = nums
        key = tag, phase, prior, arg
        if key in rows or tag not in FAMILIES or arg not in FAMILIES[tag]:
            raise ValueError(f"duplicate or unknown key {key}")
        if (min(nums) < 0 or max(phase, after) > 5 or max(prior, first, status) > 22 or
                max(last, active) > MAX or max(owed, event) > 1):
            raise ValueError(f"field out of range {key}")
        rows[key] = nums[3:]
    required = {(tag, phase, prior, arg) for tag, args in FAMILIES.items()
                for phase in range(6) for prior in range(23) for arg in args}
    if len(required) != 48300 or rows.keys() != required:
        raise ValueError(f"wrong lifetime grid ({len(rows)} rows)")
    return rows


def verify(out, mutations_only=False):
    def run(*args, env=None):
        return subprocess.run(args, check=True, cwd=ROOT, env=env, timeout=240,
                              stdout=subprocess.PIPE).stdout

    lean = Path(run("mise", "where", "github:leanprover/lean4").decode().strip()) / "bin/lean"
    env = dict(os.environ, RAVEN_TOOL_LEAN=str(lean))
    audit = run(".raven/raven", "lean", "prove", MODEL.relative_to(ROOT), env=env)
    if b"axiom audit ok:" not in audit:
        raise ValueError("missing Raven theorem audit")
    print(audit.decode().strip())
    print(run("python", "-B", "vendor/raven/lean-odin/audit_axioms.py", "defs",
              MODEL.relative_to(ROOT), env=env).decode().strip())
    run(lean, "-DwarningAsError=true", "-o", out / "PassLifetime.olean", MODEL.relative_to(ROOT))
    data = run(lean, "-DwarningAsError=true", "--run", HERE / "Oracle.lean",
               env=dict(env, LEAN_PATH=str(out)))
    (out / "lean.txt").write_bytes(data)
    expected = table(data)

    def evaluate(source, mode, label):
        exe = out / label
        run("odin", "build", source, "-vet", "-strict-style", "-warnings-as-errors",
            "-o:" + mode, "-out:" + str(exe))
        body = run(exe)
        (out / (label + ".txt")).write_bytes(body)
        return table(body)

    if not mutations_only:
        for mode in ("none", "speed"):
            rows = evaluate(HERE, mode, mode)
            if rows != expected:
                key = next(k for k in expected if rows[k] != expected[k])
                raise ValueError(f"{mode} {key} got {rows[key]} expected {expected[key]}")
            print(mode, len(rows), "lifetime vectors matched")

    # Independent production mutation. A build failure, omitted row or a
    # difference in any unrelated action is a failed control.
    probe = out / "pass/lifetime"
    probe.mkdir(parents=True)
    shutil.copyfile(HERE / "main.odin", probe / "main.odin")
    folder = out / "decisions"
    folder.mkdir()
    for src in (HERE.parents[1] / "decisions").glob("*.odin"):
        if not src.name.endswith("_test.odin"):
            shutil.copyfile(src, folder / src.name)
    path = folder / "pass_capability.odin"
    original = path.read_bytes()
    anchor = b"s.end_owed = false\n\treturn true"
    if original.count(anchor) != 1:
        raise ValueError("end obligation mutation anchor missing or ambiguous")
    for stage in ("clean", "mutant", "restored"):
        path.write_bytes(original.replace(anchor, b"s.end_owed = true\n\treturn true")
                         if stage == "mutant" else original)
        rows = evaluate(probe, "none", stage)
        diffs = {k for k in expected if expected[k] != rows[k]}
        if stage == "mutant":
            if diffs != {("take", 5, p, 1) for p in range(23)}:
                raise ValueError("unexpected end mutation domain")
            for k in diffs:
                if rows[k] != (*expected[k][:4], 1, 0, 1) or expected[k][4:] != (0, 0, 1):
                    raise ValueError(f"wrong end mutation field at {k}")
        elif diffs or path.read_bytes() != original:
            raise ValueError(f"invalid {stage} baseline")
    print("23 retained end obligations detected and restored", hashlib.sha256(data).hexdigest())


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--mutations-only"]):
        raise SystemExit("usage: verify.py [--mutations-only]")
    directory = Path(tempfile.mkdtemp(prefix="lifetime.", dir=ROOT / ".raven"))
    print(directory, flush=True)
    verify(directory, mutations_only=bool(sys.argv[1:]))
