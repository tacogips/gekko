#!/usr/bin/env python3
"""Run text-pane model, replay, native tests and negative controls."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_runner
import fault_controls
import check_modes
import raven_output
import gate_verdicts
import shared_build

SPEC = "text_panes/panes.qnt"
REPLAY = "text_panes/replay"
PANES = "tests/text_panes"
RAVEN = raven_output.RAVEN
DIRECTED = {
    "commitThenMoveTest", "cancelThenMoveTest", "lateInsertTest",
    "moveInsideKeyTest", "latestMoveWinsTest", "closeInsideKeyTest",
    "closeWhileMarkedTest", "stuckMoveTest", "stuckCloseTest",
    "staleViewTest", "foreignMoveTest",
}
WINDOW = ("text_subviews_keep_the_window_verified", "text_subviews_count_as_focus")
SUITES = {PANES: "text_panes_test", "ime": "gekko_ime", "window": "window"}
CONTROLS = (
    ("open-gate", "ime/route.odin",
     "!gate_permitted(s, kind) || (s.route.permit",
     "(s.route.permit",
     "late_text_reaches_no_editor", "late native messages change neither revision"),
    ("kept-composition", "text_panes/native.odin",
     "if document_marked(self) {\n\t\thow := p.policy",
     "if false {\n\t\thow := p.policy",
     "focus_commits_then_moves", "commit clears the outgoing mark"),
    ("open-while-resolving", "text_panes/native.odin",
     "p.phase == .Open && !p.resolving && p.g.current",
     "p.phase == .Open && p.g.current",
     "discard_cannot_edit", "discard callback cannot insert a second copy"),
    ("close-now", "text_panes/panes.odin",
     "if g.moving > 0 || !idle(p) {",
     "if g.moving > 0 {",
     "close_inside_a_key_waits", "close makes no responder request inside the key"),
    ("finish-while-moving", "text_panes/native.odin",
     "if p.depth == 0 do finish(p.g, p.g.moving != 0)",
     "if p.depth == 0 do finish(p.g, false)",
     "requests_while_resigning_wait", "no nested responder request during resign"),
    ("unclipped", "ime/appkit.odin",
     "\tif ok && s.gate.clip != nil do rc, ok = s.gate.clip(s.gate.user, rc)\n",
     "",
     "candidate_rect_follows_parts", "candidate rectangle follows its visible parts"),
    ("covered-hit", "text_panes/native.odin",
     "return self if pane_at(p.g, x, y) == p.id else nil",
     "_ = x\n\t_ = y\n\treturn self",
     "clicks_follow_visible_parts", "a gap between the visible parts hits the root"),
    ("lost-subview", "window/backdrop_darwin.odin",
     "(w.side.opened || w.side.pane != nil || w.text_subviews)",
     "(w.side.opened || w.side.pane != nil)",
     WINDOW[0], "verified content accepts hits on a text subview"),
)


class Run:
    def __init__(self, out, scratch):
        self.out = out
        self.scratch = scratch
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
        self.commands = {}
        self.lock = threading.Lock()
        self.builds = shared_build.Builds()

    def command(self, name, args, cwd=ROOT, require=True):
        args = list(map(str, args))
        log = self.out / f"{name}.log"
        with log.open("wb") as output:
            try:
                with subprocess.Popen(args, cwd=cwd, env=self.env, stdout=output,
                                      stderr=subprocess.STDOUT, process_group=0) as child:
                    try:
                        code = child.wait(timeout=shared_build.CHILD_SECONDS)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        output.write(b"\nTimed out.\n")
                        code = 124
            except OSError as error:
                output.write(f"{error}\n".encode())
                code = 127
        with self.lock:
            self.commands[name] = {"exit": code, "log": str(log), "argv": args}
        if require and code:
            raise RuntimeError(f"{name} exited {code}. See {log}")
        return code, log.read_text(errors="replace")

    def build(self, package, mode, label, cwd=ROOT, testing=False):
        flags = ["-vet", f"-o:{mode}"]
        if testing:
            flags.extend(["-build-mode:test", "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
                          "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"])
        exe = self.out / label

        def compile_once():
            self.command(label + "-build", ["odin", "build", package, *flags, f"-out:{exe}"], cwd)
            return exe

        return self.builds.get(cwd, package, flags, compile_once)

    def tests(self, package, mode, label, cwd=ROOT, control=None):
        names = WINDOW if package == "window" else declared_tests(package)
        exe = self.build(package, mode, label, cwd, testing=True)
        selected = names if control is None else (control[0],)
        args = gate_verdicts.selection_argv(exe, SUITES[package], selected)
        code, output = self.command(label + "-run", args, require=control is None)
        gate_verdicts.tests_ran(output, selected)
        if control is None:
            if not re.search(r"(All tests were|The test was) successful\.", output):
                raise RuntimeError(f"{label}: missing successful test summary")
        elif code != 1 or control[1] not in output or not re.search(r"Finished 1 test\b.*The test failed", output):
            raise RuntimeError(f"{label}: wrong mutation verdict: exit {code}")

    def replay(self, exe, paths, label):
        steps = {str(path): len(json.loads(path.read_text())["states"])-1 for path in paths}
        _, output = self.command(label, [exe, *paths])
        gate_verdicts.replay_complete(output, steps)


def declared_tests(package):
    paths = sorted((ROOT / package).glob("*.odin"))
    names = tuple(name for p in paths for name in re.findall(
        r"(?m)^@\(test\)[ \t]*\n(\w+)\s*::\s*proc", p.read_text()))
    if not names or len(set(names)) != len(names):
        raise RuntimeError(f"{package}: missing or duplicate test declarations")
    return names


def model(run, mode):
    print(f"proofs of {SPEC}: verify:formal", flush=True)
    directed = run.out / "directed"
    directed.mkdir()
    run.command("model-directed", ["quint", "test", SPEC, "--backend", "rust", "--out-itf",
                                   directed / "{test}.itf.json"])
    paths = sorted(directed.glob("*.itf.json"))
    if {p.name.removesuffix(".itf.json") for p in paths} != DIRECTED:
        raise RuntimeError("Directed Quint trace names differ from the design")
    exe = run.build(REPLAY, mode, "replay")
    run.replay(exe, paths, "replay-directed")
    _, randomized = run.command("model-random", [RAVEN, "quint", "simulate", SPEC, "safe", 100, 60, 12345])
    match = re.search(r"^ITF directory (.+) \(seed 12345\)$", randomized, re.M)
    if match is None:
        raise RuntimeError("Missing random trace directory")
    random_paths = sorted((ROOT / match[1]).glob("*.itf.json"))
    if len(random_paths) != 100:
        raise RuntimeError(f"expected 100 random traces, found {len(random_paths)}")
    run.replay(exe, random_paths, "replay-random")
    baseline = json.loads((directed / "commitThenMoveTest.itf.json").read_text())
    index = len(baseline["states"])-1
    baseline["states"][index]["s"]["focus"] = {"#bigint": "1"}
    corrupt = run.out / "corrupt-trace.itf.json"
    corrupt.write_text(json.dumps(baseline))
    code, out = run.command("corrupt-trace", [exe, corrupt], require=False)
    gate_verdicts.corrupt_replay(code, out, corrupt, index, "focus", 1, 2)


def mutant(run, mode, control):
    name, filename, before, after, test, message = control
    tree = run.scratch / name
    tree.mkdir()
    package = filename.split("/")[0]
    for path in ROOT.iterdir():
        if path.name.startswith(".") or not path.is_dir():
            continue
        if path.name == package:
            shutil.copytree(path, tree / path.name)
        else:
            (tree / path.name).symlink_to(path)
    target = tree / filename
    source = target.read_text()
    if source.count(before) != 1:
        raise RuntimeError(f"{name}: expected one mutation anchor")
    target.write_text(source.replace(before, after))
    suite = "window" if test in WINDOW else PANES
    run.tests(suite, mode, f"mutant-{name}", tree, (test, message))


def parallel(jobs):
    return check_runner.parallel([(str(index), lambda function=function, args=args: function(*args))
                                  for index, (function, *args) in enumerate(jobs)])


def main():
    modes = check_modes.modes()
    root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT,
                                   text=True, timeout=shared_build.CHILD_SECONDS).strip()
    out = Path(tempfile.mkdtemp(prefix="text-panes-check.", dir=raven_output.home()))
    print(f"evidence: {out}", flush=True)
    status = 1
    with tempfile.TemporaryDirectory(prefix="run.", dir=root) as directory:
        run = Run(out, Path(directory))
        try:
            _, version = run.command("odin-version", ["odin", "version"])
            if "dev-2026-12" not in version:
                raise RuntimeError(f"unexpected Odin version: {version}")
            run.command("quint-version", ["quint", "--version"])
            clip_imports = re.findall(r'(?m)^import\s+(?:\w+\s+)?"([^"]+)"',
                                      (ROOT / "text_panes/clip.odin").read_text())
            if clip_imports != ["core:math", "../ime"]:
                raise RuntimeError("clip.odin gained a platform dependency")
            model(run, modes[0])
            for mode in modes:
                parallel([(run.tests, pkg, mode, f"{pkg.split('/')[-1]}-{mode}") for pkg in SUITES])
                fixture = run.build("tests/text_panes/class_collision", mode, f"class-collision-{mode}")
                _, receipt = run.command(f"class-collision-{mode}-run", [fixture])
                if receipt.splitlines() != ["PANE CLASS REFUSAL PASS"]:
                    raise RuntimeError("Missing class refusal receipt")
            inputs = {filename: (ROOT / filename).read_bytes() for _, filename, *_ in CONTROLS}
            fault_controls.gate("verify:text-panes", len(SUITES),
                                [fault_controls.Anchor(name, rel, old) for name, rel, old, *_ in CONTROLS],
                                lambda: parallel([(mutant, run, modes[0], spec) for spec in CONTROLS]), root=ROOT)
            if any((ROOT / path).read_bytes() != content for path, content in inputs.items()):
                raise RuntimeError("A mutation changed original sources")
            status = 0
        finally:
            (out / "manifest.json").write_text(json.dumps(
                {"exit": status, "commands": run.commands}, indent=2) + "\n")
    print("GEKKO TEXT PANES CHECK PASS")


if __name__ == "__main__":
    main()
