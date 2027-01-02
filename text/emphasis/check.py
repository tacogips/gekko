#!/usr/bin/env python3
"""Executable acceptance check for inline text emphasis (text/emphasis/design.md).

Run from anywhere:   mise exec -- python -B text/emphasis/check.py

Gates, in order (every gate fails closed; a skipped or missing item is a failure):
  tools            odin, lean, quint, otool, the local bin/raven CLI and their versions
  closure          odin-package-design deps.py before the build, then after
  proof            lean olean, lean --run Vectors.lean, and row comparison
  quint             `quint test` directed traces and seeded `quint run` traces
  tests            odin test text -vet in each selected mode with memory tracking, Metal validation
                   and the external vector and trace inputs; vectors and traces are compared here
  imports          odin test tests/imports, the external consumer, otool -L, a negative compile
  controls         unmodified baseline first, then isolated mutants (slant, weight, stale style)
                   and proof and comparison controls, each rejected for its exact case and field
  bench            warmed timings (separate from the instrumented WORK rows of the test build)

Everything generated lives in `text-emphasis-check.<random>` under Raven home (logs, binaries, ITF,
vectors, traces). Temporary files use TMPDIR under the hashed build root of
scripts/odin_paths.py. The final line is `EMPHASIS CHECK PASS` or `EMPHASIS CHECK FAIL`.
This script claims nothing about what it has not executed: it prints the exit code and the
complete log path of every command.
"""
import json
import os
from collections import Counter
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import fault_controls
import gate_verdicts
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
PKG = "text"
DIR = "text/emphasis"
QUINT_SEED = 12345
RANDOM_TRACES = 100
RANDOM_STEPS = 32
DIRECTED = [
    "emptyInitialTest", "singletonTest", "repeatedTest", "alternatingTest", "transparentTest",
    "crossRunTest", "abortTest", "successTest", "copySuccessTest", "lateFailureTest",
    "earlyFailuresTest", "retryAndDestroyTest",
]
EXPECTED_ROWS = {"box": 520, "grp": 1368, "proj": 153, "flags": 11, "range": 1176, "unit": 9, "union": 80}
TEST_DEFINES = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
]
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
MUTANT_TESTS = {
    "slant": "emphasis_ink_slant",
    "weight": "emphasis_ink_weight",
    "stale": "emphasis_neighbor_unchanged",
}


class Gate(Exception):
    pass


def say(line):
    print(line, flush=True)


class Harness:
    def __init__(self):
        os.chdir(REPO)
        check_tools.use_pinned_lean(REPO, os.environ)
        for tool in ("odin", "quint", "lean", "otool", "python3", "mise"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        self.evidence = raven_output.fresh("text-emphasis-check.")
        for sub in ("logs", "bin", "lean", "quint", "mut", "neg", "bench", "out"):
            (self.evidence / sub).mkdir()
        # Hashed build root, resolved before HOME could change; one private run directory.
        root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True,
                              text=True, check=True).stdout.strip()
        if not root:
            raise Gate("scripts/odin_paths.py printed no build root")
        Path(root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp),
                        TEMP=str(self.run_tmp), MTL_DEBUG_LAYER="1")
        self.commands = []
        self.counter = 0
        self.coverage = {}
        self.notes = {}
        say(f"RUN {self.evidence.name}")
        say(f"EVIDENCE {self.evidence}")

    def run(self, name, argv, env=None, expect_fail=False, timeout=3600, cwd=None, *, stdout_only=False):
        if not expect_fail:
            argv = odin_build.shared(argv, cwd or REPO)
        self.counter += 1
        log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        began = time.time()
        try:
            done = subprocess.run(argv, cwd=cwd or REPO, env=env or self.env, capture_output=True,
                                  timeout=timeout)
            rc = done.returncode
            stdout = done.stdout.decode("utf-8", "replace")
            combined = stdout + done.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            rc, stdout, combined = 124, "", f"timeout after {timeout}s\n"
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + f"\n# expect_fail={expect_fail}\n{combined}\n--- EXIT {rc} ---\n")
        self.commands.append({"name": name, "argv": argv, "exit": rc, "log": str(log),
                              "expect_fail": expect_fail, "seconds": round(time.time() - began, 2)})
        say(f"CMD {name} exit={rc} expect_fail={expect_fail} log={log}")
        if rc == 124:
            raise Gate(f"{name}: timeout, log {log}")
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc}, expected {'failure' if expect_fail else 'success'}, log {log}")
        return stdout if stdout_only else combined

    def finish(self, ok, error):
        manifest = {"overall_exit": 0 if ok else 1, "error": error, "coverage": self.coverage,
                    "notes": self.notes, "commands": self.commands, "complete": True}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)
        say(f"MANIFEST {self.evidence / 'manifest.json'}")
        say(f"EMPHASIS CHECK {'PASS' if ok else 'FAIL'}" + (f": {error}" if error else ""))


def fresh(path):
    path = Path(path)
    for stale in (path, path.with_suffix(".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


def odin_cmd(verb, pkg, mode, out, extra=()):
    return ["odin", verb, str(pkg), "-vet", *MODES[mode], *extra, f"-out:{out}"]


# ---- gates ----------------------------------------------------------------------------------

def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    if not (raven_output.RAVEN).is_file():
        raise Gate("missing bin/raven; run `mise run build:raven` first")
    v = {}
    v["odin"] = h.run("odin-version", ["odin", "version"]).strip()
    if "dev-2026-12" not in v["odin"]:
        raise Gate(f"Odin dev-2026-12 required, found {v['odin']!r}")
    v["lean"] = h.run("lean-version", ["lean", "--version"]).strip()
    v["quint"] = h.run("quint-version", ["quint", "--version"]).strip()
    v["os"] = h.run("sw-vers", ["sw_vers"]).strip().replace("\n", "; ")
    v["machine"] = h.run("machine", ["sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize"]).strip().replace("\n", "; ")
    h.notes["versions"] = v
    say("VERSIONS " + json.dumps(v))


def gate_closure(h, label):
    out = h.run(f"closure-{label}", ["mise", "exec", "--", "python", ".agents/skills/odin-package-design/scripts/deps.py",
                                     "text", "--require", "metal", "--forbid", "window", "--forbid", "paths",
                                     "--forbid-tests-under", "."], stdout_only=True)
    dirs = {l.strip() for l in out.splitlines() if l.strip()}
    if dirs != {"metal", "text", "text_index"}:
        raise Gate(f"production source closure is {sorted(dirs)}, expected exactly ['metal', 'text', 'text_index']")
    # The object build excludes #+test files; no replay or proof code may be imported.
    src = (REPO / PKG / "emphasis.odin").read_text()
    for banned in ("core:testing", "raven", "quint", "paths", "window", "core:os", "core:fmt"):
        if re.search(rf'^import .*"{re.escape(banned)}', src, re.M):
            raise Gate(f"emphasis.odin imports {banned}")


def source_hygiene():
    for name in ("Emphasis.lean", "Vectors.lean"):
        s = (REPO / DIR / name).read_text()
        s = re.sub(r"/-.*?-/", "", s, flags=re.S)
        s = re.sub(r"--[^\n]*", "", s)
        if re.search(r"\bsorry\b|\badmit\b|\baxiom\b|\bunsafe\b|\bnative_decide\b", s):
            raise Gate(f"{name} contains a placeholder, axiom or unsafe construct")


def parse_rows(text):
    """`ROW kind id | in | out` -> list of (kind, id, in_tokens, out_dict)."""
    rows = []
    for line in text.splitlines():
        if not line.startswith("ROW "):
            continue
        head, inputs, expected = (p.strip() for p in line.split("|"))
        _, kind, rid = head.split()
        rows.append((kind, rid, inputs, dict(t.split("=", 1) for t in expected.split())))
    return rows


def gate_proof(h):
    source_hygiene()
    olean = h.evidence / "lean" / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    before = (REPO / DIR / "Emphasis.lean").read_text()
    print(f"proofs of {DIR}/Emphasis.lean: verify:formal", flush=True)
    h.coverage["lean_theorems"] = gate_verdicts.theorem_count(REPO / f"{DIR}/Emphasis.lean")
    h.run("lean-olean", ["bin/raven", "lean", "olean", f"{DIR}/Emphasis.lean"], env=env)
    for rel in ("text/Styled.olean", "text/emphasis/Emphasis.olean"):
        if not (olean / rel).is_file():
            raise Gate(f"audited module was not published: {rel}")
    rows_out = h.evidence / "lean" / "rows.txt"
    text = h.run("lean-vectors", ["lean", "--run", f"{DIR}/Vectors.lean"], env=env)
    rows_out.write_text(text)
    if (REPO / DIR / "Emphasis.lean").read_text() != before:
        raise Gate("Emphasis.lean changed during proof")
    rows = parse_rows(text)
    counts = {}
    ids = set()
    for kind, rid, _, _ in rows:
        counts[kind] = counts.get(kind, 0) + 1
        if (kind, rid) in ids:
            raise Gate(f"duplicate vector id {kind} {rid}")
        ids.add((kind, rid))
    if counts != EXPECTED_ROWS:
        raise Gate(f"vector counts {counts} != {EXPECTED_ROWS}")
    outcomes = {}
    for kind, field, required in (("proj", "mode", {"0", "1", "2", "3"}),
                                  ("range", "err", {"0", "4"}), ("unit", "err", {"0", "8"}),
                                  ("union", "err", {"0", "7"})):
        seen = Counter(exp[field] for k, _, _, exp in rows if k == kind)
        if set(seen) != required:
            raise Gate(f"{kind}: missing or unexpected {field} outcomes {seen}")
        outcomes[kind] = dict(seen)
    h.coverage["vector_outcomes"] = outcomes
    h.coverage["vector_rows"] = counts
    # Inputs only go to Odin; expected columns stay here.
    in_path = h.evidence / "lean" / "vector-input.txt"
    in_path.write_text("".join(f"IN {k} {i} {inp}\n" for k, i, inp, _ in rows))
    return rows, in_path


QUINT_MUTANTS = [
    ("group_ok", "g_key' = style,", "g_key' = (style + 1) % 7,", 2),
    ("life_ok", """events' = if (owner) [e("R", "pix", 0)] else [],""", "events' = [],", 1),
]


def check_quint_mutants(h, spec):
    source = Path(spec).read_text()
    for name, old, new, _ in QUINT_MUTANTS:
        if old not in source:
            raise Gate(f"{name}: missing mutation site")
        mutant = h.evidence / "quint" / f"{name}.qnt"
        mutant.write_text(source.replace(old, new, 1))
        witness = mutant.with_suffix(".itf.json")
        log = h.run(f"quint-mutant-{name}", [
            "quint", "run", mutant, "--backend", "rust", "--invariant", name,
            "--max-samples", str(RANDOM_TRACES), "--max-steps", str(RANDOM_STEPS),
            "--seed", str(QUINT_SEED), "--out-itf", witness,
        ], expect_fail=True)
        if (h.commands[-1]["exit"] != 1 or "error: Invariant violated" not in log
                or not witness.is_file()):
            raise Gate(f"{name}: expected an invariant violation with an ITF witness")
        final = json.loads(witness.read_text())["states"][-1]
        if name == "group_ok":
            caught = final["op"] == "push" and final["g_key"] != final["styles"][-1]
        else:
            caught = final["op"] == "destroy" and final["prior_owner"] and not final["events"]
        if not caught:
            raise Gate(f"{name}: unrelated counterexample")


def gate_quint(h):
    spec = f"{DIR}/Emphasis.qnt"
    print(f"proofs of {spec}: verify:formal", flush=True)
    qdir = h.evidence / "quint"
    (qdir / "directed").mkdir()
    h.run("quint-test-directed", ["quint", "test", spec, "--backend", "rust", "--seed", str(QUINT_SEED),
                                  "--max-samples", "1", "--out-itf", f"{qdir}/directed/{{test}}.itf.json"])
    files = {p.name[:-len(".itf.json")]: p for p in (qdir / "directed").glob("*.itf.json")}
    if set(files) != set(DIRECTED):
        raise Gate(f"directed traces {sorted(files)} != {sorted(DIRECTED)}")
    (qdir / "random").mkdir()
    h.run("quint-run-random", ["quint", "run", spec, "--backend", "rust", "--invariant", "safe",
                               "--max-samples", str(RANDOM_TRACES), "--n-traces", str(RANDOM_TRACES),
                               "--max-steps", str(RANDOM_STEPS), "--seed", str(QUINT_SEED),
                               "--out-itf", f"{qdir}/random/{{seq}}.itf.json"])
    rnd = sorted((qdir / "random").glob("*.itf.json"))
    if len(rnd) != RANDOM_TRACES:
        raise Gate(f"random traces: {len(rnd)} != {RANDOM_TRACES}")
    traces = [(n, files[n]) for n in DIRECTED] + [(p.name[:-len(".itf.json")], p) for p in rnd]
    ops, faults = Counter(), Counter()
    for name, path in traces:
        states = json.loads(path.read_text())["states"]
        if path in rnd and len(states) != RANDOM_STEPS + 1:
            raise Gate(f"{name}: expected {RANDOM_STEPS} transitions, got {len(states)-1}")
        for state in states[1:]:
            op = state["op"]
            ops[op] += 1
            # Count failures actually reached, not the requested injection.
            # In particular, scratch allocation is absent without index copying.
            if op == "rasterize":
                faults.update(num(e["s"]) for e in state["events"] if e["k"] == "F")
    if set(ops) != {"begin_run", "push", "finish", "abort", "rasterize", "destroy"}:
        raise Gate(f"incomplete operation coverage: {ops}")
    if set(faults) != {1, 2, 5, 6, 7, 8}:
        raise Gate(f"incomplete fault coverage: {faults}")
    h.coverage["quint"] = {"seed": QUINT_SEED, "directed_traces": len(files), "random_traces": len(rnd),
                           "max_steps": RANDOM_STEPS, "operations": dict(ops), "fault_sites": dict(faults)}
    return traces


def num(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    if isinstance(v, bool):
        return int(v)
    return int(v)


def itf_steps(path):
    """Flattens an ITF trace into [(index, op, arg, arg2, expected OBS fields dict)]."""
    states = json.loads(Path(path).read_text())["states"]
    out = []
    for i, s in enumerate(states):
        spans = ";".join(f"{num(x['from'])}-{num(x['to'])}:{num(x['key'])}" for x in s["g_spans"])
        events = ",".join(f"{e['k']}.{e['r']}.{num(e['s'])}" for e in s["events"])
        out.append((i, s["op"], num(s["arg"]), num(s["arg2"]), {
            "op": s["op"], "active": str(num(s["g_active"])), "cursor": str(num(s["g_cursor"])),
            "pend": str(num(s["g_pend"])), "start": str(num(s["g_start"])), "key": str(num(s["g_key"])),
            "spans": spans, "strikes": str(num(s["g_strikes"])), "owner": str(num(s["owner"])),
            "res": str(num(s["res"])), "events": events}))
    return out


def parse_obs(text):
    obs = {}
    for line in text.splitlines():
        if line.startswith("OBS "):
            parts = line.split(" ")
            name, step = parts[1], int(parts[2])
            fields = dict(p.split("=", 1) for p in parts[3:] if "=" in p)
            if (name, step) in obs:
                raise Gate(f"duplicate observation {name} step {step}")
            obs[(name, step)] = fields
    return obs


def write_manifest(h, traces):
    # Exercise a path with spaces even on a checkout whose Raven home has none.
    tdir = h.evidence / "quint" / "trace scripts"
    tdir.mkdir(exist_ok=True)
    manifest = tdir / "manifest.txt"
    expected = {}
    lines = []
    for name, path in traces:
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name) or name in lines:
            raise Gate(f"invalid or repeated trace ID {name!r}")
        steps = itf_steps(path)
        if len(steps) < 2:
            raise Gate(f"trivial trace {name}")
        script = tdir / f"{name}.script"
        script.write_text(f"TRACE {name}\n" + "".join(
            f"STEP {i} op={op} arg={a} arg2={a2}\n" for i, op, a, a2, _ in steps))
        for i, _, _, _, exp in steps:
            expected[(name, i)] = exp
        lines.append(name)
    manifest.write_text("\n".join(lines) + "\n")
    return manifest, expected, tdir


def compare_traces(expected, tdir, label):
    observed = {}
    for obs in tdir.glob("*.obs"):
        steps = parse_obs(obs.read_text())
        if not steps or any(name != obs.stem for name, _ in steps):
            raise Gate(f"{label}: empty or misattributed observations in {obs.name}")
        observed.update(steps)
    if set(observed) != set(expected):
        missing = sorted(set(expected) - set(observed))[:3]
        extra = sorted(set(observed) - set(expected))[:3]
        raise Gate(f"{label}: replayed steps differ from the traces (missing {missing}, extra {extra})")
    bad = first_mismatch(expected, observed)
    if bad:
        raise Gate(f"{label}: trace {bad[0]} step {bad[1]} field {bad[2]}: expected {bad[3]!r} observed {bad[4]!r}")
    return len(expected)


def first_mismatch(expected, observed):
    for key in sorted(expected):
        for field, want in expected[key].items():
            got = observed[key].get(field)
            if got != want:
                return key[0], key[1], field, want, got
    return None


def compare_vectors(rows, out_path, label):
    got = {}
    for line in Path(out_path).read_text().splitlines():
        if not line.startswith("OUT "):
            continue
        parts = line.split(" ")
        key = (parts[1], parts[2])
        if key in got:
            raise Gate(f"{label}: duplicate output row {key}")
        got[key] = dict(p.split("=", 1) for p in parts[3:] if "=" in p)
        if parts[1] == "grp":
            got[key].setdefault("spans", "")
    want = {(k, i): e for k, i, _, e in rows}
    if set(got) != set(want):
        raise Gate(f"{label}: row ids differ (missing {sorted(set(want) - set(got))[:3]}, "
                   f"extra {sorted(set(got) - set(want))[:3]})")
    for key in sorted(want):
        for field, value in want[key].items():
            if got[key].get(field, "") != value:
                raise Gate(f"{label}: case {key[0]} {key[1]} field {field}: Lean {value!r} Odin {got[key].get(field)!r}")
        if set(got[key]) - set(want[key]):
            raise Gate(f"{label}: case {key} has extra Odin fields {set(got[key]) - set(want[key])}")
    return len(want)


def test_count():
    n = 0
    for p in (REPO / PKG).glob("*.odin"):
        n += len(re.findall(r"^@\(test\)", p.read_text(), re.M))
    return n


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected or expected == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    scrubbed = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", log)
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation fail|mtldebug|skipp|leaked", scrubbed):
        raise Gate(f"{label}: memory, validation or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed|\[ERROR\]", log) or "successful" not in log:
        raise Gate(f"{label}: failing tests or no success marker")


def gate_tests(h, rows, in_path, traces):
    expected_tests = test_count()
    manifest, expected_steps, tdir = write_manifest(h, traces)
    h.coverage["tests_expected"] = expected_tests
    h.coverage["trace_steps_expected"] = len(expected_steps)
    for mode in MODES:
        for stale in tdir.glob("*.obs"):
            stale.unlink()
        out = fresh(h.evidence / "bin" / f"text-test-{mode}")
        vec_out = fresh(h.evidence / "out" / f"vectors-{mode}.txt")
        env = dict(h.env, EMPHASIS_VECTOR_INPUT=str(in_path), EMPHASIS_VECTOR_OUTPUT=str(vec_out),
                   EMPHASIS_TRACE_MANIFEST=str(manifest))
        log = h.run(f"odin-test-{mode}", odin_cmd("test", PKG, mode, out,
                                                    [*TEST_DEFINES, "-define:EMPHASIS_REQUIRE_EXTERNAL=true"]), env=env)
        check_test_log(log, expected_tests, mode)
        n = compare_vectors(rows, vec_out, f"vectors-{mode}")
        steps = compare_traces(expected_steps, tdir, f"traces-{mode}")
        check_comparators(rows, vec_out, expected_steps, tdir, mode)
        h.coverage[f"vectors_compared_{mode}"] = n
        h.coverage[f"trace_steps_replayed_{mode}"] = steps
        if mode == "debug":
            work = [l for l in log.splitlines() if l.startswith("WORK ")]
            if len(work) != 4:
                raise Gate(f"expected four WORK rows, saw {len(work)}")
            (h.evidence / "bench" / "work-counts.txt").write_text("\n".join(work) + "\n")
            h.coverage["work_rows"] = work
        # Bare run through the built-in adapters only (no external inputs), last mode only to bound time.
        if mode == list(MODES)[-1]:
            bare = fresh(h.evidence / "bin" / "text-test-bare")
            blog = h.run("odin-test-bare", odin_cmd("test", PKG, mode, bare, TEST_DEFINES))
            check_test_log(blog, expected_tests, "bare")
    return expected_steps


def gate_imports(h):
    out = fresh(h.evidence / "bin" / "emphasis-imports")
    h.run("odin-test-imports", ["odin", "test", "tests/imports", "-vet", f"-out:{out}"])
    exe = fresh(h.evidence / "bin" / "emphasis-consumer")
    h.run("consumer-build", ["odin", "build", f"{DIR}/consumer", "-vet", f"-o:{check_modes.binary_mode()}", f"-out:{exe}"])
    log = h.run("consumer-run", [str(exe)])
    if "emphasis consumer: ok" not in log:
        raise Gate("consumer did not report success")
    otool = h.run("otool-consumer", ["otool", "-L", str(exe)])
    libs = [l.split()[0] for l in otool.splitlines()[1:] if l.strip()]
    foreign = [l for l in libs if not (l.startswith("/System/") or l.startswith("/usr/lib/"))]
    if foreign:
        raise Gate(f"consumer links non-system libraries: {foreign}")
    h.coverage["consumer_libs"] = libs
    # Private helpers are inaccessible from another package.
    neg = h.evidence / "neg" / "private_access"
    neg.mkdir()
    rel = os.path.relpath(REPO / PKG, neg)
    (neg / "main.odin").write_text(
        f'package main\nimport text "{rel}"\nmain :: proc() {{\n\t_ = text.emph_box\n}}\n')
    nlog = h.run("negative-private-access", ["odin", "build", str(neg), f"-out:{neg / 'x'}"], expect_fail=True)
    if "emph_box" not in nlog:
        raise Gate("negative compile failed for an unrelated reason")


def copy_tree(h, name):
    root = h.evidence / "mut" / name
    for pkg in ("text", "text_index", "metal", "paths"):
        shutil.copytree(REPO / pkg, root / pkg, ignore=shutil.ignore_patterns("__pycache__", "*.olean", "emphasis", "bench*"))
    return root


def apply_edits(root, edits):
    path = root / "text" / "emphasis.odin"
    src = path.read_text()
    for old, new in edits:
        if src.count(old) != 1:
            raise Gate(f"mutation anchor {old!r} occurs {src.count(old)} times")
        src = src.replace(old, new)
    path.write_text(src)


MUTANTS = {
    "slant": ([("EMPH_SHEAR :: 0.20", "EMPH_SHEAR :: 0.0")], "slant centroid"),
    "weight": ([("strikes := 1 + int(.Bold in st.flags)", "strikes := 1")], "weight coverage"),
    # Leak the preceding run into its following gap only within this lookup.
    "stale": ([("return Emph_Style{fallback, {}}",
                "if lo > 0 { return Emph_Style{fallback, runs[lo - 1].flags} }\n\treturn Emph_Style{fallback, {}}")],
              "neighbor pixels"),
}


def gate_mutants(h):
    names = list(MUTANT_TESTS.values())
    flags = [*TEST_DEFINES, "-build-mode:test", "-define:ODIN_TEST_THREADS=1"]

    def run_selected(label, root, expect_fail=False):
        binary = fresh(h.evidence / "bin" / label)
        h.run(f"{label}-build", odin_cmd("build", root / "text", "debug", binary, flags))
        return h.run(label, gate_verdicts.selection_argv(binary, "gekko_text", names), expect_fail=expect_fail)

    base = copy_tree(h, "baseline")
    log = run_selected("mutant-baseline", base)
    if not re.search(r"Finished 3 tests", log) or re.search(r"\[ERROR\]", log):
        raise Gate("unmodified baseline did not pass the three named tests")
    results = {}
    for name, (edits, needle) in MUTANTS.items():
        root = copy_tree(h, name)
        apply_edits(root, edits)
        log = run_selected(f"mutant-{name}", root, expect_fail=True)
        if re.search(r"Error:|Syntax Error", log) and "Finished" not in log:
            raise Gate(f"mutant {name} did not compile: unrelated diagnostics")
        if not re.search(r"Finished 3 tests\b", log) or needle not in log:
            raise Gate(f"mutant {name} failed for the wrong reason (needed {needle!r}); log {h.commands[-1]['log']}")
        if name == "stale" and re.search(r"upright stem 0 (?:moved|has)", log):
            raise Gate("stale mutant touched a stem before the first styled run")
        line = next((l for l in log.splitlines() if needle in l and MUTANT_TESTS[name] in l), "")
        want_test = MUTANT_TESTS[name]
        if want_test not in line:
            raise Gate(f"mutant {name}: diagnostic {line.strip()!r} is not from named test {want_test}")
        if re.search(r"bad free|leaked|Bad_Input|panic", log):
            raise Gate(f"mutant {name}: unrelated memory or validation diagnostic in {h.commands[-1]['log']}")
        results[name] = {"expected_field": needle, "first_mismatch": line.strip(), "exit": h.commands[-1]["exit"]}
        say(f"MUTANT {name} rejected: {line.strip()}")
    h.coverage["mutants"] = results


def check_comparators(rows, vec_out, expected_steps, tdir, mode):
    # Baselines just passed. Perturb one expectation and reread the same Odin files
    # before the next build mode replaces them.
    broken = [(k, i, inp, dict(e)) for k, i, inp, e in rows]
    for family, field, value in (("box", "w", None), ("proj", "mode", "2"),
                                 ("range", "err", "4"), ("unit", "err", "8"), ("union", "err", "7")):
        kind, rid, _, exp = next(r for r in broken if r[0] == family and
                                 (r[3]["err"] == "0" if value is None else r[3][field] == value))
        old = exp[field]
        exp[field] = str(int(old) + 1)
        try:
            compare_vectors(broken, vec_out, "vector-control")
        except Gate as g:
            expected = f"vector-control: case {kind} {rid} field {field}: Lean {exp[field]!r} Odin {old!r}"
            if str(g) != expected:
                raise Gate(f"vector control reported the wrong discrepancy: {g}")
            say(f"CONTROL vector {mode} rejected: {g}")
        else:
            raise Gate(f"{kind} vector control survived")
        finally:
            exp[field] = old
    key = sorted(expected_steps)[len(expected_steps) // 2]
    old = expected_steps[key]["cursor"]
    changed = str(int(old) + 1)
    bad_steps = dict(expected_steps)
    bad_steps[key] = dict(expected_steps[key], cursor=changed)
    try:
        compare_traces(bad_steps, tdir, "trace-control")
    except Gate as g:
        expected = f"trace-control: trace {key[0]} step {key[1]} field cursor: expected {changed!r} observed {old!r}"
        if str(g) != expected:
            raise Gate(f"trace control reported the wrong discrepancy: {g}")
        say(f"CONTROL trace {mode} rejected: {g}")
    else:
        raise Gate("trace control survived")


THEOREM_ANCHOR = "(4 * (b - a).toNat) * (d - c).toNat ≤ 268435456 := by"


def gate_controls(h):
    # Proof control: baseline proves, a falsified statement is rejected at limit_ok.
    ldir = h.evidence / "lean" / "control"
    (ldir / "text" / "emphasis").mkdir(parents=True)
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(ldir / "olean"), LEAN_PATH=str(ldir / "olean"))
    (ldir / "olean").mkdir()
    src = (REPO / DIR / "Emphasis.lean").read_text()
    clean = ldir / "text" / "emphasis" / "Emphasis.lean"
    clean.write_text(src)
    h.run("control-theorem-baseline", ["bin/raven", "lean", "prove", str(clean)], env=env)
    if src.count(THEOREM_ANCHOR) != 1:
        raise Gate("proof control anchor missing")
    src_lines = src.splitlines()
    thm_start = next(i + 1 for i, l in enumerate(src_lines) if l.startswith("theorem limit_ok "))
    thm_end = next((i for i in range(thm_start, len(src_lines)) if src_lines[i].startswith(("theorem ", "def ", "end "))), len(src_lines))
    clean.write_text(src.replace(THEOREM_ANCHOR, "(4 * (b - a).toNat) * (d - c).toNat ≤ 268435455 := by"))
    plog = h.run("control-theorem-mutant", ["bin/raven", "lean", "prove", str(clean)], env=env, expect_fail=True)
    # Lean diagnostics identify the failing source position, sometimes without a theorem name.
    m = re.search(r"(?m)^" + re.escape(str(clean)) + r":(\d+):\d+:\s*error: Type mismatch\s*$", plog)
    mismatch = re.search(r"has type\s+[^\n]+≤ 268435456\s+but is expected to have type\s+[^\n]+≤ 268435455\s*$", plog)
    if (not m or not thm_start <= int(m.group(1)) <= thm_end or
            plog.count("error:") != 1 or not mismatch or mismatch.start() < m.end()):
        raise Gate(f"unexpected failure in limit_ok control (lines {thm_start}..{thm_end}): {plog.strip()}")
    say(f"CONTROL theorem rejected: limit_ok (Emphasis.lean:{m.group(1)}, expected <= 268435455)")
    h.coverage["controls"] = [f"theorem limit_ok:{m.group(1)}"]


def gate_bench(h):
    exe = fresh(h.evidence / "bin" / "emphasis-bench")
    h.run("bench-build", ["odin", "build", f"{DIR}/bench", "-vet", "-o:speed", f"-out:{exe}"])
    log = h.run("bench-run", [str(exe), "--warmup", "10", "--iterations", "100"])
    rows = [l for l in log.splitlines() if l.startswith("BENCH ")]
    if len(rows) != 16:
        raise Gate(f"expected 16 BENCH rows, saw {len(rows)}")
    (h.evidence / "bench" / "timings.txt").write_text("\n".join(rows) + "\n")
    h.coverage["bench_rows"] = rows


def main():
    h = None
    try:
        h = Harness()
        gate_tools(h)
        gate_closure(h, "before-build")
        rows, in_path = gate_proof(h)
        traces = gate_quint(h)
        gate_tests(h, rows, in_path, traces)
        gate_closure(h, "after-build")
        gate_imports(h)
        h.coverage["input_tests"] = ["box width", "projection mode", "range error", "unit error", "union error", "trace cursor"]
        spec = f"{DIR}/Emphasis.qnt"

        def controls():
            check_quint_mutants(h, spec)
            gate_mutants(h)
            gate_controls(h)

        anchors = [fault_controls.Anchor(name, spec, old, count) for name, old, _, count in QUINT_MUTANTS]
        anchors += [fault_controls.Anchor(name, "text/emphasis.odin", old)
                    for name, (edits, _) in MUTANTS.items() for old, _ in edits]
        anchors.append(fault_controls.Anchor("limit_ok", f"{DIR}/Emphasis.lean", THEOREM_ANCHOR))
        fault_controls.gate("verify:text-emphasis", h.coverage["tests_expected"], anchors, controls, root=REPO)
        if check_modes.release():
            gate_bench(h)
        else:
            say("emphasis bench: timing runs only with ODIN_CHECK_RELEASE=1")
    except Gate as g:
        if h:
            h.finish(False, str(g))
        else:
            say(f"EMPHASIS CHECK FAIL: {g}")
        return 1
    except Exception as e:  # unexpected harness error is a failure, never a pass
        if h:
            h.finish(False, f"{type(e).__name__}: {e}")
        else:
            say(f"EMPHASIS CHECK FAIL: {e}")
        return 1
    h.finish(True, None)
    return 0


if __name__ == "__main__":
    sys.exit(main())
