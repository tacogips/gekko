"""Verify the complete fixed lifetime grid with the pinned Lean and Odin tools."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.append(str(ROOT / "scripts"))
import fault_controls
import odin_build
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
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


def audit_lean_end(result, source, mutant):
    """A syntax error or a different failed proof is never a successful control."""
    if result.returncode != int(mutant) or result.stderr:
        raise ValueError("unexpected Lean exit or stderr")
    if not mutant:
        if result.stdout:
            raise ValueError("unclean Lean baseline")
        return
    errors = [json.loads(line) for line in result.stdout.splitlines()]
    if len(errors) != 2:
        raise ValueError("expected two Lean end-obligation failures")
    lines = source.decode().splitlines()
    for error, name, goals in zip(errors, ("no_double_end", "balanced"), (1, 2)):
        start, = [n for n, line in enumerate(lines, 1) if line.startswith("theorem " + name + " ")]
        end = next(n for n in range(start, len(lines)) if not lines[n].strip())
        if not isinstance(error, dict):
            raise ValueError("invalid Lean diagnostic")
        pos, stop = error.get("pos"), error.get("endPos")
        data = error.get("data")
        if (error.get("fileName") != MODEL.name or error.get("severity") != "error"
                or error.get("kind") != "Tactic.unsolvedGoals" or error.get("isSilent") is not False
                or not isinstance(pos, dict) or not isinstance(stop, dict)
                or type(pos.get("line")) is not int or type(stop.get("line")) is not int
                or not start < pos["line"] <= stop["line"] <= end
                or not isinstance(data, str) or not data.startswith("unsolved goals\n")
                or [line for line in data.splitlines() if line.startswith("⊢")] != ["⊢ False"] * goals):
            raise ValueError("unexpected Lean failure for " + name)


LEAN_END = "({ s with owed := false }, true)"
ODIN_END = "s.end_owed = false\n\treturn true"


def lean_end_control(out, lean):
    original = MODEL.read_bytes()
    anchor = LEAN_END.encode()
    transition = original.partition(b"def takeEnd ")[2].partition(b"def finish ")[0]
    if original.count(anchor) != 1 or anchor not in transition:
        raise ValueError("missing or ambiguous takeEnd edit")
    copy = out / "end-control"
    copy.mkdir()
    path = copy / MODEL.name
    path.write_bytes(original)
    command = [str(lean), "--json", "-DwarningAsError=true", path.name]
    for stage in ("clean", "mutant", "restored"):
        changed = stage == "mutant"
        expected = original.replace(anchor, b"({ s with owed := true }, true)") if changed else original
        path.write_bytes(expected)
        try:
            result = subprocess.run(command, cwd=copy, capture_output=True, timeout=240)
            (copy / (stage + ".stdout")).write_bytes(result.stdout)
            (copy / (stage + ".stderr")).write_bytes(result.stderr)
            (copy / (stage + ".json")).write_text(json.dumps(dict(
                command=command, exit=result.returncode, sha256=hashlib.sha256(expected).hexdigest())))
            if path.read_bytes() != expected or MODEL.read_bytes() != original:
                raise ValueError("Lean end control source drift")
            audit_lean_end(result, original, changed)
        finally:
            if changed:
                path.write_bytes(original)
    print("Lean takeEnd: no_double_end and balanced rejected, restored proof passed", flush=True)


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


CLIP_CASES = {
    "parent-window": ("pass.odin", b"left := max(i64(plan.x), parent.left)",
                      b"left := i64(plan.x)", b"parent-window rect=1,2,6,4\n"),
    "source-origin": ("pass.odin", b"plan_region(tw, th, destination, {left, top,",
                      b"plan_region(tw, th, {left, top, destination.width, destination.height}, {left, top,",
                      b"source-origin u=1,0,12 v=2,0,9\n"),
    "visible-retry": ("decisions.odin", b"path = sl.path, fx = {cmd_acq = 1}",
                      b"path = sl.path, fx = {cmd_acq = 0}",
                      b"visible-retry issued=false retains=0 releases=1\n"),
}


def audit_clip_result(result, failure=None):
    expected = (1, b"", failure) if failure else (
        0, b"scoped parent-window source-origin visible-retry balanced\n", b"")
    if (result.returncode, result.stdout, result.stderr) != expected:
        raise ValueError("unexpected scoped clip control result")


def clip_controls(out):
    probe = out / "pass/lifetime/clip_control"
    shutil.copytree(HERE / "clip_control", probe)
    for case, (name, anchor, replacement, failure) in CLIP_CASES.items():
        target = out / "decisions" / name
        original = (HERE.parents[1] / "decisions" / name).read_bytes()
        if original.count(anchor) != 1:
            raise ValueError("missing or ambiguous guard: " + case)
        for stage in ("clean", "mutant", "restored"):
            exe = out / (case + "-" + stage)
            mutant = stage == "mutant"
            source = original.replace(anchor, replacement) if mutant else original
            if mutant:
                target.write_bytes(source)
            try:
                if target.read_bytes() != source:
                    raise ValueError("scoped clip source drift")
                commands = [["odin", "build", str(probe), "-vet", "-strict-style",
                             "-warnings-as-errors", "-out:" + str(exe)], [str(exe)]]
                for idx, command in enumerate(commands):
                    result = subprocess.run(command, cwd=ROOT, timeout=240, capture_output=True)
                    record = dict(command=command, exit=result.returncode,
                                  sha256=hashlib.sha256(source).hexdigest(),
                                  stdout=result.stdout.decode(), stderr=result.stderr.decode())
                    (out / f"{exe.name}-{idx}.json").write_text(json.dumps(record))
                    if idx == 0:
                        if result.returncode or result.stdout or result.stderr:
                            raise ValueError("unclean clip build " + exe.name)
                    else:
                        audit_clip_result(result, failure if mutant else None)
            finally:
                if mutant:
                    target.write_bytes(original)
        print(case + " exact mismatch and restored baseline verified", flush=True)


def verify(out, mutations_only=False):
    def run(*args, env=None):
        return subprocess.run(odin_build.shared(args, ROOT), check=True, cwd=ROOT, env=env, timeout=1800,
                              stdout=subprocess.PIPE).stdout

    lean = Path(run("mise", "where", "github:leanprover/lean4").decode().strip()) / "bin/lean"
    env = dict(os.environ, RAVEN_TOOL_LEAN=str(lean))
    print(f"proofs of {MODEL.relative_to(ROOT)}: verify:formal", flush=True)
    print(run("bin/raven", "lean", "audit-file", "defs",
              MODEL.relative_to(ROOT), env=env).decode().strip())
    run(lean, "-DwarningAsError=true", "-o", out / "PassLifetime.olean", MODEL.relative_to(ROOT))
    data = run(lean, "-DwarningAsError=true", "--run", HERE / "Oracle.lean",
               env=dict(env, LEAN_PATH=str(out)))
    (out / "lean.txt").write_bytes(data)
    expected = table(data)

    def evaluate(source, flag, label):
        exe = out / label
        run("odin", "build", source, "-vet", "-strict-style", "-warnings-as-errors",
            flag, "-out:" + str(exe))
        body = run(exe)
        (out / (label + ".txt")).write_bytes(body)
        return table(body)

    if not mutations_only:
        for label, flag in check_modes.select(("debug", "-debug"), ("speed", "-o:speed")):
            rows = evaluate(HERE, flag, label)
            if rows != expected:
                key = next(k for k in expected if rows[k] != expected[k])
                raise ValueError(f"{label} {key} got {rows[key]} expected {expected[key]}")
            print(label, len(rows), "lifetime vectors matched")

    anchors = [fault_controls.Anchor("production end", "pixel_buffer/decisions/pass_capability.odin", ODIN_END)]
    if mutations_only:
        anchors.append(fault_controls.Anchor("Lean takeEnd", MODEL.relative_to(ROOT), LEAN_END))
        anchors += [fault_controls.Anchor(case, "pixel_buffer/decisions/" + name, anchor.decode())
                    for case, (name, anchor, _, _) in CLIP_CASES.items()]
    fault_controls.gate("verify:pass-lifetime", len(expected), anchors,
                        lambda: end_controls(out, lean, mutations_only, evaluate, expected, data), root=ROOT)


def end_controls(out, lean, mutations_only, evaluate, expected, data):
    if mutations_only:
        lean_end_control(out, lean)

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
    anchor = ODIN_END.encode()
    if original.count(anchor) != 1:
        raise ValueError("end obligation mutation anchor missing or ambiguous")
    for stage in ("clean", "mutant", "restored"):
        path.write_bytes(original.replace(anchor, b"s.end_owed = true\n\treturn true")
                         if stage == "mutant" else original)
        rows = evaluate(probe, "-debug", stage)
        diffs = {k for k in expected if expected[k] != rows[k]}
        if stage == "mutant":
            if diffs != {("take", 5, p, 1) for p in range(23)}:
                raise ValueError("unexpected end mutation domain")
            for k in diffs:
                if rows[k] != (*expected[k][:4], 1, 0, 1) or expected[k][4:] != (0, 0, 1):
                    raise ValueError(f"wrong end mutation field at {k}")
        elif diffs or path.read_bytes() != original:
            raise ValueError(f"invalid {stage} baseline")
    if mutations_only:
        clip_controls(out)
    print("23 retained end obligations detected and restored", hashlib.sha256(data).hexdigest())


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--mutations-only"]):
        raise SystemExit("usage: verify.py [--mutations-only]")
    scratch, directory = isolated_work("lifetime.")
    print(directory, flush=True)
    try:
        verify(directory, mutations_only=bool(sys.argv[1:]))
    finally:
        scratch.cleanup()
