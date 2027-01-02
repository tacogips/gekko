#!/usr/bin/env python3
"""Fail-closed gate for window close requests (run: mise run verify:close-request).

Gates in order, stopping at the first failure: tools and source hygiene; Quint typecheck,
directed and random traces replayed through the production window procedures on the fake
backend; the fake-backend tests (-o:none, -o:speed, -vet, bad memory fails, one test
thread); the native scenarios of the example on a window that is never ordered, one process
at a time in each selected mode; mutation controls on private copies; unchanged sources. A failed
step is never retried.

Evidence (logs, binaries, traces, mutation copies, manifest.json) stays in a unique
`close-request-check.*` directory under Raven home. Nothing here writes to git or edits sources.
"""

import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import check_runner
import fault_controls
import formal_part
import odin_build
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
TESTDIR = "tests/close_request"
MODES = check_modes.modes()
SPEC = f"{TESTDIR}/close.qnt"
REPLAY = f"{TESTDIR}/replay"
CONSUMER = f"{TESTDIR}/consumer"
SEED, STEPS = 12345, 60
DIRECTED = ["closeTest", "reopenTest", "quitOrderTest", "quitRefusedTest", "teardownTest", "reentryTest"]
SCENARIOS = ["close", "clean-close", "late", "quit", "clean-quit", "modal", "foreign", "nohook", "nohook-quit"]
SCENARIO_TIMEOUT = 10
HANG_TIMEOUT = 5  # the terminate-later control blocks inside terminate:
TEST_FILE = "window/close_request_test.odin"
MUTATION_TREE = ("window", "metal", "ime", "text", "text_index", "vendor/raven/quint-odin", TESTDIR)
SUFFIXES = (".odin", ".metal", ".qnt", ".py", ".lean")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def code_of(path):
    """Source text without line comments."""
    return re.sub(r"(?m)//.*$", "", Path(path).read_text())


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("close-request-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp))
        for sub in ("logs", "bin", "quint", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.lock = threading.Lock()
        self.native = threading.Lock()  # one native process at a time

    def run(self, name, argv, env=None, timeout=900):
        """Runs one child in its own process group. Returns (exit, stdout, stderr); 124 is a timeout."""
        argv = odin_build.shared(argv, REPO)
        with self.lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        child = subprocess.Popen(argv, cwd=REPO, env=env or self.env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, start_new_session=True)
        try:
            out, err = child.communicate(timeout=timeout)
            rc = child.returncode
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            out, err = child.communicate()
            rc = 124
        out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        log.write_text("$ " + " ".join(argv) + "\n" + out + err + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc})
        return rc, out, err

    def ok(self, name, argv, env=None, timeout=900):
        rc, out, err = self.run(name, argv, env=env, timeout=timeout)
        if rc != 0:
            raise Gate(f"{name}: exit {rc}, see {self.evidence / 'logs'}")
        return out + err

    def finish(self, error):
        manifest = {"overall_exit": 0 if error is None else 1, "error": error, "started": self.started,
                    "evidence": str(self.evidence), "coverage": self.coverage, "commands": self.commands}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    for tool in ("odin", "quint"):
        if shutil.which(tool) is None:
            raise Gate(f"missing tool: {tool}")
    version = h.ok("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")
    h.ok("quint-version", ["quint", "--version"])


def gate_hygiene(h):
    imports = re.findall(r'(?m)^\s*import\s+(?:\w+\s+)?"([^"]+)"', (REPO / "window/close_request.odin").read_text())
    if imports != ["core:sync"]:
        raise Gate(f"window/close_request.odin imports {imports}, only core:sync is allowed")
    for path in sorted((REPO / "window").glob("*.odin")):
        if re.search(r"NSTerminateLater|replyToApplicationShouldTerminate", code_of(path)):
            raise Gate(f"{path.name}: a deferred quit must be cancelled and reissued")
    if re.search(r"core:sys/darwin|AppKit|objc_send", code_of(REPO / CONSUMER / "main.odin")):
        raise Gate("the example must use the public window API only")


def replay_count(out, expected, label):
    m = re.search(r"^Replayed (\d+) traces .*leaks=0 bad_frees=0$", out, re.M)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} replayed traces")


def gate_quint(h):
    print(f"proofs of {SPEC}: verify:formal", flush=True)
    directed = h.evidence / "quint" / "directed"
    directed.mkdir()
    h.ok("quint-directed", ["quint", "test", SPEC, "--backend", "rust", "--out-itf",
                            f"{directed}/{{test}}.itf.json"])
    found = {p.name[: -len(".itf.json")] for p in directed.glob("*.itf.json")}
    if found != set(DIRECTED):
        raise Gate(f"directed traces {sorted(found)} != {sorted(DIRECTED)}")
    try:
        formal_part.replayed(SPEC, REPLAY, samples=1000, steps=STEPS, traces=1000, seed=SEED)
    except formal_part.Missing as error:
        raise Gate(str(error)) from error
    exe = h.evidence / "bin" / "replay"
    h.ok("replay-build", ["odin", "build", REPLAY, "-vet", f"-out:{exe}"])
    files = sorted(directed.glob("*.itf.json"))
    replay_count(h.ok("replay-directed", [exe, *files]), len(files), "directed")
    h.coverage.update(directed_traces=len(files))
    return exe, directed


def gate_tests(h):
    names = re.findall(r"(?m)^@\(test\)\n(\w+)\s*::", (REPO / TEST_FILE).read_text())
    if not names or len(names) != (REPO / TEST_FILE).read_text().count("@(test)"):
        raise Gate("could not list the declared tests")
    selected = ",".join(f"window.{n}" for n in names)
    for mode in MODES:
        label = f"test-{mode}"
        out = h.ok(label, ["odin", "test", "window", "-vet", f"-o:{mode}",
                           "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
                           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                           "--", f"-tests:{selected}"])
        m = re.search(r"Finished (\d+) tests?", out)
        if not m or int(m.group(1)) != len(names) or "All tests were successful." not in out:
            raise Gate(f"{label}: expected {len(names)} passing tests")
        if re.search(r"(?i)memory leak|bad free|incorrect free|skipp", out):
            raise Gate(f"{label}: memory or skip diagnostics")
    h.coverage["tests"] = len(names)


def build_consumer(h, root, mode, label):
    exe = h.evidence / "bin" / label
    h.ok(f"{label}-build", ["odin", "build", root / CONSUMER, "-vet", f"-o:{mode}", f"-out:{exe}"])
    return exe


def scenario(h, label, exe, name, timeout=SCENARIO_TIMEOUT):
    """Returns (passed, exit, output). Passing needs exit 0 and the final PASS line."""
    with h.native:
        rc, out, err = h.run(label, [exe, "--scenario", name], env=dict(h.env, MTL_DEBUG_LAYER="1"),
                             timeout=timeout)
    lines = [line for line in out.splitlines() if line.strip()]
    return rc == 0 and bool(lines) and lines[-1] == f"PASS {name}", rc, out + err


def gate_native(h):
    for mode in MODES:
        exe = build_consumer(h, REPO, mode, f"consumer-{mode}")
        for name in SCENARIOS:
            passed, rc, _ = scenario(h, f"native-{mode}-{name}", exe, name)
            if not passed:
                raise Gate(f"native {mode} {name}: exit {rc} without a passing final line")
    h.coverage["scenarios"] = {mode: len(SCENARIOS) for mode in MODES}


# name: (file, anchor, replacement, directed trace or None, native scenario or None, diagnostic)
CONTROLS = {
    "stacked": ("window/close_request.odin",
                "if w.close.pending != 0 || g_close.quitting || w.b.modal_busy(w.b, w) {",
                "if g_close.quitting || w.b.modal_busy(w.b, w) {",
                "closeTest", "close", "a repeat asked again"),
    "stale-quit": ("window/close_request.odin",
                   "\t\tif w.close.source == .Quit {\n\t\t\tw.close.pending = 0\n\t\t}\n",
                   "\t\t_ = w\n", "teardownTest", None, None),
    "refusal-ignored": ("window/close_request.odin",
                        "\t\tcase .Refuse:\n\t\t\tr.quitting = false\n\t\t\treturn false\n",
                        "\t\tcase .Refuse:\n\t\t\tr.last = order\n",
                        "quitRefusedTest", None, None),
    "newest-first": ("window/close_request.odin",
                     "\t\t\t\tnext = w\n\t\t\t\tbreak\n", "\t\t\t\tnext = w\n",
                     "quitOrderTest", None, None),
    "blocked-teardown": ("window/session.odin",
                         "window_request_close :: proc(w: ^Window) {\n",
                         "window_request_close :: proc(w: ^Window) {\n\tif !window_close_requested(w) {return}\n",
                         "reopenTest", None, None),
    "terminate-later": ("window/close_darwin.odin",
                        "TERMINATE_CANCEL :: NS.UInteger(0)", "TERMINATE_CANCEL :: NS.UInteger(2)",
                        None, "quit", None),
    "foreign-replaced": ("window/close_darwin.odin", "cur != nil && cur != d {", "false && cur != d {",
                         None, "foreign", "CHECK FAILED foreign: foreign delegate"),
    "sheet-ignored": ("window/close_darwin.odin", '"attachedSheet") != nil {', '"attachedSheet") != nil && false {',
                      None, "modal", "CHECK FAILED modal: asked while a sheet or modal was up (0)"),
}


def control(h, directed, name):
    rel, old, new, trace, native, needle = CONTROLS[name]
    root = h.evidence / "mut" / name
    for tree in MUTATION_TREE:
        shutil.copytree(REPO / tree, root / tree, ignore=shutil.ignore_patterns("__pycache__"))

    def build_replay(label):
        exe = h.evidence / "bin" / label
        h.ok(f"{label}-build", ["odin", "build", root / REPLAY, "-vet", f"-out:{exe}"])
        return exe

    # The unchanged copy passes first.
    if trace:
        base = build_replay(f"control-{name}-baseline-replay")
        replay_count(h.ok(f"control-{name}-baseline-trace", [base, directed / f"{trace}.itf.json"]), 1, name)
    if native:
        exe = build_consumer(h, root, "none", f"control-{name}-baseline")
        if not scenario(h, f"control-{name}-baseline-run", exe, native)[0]:
            raise Gate(f"control {name}: the unchanged copy failed {native}")

    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"control {name}: anchor occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))

    # Each build must succeed, so the failure below comes from behavior.
    if trace:
        mutant = build_replay(f"control-{name}-mutant-replay")
        rc, out, err = h.run(f"control-{name}-mutant-trace", [mutant, directed / f"{trace}.itf.json"])
        if rc != 1 or f"{trace}.itf.json" not in out + err or not re.search(r"step \d+ ", out + err):
            raise Gate(f"control {name}: replay of {trace} must report a mismatch, exit {rc}")
    if native:
        exe = build_consumer(h, root, "none", f"control-{name}-mutant")
        hang = needle is None
        passed, rc, out = scenario(h, f"control-{name}-mutant-run", exe, native,
                                   HANG_TIMEOUT if hang else SCENARIO_TIMEOUT)
        if hang:
            if rc != 124 or f"PASS {native}" in out:
                raise Gate(f"control {name}: {native} must hang inside terminate:, exit {rc}")
        elif passed or rc != 1 or needle not in out:
            raise Gate(f"control {name}: {native} must fail with {needle!r}, exit {rc}")
    return name


def corrupt_trace(h, replay, directed):
    cdir = h.evidence / "mut" / "corrupt-trace"
    cdir.mkdir()
    base = directed / "closeTest.itf.json"
    shutil.copy(base, cdir / "unchanged.itf.json")
    replay_count(h.ok("control-trace-baseline", [replay, cdir / "unchanged.itf.json"]), 1, "corrupt-trace")
    data = json.loads(base.read_text())
    step = next(i for i, s in enumerate(data["states"]) if int(s["st"]["asks"]["#bigint"]) == 2)
    data["states"][step]["st"]["asks"]["#bigint"] = "7"
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    rc, out, err = h.run("control-trace-mutant", [replay, cdir / "mutated.itf.json"])
    if rc != 1 or f"step {step} " not in out + err or "field asks" not in out + err:
        raise Gate("control corrupt-trace: the replay did not name the step and field")


def gate_controls(h, replay, directed):
    done = check_runner.parallel([(name, lambda name=name: control(h, directed, name)) for name in CONTROLS])
    h.coverage["controls"] = done
    if len(done) != 8:
        raise Gate(f"expected 8 controls, ran {done}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in MUTATION_TREE:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(files)}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        for label, gate in (("tools", gate_tools), ("hygiene", gate_hygiene)):
            gate(h)
            print(f"ok {label}", flush=True)
        replay, directed = gate_quint(h)
        print("ok model and replay", flush=True)
        gate_tests(h)
        print("ok fake tests", flush=True)
        gate_native(h)
        print("ok native scenarios", flush=True)
        corrupt_trace(h, replay, directed)
        h.coverage["input_tests"] = ["corrupt-trace"]
        fault_controls.gate("verify:close-request", h.coverage["tests"],
                            [fault_controls.Anchor(name, path, old)
                             for name, (path, old, *_) in CONTROLS.items()],
                            lambda: gate_controls(h, replay, directed), root=REPO)
        if pinned_sources() != pinned:
            raise Gate("tracked sources changed while the gate ran")
        h.coverage["pinned_sources"] = len(pinned)
    except Gate as e:
        error = str(e)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
    finally:
        if h is not None:
            h.finish(error)
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("CLOSE REQUEST CHECK PASS" if error is None else f"CLOSE REQUEST CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
