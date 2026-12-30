"""Fixture controls: Lean differential vectors against the production
policy procedures, plus three isolated single-site mutations.

Usage: python -B window/fixture/controls.py EVIDENCE_DIR
EVIDENCE_DIR must be one existing empty directory. All mutation work
happens on a staged copy of window/fixture under the evidence
directory (vendor/ symlinked read-only); the original inputs are
hashed before and after and must be unchanged. Each mutation must
compile, run to completion, and produce exactly the pinned set of
mismatched differential keys computed from the Lean oracle rows under
the mutated predicate - no compile failure, crash, timeout or
unrelated difference. Prints FIXTURE_CONTROLS_OK once on stdout only
when every check passed.
"""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import fault_controls
PKG = "window/fixture"
POLICY_REL = "window/fixture/policy/policy.odin"

if len(sys.argv) != 2:
    print("usage: controls.py EVIDENCE_DIR", file=sys.stderr)
    raise SystemExit(2)
EVIDENCE = Path(sys.argv[1]).resolve()
if not EVIDENCE.is_dir() or any(EVIDENCE.iterdir()):
    print(f"controls: evidence directory must exist and be empty: {EVIDENCE}", file=sys.stderr)
    raise SystemExit(1)
(EVIDENCE / "tmp").mkdir()
LOG = (EVIDENCE / "controls.log").open("w")


def note(msg):
    print(msg, file=LOG, flush=True)
    print(msg, file=sys.stderr, flush=True)


def fail(msg):
    note("FAIL " + msg)
    LOG.close()
    raise SystemExit(1)


_TOOLS = {}


def pinned_tool(name):
    # Resolve with the checkout's mise config, even when a control runs
    # in an isolated copy outside the checkout or PATH has an elan shim
    # with no default toolchain (the bare `lean` failure this fixes).
    # Commands then run by absolute path directly, never through a
    # nested `mise exec` in the staged tree (which has no config of
    # its own and would need mise config-trust handling there).
    if name not in _TOOLS:
        try:
            executable = subprocess.check_output(
                ["mise", "which", name], cwd=ROOT, text=True, timeout=30).strip()
        except (OSError, subprocess.SubprocessError) as exc:
            fail(f"cannot resolve pinned {name} via mise: {exc}")
        if not Path(executable).is_absolute() or not os.access(executable, os.X_OK):
            fail(f"missing pinned {name} executable: {executable!r}")
        _TOOLS[name] = executable
    return _TOOLS[name]


def hash_inputs():
    out = {}
    base = ROOT / PKG
    for path in sorted(base.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts:
            out[str(path.relative_to(ROOT))] = hashlib.sha256(path.read_bytes()).hexdigest()
    return out


def run(name, command, timeout=600, cwd=None):
    env = {**os.environ, "MISE_JOBS": "1", "MTL_DEBUG_LAYER": "1",
           "TMPDIR": str(EVIDENCE / "tmp"), "TMP": str(EVIDENCE / "tmp"),
           "TEMP": str(EVIDENCE / "tmp")}
    note("$ " + " ".join(command))
    try:
        r = subprocess.run(command, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           env=env, timeout=timeout, cwd=cwd or ROOT)
        out, rc = r.stdout or "", r.returncode
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        rc = -1
        note(f"TIMEOUT {name}")
    (EVIDENCE / f"{name}.log").write_text(out)
    note(f"{name}: exit {rc}")
    return rc, out


# ---- Lean oracle predicates ---------------------------------------------------

def axis(n, p, k, mut):
    if mut == "pixel-equality":
        return 0 < n <= 8192 and p == n * k + 1
    return 0 < n <= 8192 and p == n * k


def verdicts(row, mut=None):
    (_, _, w, h, px, py, base_rev, rev, changed, floor_seq, seq,
     presented, coherent, frame_eq) = (int(x) for x in row[:14])
    t, b = int(row[0]), int(row[1])
    if mut == "sequence-freshness":
        fresh = base_rev > 0 and base_rev <= rev and (not changed or base_rev < rev) and floor_seq <= seq
    else:
        fresh = base_rev > 0 and base_rev <= rev and (not changed or base_rev < rev) and floor_seq < seq
    ready = (t in (1, 2) and b == t and axis(w, px, t, mut) and axis(h, py, t, mut)
             and fresh and bool(presented) and bool(coherent))
    restored = (ready and (True if mut == "frame-equality" else bool(frame_eq))
                and t == 2 and w == 320 and h == 180)
    return (int(fresh), int(ready), int(restored))


def parse_rows(text, what):
    rows = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 17:
            fail(f"{what}: want 17 columns, got {len(parts)}: {line!r}")
        try:
            rows.append(tuple(int(p) for p in parts))
        except ValueError:
            fail(f"{what}: non-integer row: {line!r}")
    return rows


def compare_vectors(label, odin_text, lean_rows, mut=None):
    odin_rows = parse_rows(odin_text, label)
    lean_by_key = {}
    for r in lean_rows:
        k = r[:14]
        if k in lean_by_key:
            fail(f"{label}: duplicate Lean key {k}")
        lean_by_key[k] = r[14:]
    if len(lean_by_key) != 42:
        fail(f"{label}: want 42 unique Lean keys, got {len(lean_by_key)}")
    odin_by_key = {}
    for r in odin_rows:
        k = r[:14]
        if k in odin_by_key:
            fail(f"{label}: duplicate Odin key {k}")
        odin_by_key[k] = r[14:]
    if set(odin_by_key) != set(lean_by_key):
        fail(f"{label}: Odin keys differ from Lean keys (missing "
             f"{sorted(set(lean_by_key) - set(odin_by_key))}, extra "
             f"{sorted(set(odin_by_key) - set(lean_by_key))})")
    expected = {}
    mismatches = set()
    for r in lean_rows:
        k = r[:14]
        want = verdicts(r, mut)
        expected[k] = want
        if odin_by_key[k] != r[14:]:
            mismatches.add(k)
    if mut is None:
        if mismatches:
            fail(f"{label}: clean Odin verdicts differ from Lean at {sorted(mismatches)}")
        note(f"{label}: clean differential pass over 42 keys")
        return mismatches
    # Mutated run: every row must equal the mutated predicate, and the
    # mismatch set against the clean Lean verdicts must be exactly the
    # pinned set computed from the oracle.
    for k, want in expected.items():
        if odin_by_key[k] != want:
            fail(f"{label}: row {k} verdicts {odin_by_key[k]} != mutated predicate {want}")
    pinned = {r[:14] for r in lean_rows if verdicts(r, mut) != r[14:]}
    if mismatches != pinned:
        fail(f"{label}: mismatch set {sorted(mismatches)} != pinned {sorted(pinned)}")
    if not pinned:
        fail(f"{label}: mutation produced no mismatches (surviving mutant)")
    return mismatches


MUTATIONS = [
    ("pixel-equality", "pixels == n * scale", "pixels == n * scale + 1"),
    ("frame-equality", "ready(s) && frame_eq &&", "ready(s) &&"),
    ("sequence-freshness", "s.floor_seq < s.seq", "s.floor_seq <= s.seq"),
]


def build_and_run_vectors(tree, label):
    rc, _ = run(f"vectors-build-{label}", [pinned_tool("odin"), "build", "window/fixture/vectors",
                                           "-vet", "-o:none", f"-out:../vectors-{label}"], cwd=tree)
    if rc != 0:
        fail(f"vectors build {label} failed (exit {rc})")
    rc, out = run(f"vectors-run-{label}", [f"../vectors-{label}", "../inputs.txt"], cwd=tree)
    if rc != 0:
        fail(f"vectors run {label} failed (exit {rc}): not an intended rejection")
    return out


def mutation_checks(tree, policy_path, pristine, pristine_hash, lean_rows):
    pinned_sets = {}
    for name, old, new in MUTATIONS:
        text = policy_path.read_text()
        if text.count(old) != 1:
            fail(f"mutation {name}: snippet occurs {text.count(old)} times (want 1)")
        policy_path.write_text(text.replace(old, new))
        out = build_and_run_vectors(tree, name)
        mismatches = compare_vectors(f"mutant-{name}", out, lean_rows, mut=name)
        pinned_sets[name] = mismatches
        note(f"mutant {name}: intended rejection mismatches={len(mismatches)} (build/run exit 0)")
        # The same single-site mutation must also break production
        # transition behavior: replay --directed (which drives
        # policy.transition/observe) must reject, proving the mutated
        # predicates are wired into the transition, not dead code.
        # A build failure, crash, usage error (exit 2), memory-leak
        # report (exit 3) or timeout is not an intended rejection:
        # only the replay checker's own exit 1 counts.
        rc, _ = run(f"replay-mutant-{name}-build",
                    [pinned_tool("odin"), "build", "window/fixture/replay",
                     "-vet", "-o:none", f"-out:../replay-mutant-{name}"], cwd=tree)
        if rc != 0:
            fail(f"replay mutant build {name} failed (exit {rc})")
        rc, _ = run(f"replay-mutant-{name}",
                    [f"../replay-mutant-{name}", "--directed"], cwd=tree)
        if rc == 0:
            fail(f"replay --directed survived mutant {name} (predicate not wired into transition)")
        if rc != 1:
            fail(f"replay --directed mutant {name} did not reject with exit 1 (exit {rc}: crash, usage or other failure is not an intended rejection)")
        note(f"mutant {name}: replay --directed intended rejection exit {rc}")
        for k in sorted(mismatches):
            note(f"mutant {name} key {' '.join(str(x) for x in k)}")
        policy_path.write_bytes(pristine)
        if hashlib.sha256(policy_path.read_bytes()).hexdigest() != pristine_hash:
            fail(f"mutation {name}: staged policy not restored byte-for-byte")
    names = list(pinned_sets)
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            if pinned_sets[names[i]] == pinned_sets[names[j]]:
                fail(f"mutations {names[i]} and {names[j]} have identical mismatch sets")

    out = build_and_run_vectors(tree, "restored")
    compare_vectors("restored", out, lean_rows)
    note("restored: staged policy passes clean differential again")


def main():
    before = hash_inputs()
    note(f"inputs hashed: {len(before)} files")

    # Stage an isolated copy mirroring the repository layout.
    tree = EVIDENCE / "tree"
    tree.mkdir()
    shutil.copytree(ROOT / PKG, tree / PKG,
                    ignore=shutil.ignore_patterns("__pycache__", "*.o", "*.log"))
    (tree / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    lean = pinned_tool("lean")
    note(f"pinned lean: {lean}")
    rc, lean_out = run("lean-vectors", [lean, "--run", "window/fixture/proofs/Fixture.lean"], cwd=tree)
    if rc != 0:
        fail("lean --run failed")
    lean_rows = parse_rows(lean_out, "lean")
    if len(lean_rows) != 42:
        fail(f"want 42 Lean rows, got {len(lean_rows)}")
    if len({r[:14] for r in lean_rows}) != 42:
        fail("Lean rows are not 42 unique inputs")
    for col in (14, 15, 16):
        vals = {r[col] for r in lean_rows}
        if vals != {0, 1}:
            fail(f"Lean verdict column {col - 14} lacks both verdicts: {vals}")
    # Sanity: the Python oracle predicates reproduce the Lean verdicts.
    for r in lean_rows:
        if verdicts(r) != r[14:]:
            fail(f"python oracle disagrees with Lean on row {r[:14]}")
    (EVIDENCE / "inputs.txt").write_text(
        "".join(" ".join(str(x) for x in r[:14]) + "\n" for r in lean_rows))

    policy_path = tree / POLICY_REL
    pristine = policy_path.read_bytes()
    pristine_hash = hashlib.sha256(pristine).hexdigest()

    out = build_and_run_vectors(tree, "clean")
    compare_vectors("clean", out, lean_rows)

    # Replay directed/negative on the clean staged copy.
    rc, _ = run("replay-build", [pinned_tool("odin"), "build", "window/fixture/replay",
                                 "-vet", "-o:none", "-out:../replay-bin"], cwd=tree)
    if rc != 0:
        fail("replay build failed")
    for mode in ("--directed", "--negative"):
        rc, out2 = run(f"replay{mode}", [f"../replay-bin", mode], cwd=tree)
        if rc != 0:
            fail(f"replay {mode} failed (exit {rc})")
        note(f"replay {mode}: {out2.strip().splitlines()[-1] if out2.strip() else ''}")

    fault_controls.gate("verify:window-text", len(lean_rows),
                        [fault_controls.Anchor(name, POLICY_REL, old) for name, old, _ in MUTATIONS],
                        lambda: mutation_checks(tree, policy_path, pristine, pristine_hash, lean_rows), root=ROOT)

    after = hash_inputs()
    if after != before:
        changed = sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))
        fail(f"original inputs changed during controls: {changed}")
    note("inputs unchanged")
    LOG.close()
    print("FIXTURE_CONTROLS_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
