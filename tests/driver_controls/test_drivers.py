"""The job graphs of the check drivers, run against stub children that compile nothing.

Each driver runs its own functions; only subprocess.Popen and subprocess.run are replaced. The
stub records every compile, the number of live children and every process limit it was given.

python3 -B tests/driver_controls/test_drivers.py
DRIVER_ROOT=<tree> measures the drivers of another tree; DRIVER_COUNTS=<file> writes the counts.
"""

import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
DRIVERS = Path(os.environ.get("DRIVER_ROOT") or ROOT).resolve()
sys.path.insert(0, str(DRIVERS / "scripts"))
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import check_runner  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402
import raven_output  # noqa: E402

LONG = 1800
COUNTS = {}


def load(rel):
    spec = importlib.util.spec_from_file_location("driver_" + rel.replace("/", "_")[:-3], DRIVERS / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def tree_bytes(folder):
    return {p.relative_to(folder).as_posix(): p.read_bytes() for p in Path(folder).rglob("*") if p.is_file()}


def declared(package):
    return sum(p.read_text().count("@(test)") for p in Path(package).glob("*_test.odin"))


def compiler_command(argv):
    if Path(argv[0]).name == "raven" and argv[1:3] == ["builds", "odin"]:
        return ["odin", *argv[3:]]
    return argv


class Stub:
    """Stands for the compiler and for every binary it builds."""

    def __init__(self, module):
        self.module = module
        self.lock = threading.Lock()
        self.live = self.max_live = 0
        self.limits = []  # (seconds, argv)
        self.builds = []  # (identity, argv)
        self.binaries = {}  # path -> (source digest, pristine, test names or None, package dir)
        self.runs = []  # argv
        self.source = Path(module.__file__).read_text().replace("Finished", "fin")
        self.pristine = {}

    # ---- the compiler --------------------------------------------------------------------

    def compile(self, argv, cwd):
        argv = compiler_command(argv)
        verb, target = argv[1], Path(argv[2])
        package = target if target.is_absolute() else Path(cwd) / target
        outs = [a[5:] for a in argv if a.startswith("-out:")]
        collections = dict(a[len("-collection:"):].split("=", 1) for a in argv if a.startswith("-collection:"))
        if "raven" in collections:  # a private byte-equal copy of the vendored runner
            private, vendored = Path(collections["raven"]) / "quint-odin", DRIVERS / "vendor/raven/quint-odin"
            assert tree_bytes(private) == tree_bytes(vendored), f"{private} differs from the vendored runner"
            # The copy sits at a new path per build: name it by its place in the tree being built,
            # so that equal trees give equal identities.
            collections["raven"] = Path(collections.get("gekko", DRIVERS)) / "vendor/raven"
        digest = shared_build.closure_digest(package, ".", collections)
        compile_flags = argv[3:argv.index("--")] if "--" in argv else argv[3:]
        flags = tuple(a for a in compile_flags if not a.startswith(("-out:", "-collection:", "-export-dependencies",
                                                               "-define:ODIN_TEST_NAMES=")))
        # A test run of `odin test` and a test build of the same inputs compile the same thing.
        kind = "test" if verb == "test" or "-build-mode:test" in argv else "build"
        flags = tuple(a for a in flags if a != "-build-mode:test")
        names = [a.split("=", 1)[1].split(",") for a in argv if a.startswith("-define:ODIN_TEST_NAMES=")]
        names += [a.split(":", 1)[1].split(",") for a in argv if a.startswith("-tests:")]
        with self.lock:
            self.builds.append(((kind, digest, flags), argv))
        pristine = self.unchanged(package)
        built = (digest, pristine, names[0] if names else None, package, kind == "build")
        for out in outs:
            Path(out).parent.mkdir(parents=True, exist_ok=True)
            with self.lock:  # distinct bytes per build, so a copy of one is still recognised
                Path(out).write_text(f"{digest} {len(self.builds)}")
                self.binaries[str(out)] = built
        for a in argv:
            if a.startswith("-export-dependencies-file:"):
                Path(a.split(":", 1)[1]).write_text(json.dumps({"source_files": []}))
        return built

    def unchanged(self, package):
        """Every source a mutation copy holds still equals the measured tree's file."""
        parts = package.parts
        for mark in ("mut", "controls"):
            if mark in parts:
                root = Path(*parts[:parts.index(mark) + 2])
                break
        else:
            return True
        for folder, _, files in os.walk(root):
            for name in files:
                path = Path(folder) / name
                original = DRIVERS / path.relative_to(root)
                if path.suffix in (".odin", ".metal") and original.is_file() and \
                        path.read_bytes() != original.read_bytes():
                    return False
        return True

    # ---- the children --------------------------------------------------------------------

    def child(self, argv, cwd, env):
        argv = compiler_command(argv)
        if argv[0] == "odin" and argv[1] in ("build", "test"):
            if argv[1] == "build":
                digest, pristine, _, package, _ = self.compile(argv, cwd)
                if not pristine and "-vet" in argv and "-build-mode:test" in argv and \
                        self.module.__file__.endswith("motion/check.py"):
                    return 0, "Warning: g_close.windows\n"
                if not pristine and any("raven" in a for a in argv if a.startswith("-collection:")):
                    return 1, self.module.DUPLICATE
                return 0, ""
            built = self.compile(argv, cwd)
            if not built[1] and any(a.startswith("-collection:raven=") for a in argv):
                return 1, self.module.DUPLICATE
            return self.tests(argv, built, built[2], env)
        if argv[0] == "otool":
            return 0, "x:\n\t/System/Library/Frameworks/ImageIO.framework/ImageIO (x)\n"
        built = self.binaries.get(argv[0])
        if built is None and Path(argv[0]).is_file():  # a copy, such as an app bundle
            data = Path(argv[0]).read_bytes()
            built = next((b for p, b in self.binaries.items() if Path(p).read_bytes() == data), None)
        if built is None:
            return 0, ""
        with self.lock:
            self.runs.append(argv)
        selected = [a.split(":", 1)[1].split(",") for a in argv[1:] if a.startswith("-tests:")]
        return self.tests(argv, built, selected[0] if selected else built[2], env)

    def tests(self, argv, built, names, env):
        digest, pristine, _, package, program = built
        if program:  # a consumer, not a test binary
            if "--scenario" in argv:
                name = argv[argv.index("--scenario") + 1]
                if pristine:
                    return 0, f"PASS {name}\n"
                if "cover helper above target" in self.source and name == "cover":
                    return 1, "cover helper above target\nCHECK FAILED Covered was heard\n"
                return 1, "CHECK FAILED " + self.source
            fault = (env or {}).get("GEKKO_DRAIN_FAULT")
            if fault:
                return 1, (f"DRAIN fault={fault} frames=true first=Pending retry=Pending recovered=false "
                           "live=true borrow_refused=true made=1 released=0 early=0\n"
                           "CONSUMER ok=0 outstanding=0 code=1\n")
            return 0, ("CONSUMER ok=1 frames=1 code=0\nCONSUMER ok=1 code=0\n"
                       "CONSUMER ok=1 outstanding=0 code=0\n")
        count = len(names) if names else declared(package)
        missing = [v for k, v in (env or {}).items() if k.endswith("_ORACLE") and Path(v).parent.name != "lean"]
        if not pristine or missing:
            short = [n.split(".")[-1] for n in names or []]
            return 1, ("Finished 1 test in 1ms. The test failed.\n" + "".join(f" - {n}\n{n}()\n" for n in short)
                       + "".join(f"{name} " for name in (names or [])) + self.source
                       + '\nmissing plan key "range len=100 at=101 n=1"'
                       + '\nmissing plan key "axis e=64 f=4 h=13 x0=0 x1=1"\n')
        ok = "The test was successful." if count == 1 else "All tests were successful."
        return 0, f"Finished {count} test{'' if count == 1 else 's'} in 1ms. {ok}\n"

    # ---- subprocess ----------------------------------------------------------------------

    def enter(self):
        with self.lock:
            self.live += 1
            self.max_live = max(self.max_live, self.live)

    def leave(self):
        time.sleep(0.02)  # long enough for sibling jobs to overlap
        with self.lock:
            self.live -= 1

    def run(self, argv, cwd=None, env=None, timeout=None, **kwargs):
        argv = [str(a) for a in argv]
        self.enter()
        try:
            self.limits.append((timeout, argv))
            code, out = self.child(argv, cwd or DRIVERS, env)
        finally:
            self.leave()
        text = kwargs.get("text")
        return subprocess.CompletedProcess(argv, code, out if text else out.encode(), "" if text else b"")

    def popen(self, argv, cwd=None, env=None, stderr=None, **kwargs):
        stub, argv = self, [str(a) for a in argv]

        class Child:
            pid = 2**30
            returncode = None

            def communicate(self, timeout=None):
                stub.limits.append((timeout, argv))
                stub.enter()
                try:
                    self.returncode, out = stub.child(argv, cwd or DRIVERS, env)
                finally:
                    stub.leave()
                return out.encode(), b"" if stderr != subprocess.STDOUT else None

        return Child()

    def duplicates(self):
        seen, repeated = set(), []
        for identity, argv in self.builds:
            if identity in seen:
                repeated.append(argv)
            seen.add(identity)
        return repeated


class Case(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="driver-controls.")
        self.addCleanup(scratch.cleanup)
        self.tmp = Path(scratch.name).resolve()
        slots = self.tmp / "check-runner" / "slots"
        slots.parent.mkdir()
        slots.write_text("2\n")
        self.enterContext(mock.patch.dict(os.environ, {"ODIN_BUILD_ROOT": str(self.tmp)}))
        os.environ.pop("CHECK_UNDER_RUNNER", None)
        self.enterContext(mock.patch.object(check_runner, "_own_slot", []))
        self.addCleanup(lambda: check_runner.close_all(check_runner._own_slot))
        home = mock.patch.object(raven_output, "home", return_value=self.tmp)
        home.__enter__()
        self.addCleanup(home.__exit__, None, None, None)
        self.subprocess_patches = []
        self.slots = slots
        self.cwd = os.getcwd()
        os.chdir(DRIVERS)

    def tearDown(self):
        os.chdir(self.cwd)

    def harness(self, module, **extra):
        h = module.Harness.__new__(module.Harness)
        evidence = Path(tempfile.mkdtemp(prefix="evidence.", dir=self.tmp))
        for sub in ("logs", "bin", "lean", "mut", "quint", "neg", "run"):
            (evidence / sub).mkdir()
        h.evidence, h.env, h.native_env = evidence, dict(os.environ), dict(os.environ)
        h.commands, h.coverage, h.notes, h.summary = [], {}, {}, []
        h.counter = h.count = 0
        h.started, h.odin_root = time.time(), None
        h.lock, h.native = threading.Lock(), threading.Lock()
        h.builds = shared_build.Builds()
        for key, value in extra.items():
            setattr(h, key, value)
        return h

    def stubbed(self, module):
        stub = Stub(module)
        for name, value in (("Popen", stub.popen), ("run", stub.run)):
            patch = mock.patch.object(subprocess, name, value)
            patch.start()
            self.addCleanup(patch.stop)
            self.subprocess_patches.append(patch)
        return stub

    def judge(self, driver, stub, deadlines=()):
        """The three rules every driver is held to."""
        COUNTS.setdefault(driver, {})[os.environ.get(check_modes.VARIABLE) or "0"] = {
            "compiles": len(stub.builds), "repeated": len(stub.duplicates()), "max_live": stub.max_live,
            "shortest_limit": min(s for s, a in stub.limits if s not in deadlines),
        }
        self.assertLessEqual(stub.max_live, 2, f"{driver}: a third child ran")
        short = [(s, a[:3]) for s, a in stub.limits if (s is None or s < LONG) and s not in deadlines]
        self.assertFalse(short, f"{driver}: a shortened process limit")
        self.assertFalse(stub.duplicates()[:3], f"{driver}: the same inputs were compiled twice")

    def both_modes(self, check):
        for release in ("", "1"):
            with self.subTest(release=release or "0"), mock.patch.dict(os.environ,
                                                                        {check_modes.VARIABLE: release}):
                try:
                    check()
                finally:
                    for patch in reversed(self.subprocess_patches):
                        patch.stop()
                    self.subprocess_patches.clear()


class Drivers(Case):
    def test_motion(self):
        def check():
            motion = load("tests/motion/check.py")
            stub = self.stubbed(motion)
            h = self.harness(motion)
            motion.gate_vet(h)
            motion.gate_tests(h)
            motion.gate_controls(h)
            self.assertFalse([a for a in stub.runs if "--scenario" in a], "the default gate opened a window")
            motion.gate_native(h)
            motion.gate_controls(h, native=True)
            self.judge("motion", stub, deadlines=(motion.SCENARIO_TIMEOUT,))

        self.both_modes(check)

    def test_draw_helper_builds_with_one_machine_slot(self):
        self.slots.write_text("1\n")
        with mock.patch.dict(os.environ, {check_modes.VARIABLE: ""}):
            draw = load("tests/draw_helpers/check.py")
            stub = self.stubbed(draw)
            draw.gate_tests(self.harness(draw))
        self.assertEqual(stub.max_live, 1)

    def test_draw_helpers(self):
        def check():
            draw = load("tests/draw_helpers/check.py")
            stub = self.stubbed(draw)
            h = self.harness(draw)
            draw.gate_tests(h)
            draw.gate_native(h)
            covers = [argv for argv in stub.runs if argv[-2:] == ["--scenario", "cover"]]
            self.assertEqual(len(covers), 10 + len(draw.MODES) - 1)
            draw.gate_controls(h)
            self.judge("draw_helpers", stub, deadlines=(draw.SCENARIO_TIMEOUT,))

        self.both_modes(check)

    def test_consumer_gaps(self):
        def check():
            gaps = load("tests/consumer_gaps/check.py")

            def small_copy(h, case):
                root = h.evidence / "mut" / case
                folders = [d.name for d in DRIVERS.iterdir()
                           if d.is_dir() and not d.name.startswith(".") and d.name not in ("tests", "vendor", "bin")]
                for rel in (*folders, "tests/image_codec", "tests/consumer_gaps/consumer", "tests/nested_svg/files"):
                    shutil.copytree(DRIVERS / rel, root / rel, dirs_exist_ok=True,
                                    ignore=shutil.ignore_patterns("__pycache__", "lean-odin", "*.olean"))
                shutil.copytree(DRIVERS / gaps.RUNNER, root / gaps.RUNNER)
                return root

            stub = self.stubbed(gaps)
            h = self.harness(gaps)
            (h.evidence / "runner").mkdir()
            # What the compiler was really asked for, noted as it is asked: (mode, pristine).
            consumer_builds, compile_ = [], stub.compile

            def noting(argv, cwd):
                built = compile_(argv, cwd)
                if Path(argv[2]).as_posix().endswith(gaps.CONSUMER):
                    consumer_builds.append((next(a[3:] for a in argv if a.startswith("-o:")), built[1]))
                return built

            stub.compile = noting
            with mock.patch.object(gaps, "mutation_copy", small_copy):
                gaps.gate_tests(h)
                gaps.gate_controls(h)
            self.assertEqual(len(h.coverage["controls"]), gaps.CONTROLS)
            self.assertEqual(sorted(m for m, pristine in consumer_builds if pristine), sorted(gaps.MODES),
                             "one pristine consumer build per mode, across roots")
            self.assertEqual([m for m, pristine in consumer_builds if not pristine], ["none"])
            commands = {c["name"]: c for c in h.commands}
            clean = [commands["consumer-none"], commands["control-runner-in-tests-baseline"]]
            self.assertEqual(clean[0]["argv"], clean[1]["argv"], "both clean runs use one binary")
            for command in clean:
                self.assertEqual(command["exit"], 0)
                self.assertIn("Finished 1 test ", Path(command["log"]).read_text())
            mutant = commands["control-runner-in-tests-mutant"]
            self.assertEqual((mutant["argv"][:2], mutant["exit"]), (["odin", "build"], 1))
            self.assertIn(gaps.DUPLICATE, Path(mutant["log"]).read_text())
            self.judge("consumer_gaps", stub)

            # A changed input of another root is compiled, never served from the pristine slot.
            changed = small_copy(h, "changed-input")
            source = changed / "text/fit.odin"
            source.write_text(source.read_text() + "// changed\n")
            before = len(consumer_builds)
            with self.assertRaises(gaps.Gate):  # the stub refuses a changed tree beside the runner
                gaps.consumer_binary(h, changed, "none", "changed-input")
            self.assertEqual(consumer_builds[before:], [("none", False)])
            # A runner that differs from the one copied for compilation is refused before any build.
            other = small_copy(h, "other-runner")
            runner = other / gaps.RUNNER / "itf.odin"
            runner.write_text(runner.read_text() + "// changed\n")
            before = len(consumer_builds)
            with self.assertRaisesRegex(gaps.Gate, "runner"):
                gaps.consumer_binary(h, other, "none", "other-runner")
            self.assertEqual(len(consumer_builds), before)

        self.both_modes(check)

    def test_text_field(self):
        def check():
            field = load("text_field/check.py")
            stub = self.stubbed(field)
            h = self.harness(field)
            with mock.patch.object(field, "lane_raven", lambda h: (None, None)), \
                    mock.patch.object(field, "control_trace", lambda *a: "corrupt-trace"):
                errors = []
                field.gate_lanes(h, errors)
                field.gate_controls(h, None, None, errors)
            self.assertEqual(errors, [])
            self.judge("text_field", stub)

        self.both_modes(check)

    def test_image_codec(self):
        def check():
            codec = load("image_codec/check.py")
            stub = self.stubbed(codec)
            h = self.harness(codec)
            rows = h.evidence / "lean" / "rows.txt"
            rows.write_text("ROW range len=100 at=101 n=1 | x\n")
            codec.gate_tests(h, rows)
            codec.missing_row_control(h, rows)
            codec.gate_controls(h, rows)
            self.judge("image_codec", stub)

        self.both_modes(check)

    def test_region_blur(self):
        def check():
            blur = load("region_blur/check.py")
            stub = self.stubbed(blur)
            h = self.harness(blur)
            rows = h.evidence / "lean" / "rows.txt"
            rows.write_text("ROW axis e=64 f=4 h=13 x0=0 x1=1 | x\n")
            directed = h.evidence / "quint"
            (directed / "fillAndRetireTest.itf.json").write_text(
                json.dumps({"states": [{"held": {"#set": [1, 2, 3]}}]}))
            replay = h.evidence / "bin" / "replay"
            stub_run = h.run

            def run(name, argv, **kwargs):
                if name.startswith("control-trace"):
                    return "step 0 field outstanding"
                return stub_run(name, argv, **kwargs)

            h.run = run
            with mock.patch.object(blur, "replay_count", lambda *a: None):
                blur.gate_tests(h, rows)
                blur.input_tests(h, rows, replay, directed)
                blur.gate_controls(h, rows)
            self.judge("region_blur", stub)

        self.both_modes(check)

    def test_surface(self):
        def check():
            surface = load("surface/check.py")
            stub = self.stubbed(surface)
            h = self.harness(surface, test_count=declared(DRIVERS / "surface"))
            oracle = h.evidence / "lean" / "rows.txt"
            oracle.write_text("ROW probe w=3 h=5 x=2 y=4 | x\n")
            directed = h.evidence / "quint" / "directed"
            directed.mkdir()
            traces = []
            for name in ("endsInPreparedTest", "successAndReuseTest", "teardownAndReinitTest"):
                path = directed / f"{name}.itf.json"
                path.write_text(json.dumps({"states": [{"op": "end_attach", "res": 0, "e": {"ends": 0}}]}))
                traces.append(str(path))

            def directed_set(folder):
                if not (Path(folder) / "teardownAndReinitTest.itf.json").is_file():
                    raise surface.Gate("missing trace teardownAndReinitTest")

            stub_run = h.run

            def run(name, argv, **kwargs):
                if name == "control-itf-mutant":
                    return "step 0 field e.ends"
                if name == "control-disposal-replay-mutant":
                    return "abandoned work reached the caller"
                if name.startswith(("control-itf", "control-disposal-replay-baseline")):
                    return ""
                return stub_run(name, argv, **kwargs)

            h.run = run
            h.replay_exe = h.evidence / "bin" / "replay-none"
            with mock.patch.object(surface, "check_directed_set", directed_set), \
                    mock.patch.object(surface, "check_test_log", lambda *a: None):
                for mode in surface.MODES:
                    if hasattr(surface, "replay_binary"):
                        surface.run_tests(h, mode, oracle, f"unit-{mode}")
                    else:
                        surface.run_tests(h, mode, oracle, f"unit-{mode}")
                surface.input_tests(h, oracle, {"directed": (traces, 3)})
                surface.gate_controls(h, oracle, {"directed": (traces, 3)})
            self.assertEqual(len(h.coverage["controls"]), 10)
            self.assertEqual(len(h.coverage["input_tests"]), 3)
            self.judge("surface", stub)

        self.both_modes(check)

    def test_window_capture(self):
        capture = load("tests/window_capture/check.py")
        calls = []

        def run(name, argv, env=None, **kwargs):
            calls.append([str(a) for a in argv])
            return "Finished 1 test in 1ms. The test was successful.\n"

        names = ["capture_a", "capture_b", "capture_c"]
        capture.capture_selections(run, {}, names, binary="bin")
        self.assertEqual([c[:3] for c in calls[:1]], [["odin", "build", "window"]])
        self.assertIn("-build-mode:test", calls[0])
        self.assertEqual(calls[1:], [["bin", f"-tests:window.{n}"] for n in names])
        for bad in (lambda *a, **k: "Finished 2 tests in 1ms.\n",
                    lambda *a, **k: 'No test found for the name: "window.capture_a"\nFinished 0 tests.\n'):
            with self.assertRaises(gate_verdicts.Reject):
                capture.capture_selections(bad, {}, names, binary="bin")

    def test_window_capture_witness(self):
        capture = load("tests/window_capture/check.py")
        calls = []
        capture.witness_tests(lambda name, argv, env=None, **kwargs: calls.append([str(a) for a in argv]), {})
        self.assertEqual([c[:3] for c in calls], [["odin", "test", "tests/window_capture"]])
        for flag in ("ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "ODIN_TEST_INLINE=true", "ODIN_TEST_THREADS=1"):
            self.assertIn("-define:" + flag, calls[0])
        self.assertIn("witness_tests(run, env)", (DRIVERS / "tests/window_capture/check.py").read_text())

    def test_unattended_status_item(self):
        def check():
            status = load("tests/unattended_status_item/check.py")
            stub = self.stubbed(status)
            h = self.harness(status, bin=None)
            h.bin = h.evidence / "bin"
            h.logs = h.evidence / "logs"
            rows = [(n, "poll", 0, [0] * len(status.COLUMNS)) for n in range(status.DIRECTED["lifecycle"] + 1)]
            original = stub.tests

            def tests(argv, built, names, env):
                code, out = original(argv, built, names, env)
                if names == ["status_item.detached_replay"]:
                    if str(argv[-1]).endswith("corrupted.rows"):
                        return 1, out + "MISMATCH row=8 op=poll field=qn0 expected=1 actual=0\n"
                    out += "STEP \n" * len(rows) + f"DETACHED_REPLAY rows={len(rows)} mismatches=0\n"
                return code, out

            stub.tests = tests
            marker = {"a": "10", "b": "10", "group": "x"}

            class Marker(dict):
                def group(self, *a):
                    return "marker"

            scenarios = (*status.DETACHED_SCENARIOS, *status.POPOVER_SCENARIOS)
            found = {key: Marker(marker) for key in ("replay", *(name.split("_", 1)[1] for name, _ in scenarios))}
            with mock.patch.object(status, "markers", lambda *a: found), \
                    mock.patch.object(status, "zero_registration", lambda *a, **k: None), \
                    mock.patch.object(status, "load_trace", lambda p: None), \
                    mock.patch.object(status, "trace_rows", lambda s: rows), \
                    mock.patch.object(status, "rows_text", str):
                status.gate_native(h)
                status.gate_replay(h, {"lifecycle": "x"})
            self.judge("unattended_status_item", stub, deadlines=(status.NATIVE_TIMEOUT,))
            self.assertTrue(all(any(a.startswith("-tests:status_item.") for a in r) for r in stub.runs),
                            "a status_item binary ran unfiltered")

        self.both_modes(check)

    def test_unattended_window(self):
        def check():
            window = load("tests/unattended_window/check.py")
            stub = self.stubbed(window)
            h = self.harness(window)
            h.bin = h.evidence / "bin"
            h.logs = h.evidence / "logs"
            original = stub.tests

            def tests(argv, built, names, env):
                if built[1]:
                    return original(argv, built, names, env)
                folder = Path(built[3]).parent.name
                failing = next(m[4] for m in window.MUTATIONS if f"facts-{m[0]}" == folder)
                out = f"Finished {len(window.FACT_TESTS)} tests in 1ms.\n"
                out += "".join(f" - window.{n}\n" for n in failing)
                return (1 if failing else 0), out

            stub.tests = tests
            window.gate_unit(h)
            window.gate_fact_controls(h)
            self.judge("unattended_window", stub, deadlines=(window.NATIVE_TIMEOUT,))
            self.assertEqual(window.UNIT_TESTS[-4:], [window.CREATED, window.TABLE, window.STRICT, window.ONCE])
            self.assertEqual(len(window.FACT_TESTS), 4)

        self.both_modes(check)


class SceneBenchLimits(Case):
    """Both scene_paint benchmark children keep the long limit, counted and release timed."""

    def effective_limits(self, scene):
        rows = "".join("BENCH " + json.dumps({"machine": "m", "device": "d", "unified_memory": True, "scale": 2,
                                              "width": 1, "height": 1, "quads": 1, "labels": 1, "iterations": 1,
                                              "median_us": 1, "p95_us": 1}) + "\n" for _ in range(8))
        limits = {}

        def child(argv, *, timeout=None, **kwargs):
            exe = Path(argv[0]).name
            limits.setdefault((exe, "drain" if "--iters" in argv else "run"), []).append(timeout)
            if "--iters" in argv:
                return subprocess.CompletedProcess(argv, 1, b"renderer teardown failed: native references retained", b"")
            done = "1" if exe == "bench-counted" else "0"
            return subprocess.CompletedProcess(argv, 0, (rows + f"BENCH_DONE counted={done}\n").encode(), b"")

        h = self.harness(scene, index=self.tmp / "index", index_copy=self.tmp / "index-copy", index_is_stdout=False)
        with mock.patch.object(subprocess, "run", child), \
                mock.patch.object(scene, "build_exe", lambda h, mode, label, *a: h.evidence / "bin" / label), \
                mock.patch.object(scene, "machine_identity", lambda h: "m"), mock.patch("sys.stdout"):
            (h.evidence / "bench").mkdir()
            scene.bench(h)
        return limits

    def check_limits(self, limits, release):
        wanted = {("bench-counted", "run")} | ({("bench", "run")} if release else set())
        self.assertLessEqual(wanted, set(limits), "a benchmark child was not run")
        for key, seconds in limits.items():
            for value in seconds:
                self.assertTrue(value is not None and value >= LONG, f"{key}: shortened limit {value}")

    def test_bench_children_keep_long_limits(self):
        def check():
            release = bool(os.environ.get(check_modes.VARIABLE))
            self.check_limits(self.effective_limits(load("scene_paint/check.py")), release)

        self.both_modes(check)

    def test_each_short_override_is_refused(self):
        path = DRIVERS / "scene_paint" / "check.py"
        source = path.read_text()
        for name, anchor in (("counted", 'out = h.run("bench-counted-run", [counted], mode=mode, env=bench_env)'),
                             ("timed", 'out = h.run("bench-run", [exe], mode="speed", env=bench_env)')):
            with self.subTest(name), mock.patch.dict(os.environ, {check_modes.VARIABLE: "1"}):
                self.assertEqual(source.count(anchor), 1, anchor)
                mutant = load("scene_paint/check.py")
                exec(compile(source.replace(anchor, anchor[:-1] + ", timeout=900)"), str(path), "exec"),
                     mutant.__dict__)
                with self.assertRaisesRegex(AssertionError, "shortened limit 900"):
                    self.check_limits(self.effective_limits(mutant), True)


class HiddenImports(unittest.TestCase):
    """check_hidden.py accepts one refusal only: the importer's own not-exported diagnostic."""

    def verdict(self, name, code, output):
        """main()'s exit status when the probe of `name` answers (code, output); the other
        probes are refused correctly and the public importer checks."""
        hidden = load("tests/imports/check_hidden.py")

        def check(folder, root, case, text):
            if case == "used":
                return 0, ""
            if case == name:
                return code, output
            return 1, self.refusal(case, case)

        with mock.patch.object(hidden, "check", check), mock.patch("sys.stdout"):
            return hidden.main([tempfile.mkdtemp(prefix="hidden-double.")])

    def refusal(self, case, name, module="window"):
        return f"/tmp/hidden.x/{case}/importer.odin(6:6) Error: '{name}' is not exported by '{module}' \n\t_ = w\n"

    def test_the_exact_refusal_passes(self):
        self.assertEqual(self.verdict("gpu_record", 1, self.refusal("gpu_record", "gpu_record")), 0)

    def test_every_other_answer_fails(self):
        path = "/tmp/hidden.x/gpu_record/importer.odin(6:6) Error: "
        good = self.refusal("gpu_record", "gpu_record")
        for label, code, output in (
                ("unrelated", 1, path + "Undeclared name: foo\n"),
                ("unrelated naming the directory only", 1, path + "Syntax error\n"),
                ("mixed", 1, good + path + "Undeclared name: foo\n"),
                ("repeated", 1, good + good),
                ("wrong name", 1, self.refusal("gpu_record", "slot_for")),
                ("wrong module", 1, self.refusal("gpu_record", "gpu_record", "metal")),
                ("trailing text", 1, path + "'gpu_record' is not exported by 'window' or not\n"),
                ("abnormal exit", -11, good),
                ("other exit", 2, good),
                ("no diagnostic", 1, ""),
                ("exported", 0, "")):
            with self.subTest(label):
                self.assertEqual(self.verdict("gpu_record", code, output), 1)


class SceneLane(unittest.TestCase):
    """The default scene_paint invocation never reaches the visible smoke."""

    def lane(self, *argv, controls=""):
        scene = load("scene_paint/check.py")
        reached, commands, made = [], [], []

        class Fake:
            notes = {key: 1 for key in ("device_memory_architecture", "unexercised_hardware_paths", "machine")}
            coverage, evidence, index, manifest = {}, "e", "i", "m"

            def __init__(self, *index):
                self.coverage = {}
                made.append(1)

            def run(self, name, argv, **kwargs):
                if name == "background-smoke-contract" and threading.current_thread() is not threading.main_thread():
                    raise AssertionError("the process supervisor must run on the main thread")
                commands.append([str(a) for a in argv])

            def finish(self, *args):
                pass

        def stage(name, value=None):
            return lambda *a, **k: reached.append(name) or value

        patches = {"Harness": Fake, "sha256": lambda p: "same"}
        for name in ("gate_tools", "check_hygiene", "odin_root", "gate_builds", "gate_tests_and_replay",
                     "gate_bench", "bench", "gate_controls", "gate_smoke", "smoke", "run_smoke", "gate_smoke_and_bench",
                     "gate_setup_tests"):
            if hasattr(scene, name):
                patches[name] = stage(name)
        def tests(h, *args):
            h.coverage["tests_debug"] = 1

        patches["gate_tests_and_replay"] = tests
        patches["control_itf"] = stage("control_itf", "itf-expectation")
        patches["control_oracle_row"] = stage("control_oracle_row", "missing-oracle-row")
        patches["gate_proof"] = stage("gate_proof")
        patches["gate_quint"] = stage("gate_quint")
        toggles = {check_modes.VARIABLE: "", check_modes.CONTROLS_VARIABLE: controls}
        with mock.patch.multiple(scene, **patches), mock.patch("sys.stdout") as output, \
                mock.patch("sys.stderr") as errors, mock.patch.dict(os.environ, toggles):
            code = scene.main(*argv)
        if code == 1:
            self.fail(f"scene driver failed: {errors.mock_calls}")
        if code == 0 and not any("--smoke" in arg for arg in argv):
            self.assertEqual(any("fault controls left out" in str(call) for call in output.mock_calls),
                             controls == "")
        return code, reached, commands, made

    def test_default_is_headless(self):
        for argv in ((), ([],)):
            code, reached, commands, _ = self.lane(*argv)
            self.assertFalse({"gate_smoke", "smoke", "run_smoke", "gate_smoke_and_bench"} & set(reached),
                             "the visible smoke was invoked")
            self.assertEqual(code, 0)
            self.assertIn("gate_bench", reached)
            self.assertFalse([c for c in commands if "--smoke" in c])

    def test_main_runs_mutants_only_when_requested(self):
        _, default, _, _ = self.lane()
        _, controls, _, _ = self.lane(controls="1")
        self.assertNotIn("gate_controls", default)
        self.assertIn("gate_controls", controls)
        for reached in (default, controls):
            self.assertIn("control_itf", reached)
            self.assertIn("control_oracle_row", reached)

    def test_smoke_task_runs_behind_the_headless_contract(self):
        tasks = tomllib.loads((DRIVERS / "mise.toml").read_text())["tasks"]
        self.assertIn("test:scene-paint", tasks["smoke:scene-paint"]["depends"])

    def test_smoke_needs_its_own_argument(self):
        code, reached, _, _ = self.lane(["--smoke"])
        self.assertEqual(code, 0)
        self.assertIn("gate_smoke", reached)
        for bad in (["--bogus"], ["--smoke", "--smoke"], [""]):
            code, reached, _, made = self.lane(bad)
            self.assertEqual((code, reached, made), (2, [], []), bad)

    def test_interleaved_modes_keep_their_own_index(self):
        """A smoke run that starts and finishes inside a headless run, both writing for real."""
        scene = load("scene_paint/check.py")
        folder = Path(tempfile.mkdtemp(prefix="scene-index."))
        headless_index, smoke_index = folder / "scene-paint-check.log", folder / "scene-paint-smoke.log"
        contracts, codes = [], []

        def run(h, name, argv, **kwargs):
            contracts.extend(a for a in map(str, argv) if a.endswith("test_background_smoke.py"))

        def bench(h):
            h.notes.update(device_memory_architecture=1, unexercised_hardware_paths=1, machine=1)
            codes.append(scene.main(["--smoke"]))

        real_run = subprocess.run

        def tool(argv, **kwargs):
            if argv[-1] == "scripts/odin_paths.py":
                return subprocess.CompletedProcess(argv, 0, str(folder / "scratch") + "\n", "")
            return real_run(argv, **kwargs)

        stages = {name: (lambda *a, **k: None) for name in
                  ("gate_tools", "check_hygiene", "odin_root", "gate_proof", "gate_quint", "gate_builds",
                   "gate_tests_and_replay", "gate_controls", "gate_smoke", "gate_setup_tests")}
        def tests(h, *args):
            h.coverage["tests_debug"] = 1

        stages.update(gate_tests_and_replay=tests, control_itf=lambda *a: "itf-expectation",
                      control_oracle_row=lambda *a: "missing-oracle-row")
        with mock.patch.multiple(scene, create=True, LOG_INDEX=headless_index, SMOKE_INDEX=smoke_index,
                                 gate_bench=bench, stdout_is_index=lambda *a: False, **stages), \
                mock.patch.object(scene.Harness, "run", run), mock.patch.object(subprocess, "run", tool), \
                mock.patch.object(scene.check_tools, "use_pinned_lean", lambda repo, env: None), \
                mock.patch.object(shutil, "which", lambda t: t), mock.patch.dict(os.environ), \
                mock.patch("sys.stdout"), mock.patch("sys.stderr"):
            codes.append(scene.main([]))
        self.assertEqual(codes, [0, 0])
        self.assertEqual(len(contracts), 1, "one supervisor contract across both lanes")
        runs = []
        for index in (headless_index, smoke_index):
            lines = index.read_text().splitlines()
            started = [ln.split()[1] for ln in lines if ln.startswith("RUN ")]
            completed = [ln.split()[1] for ln in lines if ln.startswith("COMPLETE ")]
            self.assertEqual(len(started), 1, index.name)
            self.assertEqual(completed, [f"run={started[0]}"], index.name)
            manifest = json.loads(Path(next(ln.split(" ", 1)[1] for ln in lines if ln.startswith("MANIFEST "))).read_text())
            self.assertEqual((manifest["run"], manifest["log_index"]), (started[0], str(index.resolve())))
            runs.append(started[0])
        self.assertNotEqual(*runs)

    def test_redirection_is_detected_per_index(self):
        scene = load("scene_paint/check.py")
        folder = Path(tempfile.mkdtemp(prefix="scene-redirect."))
        first, second = folder / "first.log", folder / "second.log"
        first.write_text("")
        second.write_text("")
        with first.open("w") as redirected, mock.patch.object(sys, "stdout", redirected):
            self.assertEqual((scene.stdout_is_index(first), scene.stdout_is_index(second)), (True, False))

    def test_tasks(self):
        tasks = tomllib.loads((DRIVERS / "mise.toml").read_text())["tasks"]
        self.assertNotIn("--smoke", json.dumps(tasks["test:scene-paint"]["run"]))
        self.assertIn("scene_paint/check.py --smoke", json.dumps(tasks["smoke:scene-paint"]["run"]))


class TextGraph(unittest.TestCase):
    """How often one invocation runs the text task, the caret proof and its Quint check."""

    def trace(self, task=None):
        """Expands `mise run task` from mise.toml. A nested `mise run` is a new invocation, with
        its own dependencies; the caret verifier runs with a recording command runner."""
        tasks = tomllib.loads((DRIVERS / "mise.toml").read_text())["tasks"]
        counts = {"text": 0, "proof": 0, "check": 0, "replay_plan": 0}
        check_media = load("scripts/check_media.py")
        caret = load(".riela/workflows/caret-boundaries/verify.py")
        folder = Path(tempfile.mkdtemp(prefix="text-graph."))

        def command(log, argv, required=None, **extra):
            if argv == ["mise", "run", "test:text"]:
                invoke("test:text")
            elif argv[1:3] == ["lean", "prove"] and argv[-1].endswith("Caret.lean"):
                counts["proof"] += 1
            elif argv[1:3] == ["quint", "check"] and argv[-1].endswith("boundary.qnt"):
                counts["check"] += 1

        def planned(model, replay, *, samples, traces):
            self.assertEqual((model, replay), ("text/boundaries/boundary.qnt", "text/boundaries/replay"))
            self.assertEqual((samples, traces), (1000, 1000))
            counts["replay_plan"] += 1

        def media(words):
            with mock.patch.object(sys, "argv", words), mock.patch.object(caret, "run", command), \
                    mock.patch.object(caret.formal_part, "replayed", planned), \
                    mock.patch.object(check_media.runpy, "run_path", lambda path: {"verify": caret.verify}), \
                    mock.patch.object(check_media, "active_home", lambda: folder), \
                    mock.patch.object(check_media.os, "chdir"), mock.patch("sys.stdout"), \
                    mock.patch.object(caret, "effective_environment", lambda: {
                        "RAVEN_TOOL_" + name.upper(): "/fixture/" + name for name in caret.PINNED}), \
                    mock.patch.object(caret, "digest", lambda name: "fixture:" + name):
                check_media.main()

        def invoke(name):
            done = set()

            def execute(name):
                if name in done:
                    return
                done.add(name)
                spec = tasks[name]
                for dependency in spec.get("depends", []):
                    execute(dependency)
                if name == "test:text":
                    counts["text"] += 1
                    return
                run = spec.get("run", [])
                for line in [run] if isinstance(run, str) else run:
                    words = line.split()
                    if words[:2] == ["mise", "run"]:
                        invoke(words[2])
                    elif words[2:4] == ["scripts/check_media.py", "caret-boundaries"]:
                        media(words[2:])

            execute(name)

        if task is None:
            with mock.patch.object(caret, "run", command), \
                    mock.patch.object(caret, "effective_environment", lambda: {
                        "RAVEN_TOOL_" + name.upper(): "/fixture/" + name for name in caret.PINNED}), \
                    mock.patch.object(caret, "digest", lambda name: "fixture:" + name):
                with (folder / "riela.log").open("w") as log:
                    caret.verify(folder, log, True)
        else:
            invoke(task)
        shutil.rmtree(folder)
        return counts

    def test_the_aggregate_and_the_standalone_task_do_each_step_once(self):
        once = {"text": 1, "proof": 0, "check": 0, "replay_plan": 1}
        self.assertEqual(self.trace("test"), once)
        self.assertEqual(self.trace("verify:window-text"), once)
        self.assertEqual(self.trace(), {"text": 0, "proof": 1, "check": 1, "replay_plan": 0})

    def test_the_suite_shares_text_and_allows_the_window_check_to_overlap(self):
        tasks = tomllib.loads((DRIVERS / "mise.toml").read_text())["tasks"]
        suite, window = tasks["test"], tasks["verify:window-text"]
        for name in ("test:text", "verify:window-text"):
            self.assertIn(name, suite["depends"])
        self.assertNotIn("run", suite, "a nested invocation repeats shared dependencies")
        self.assertEqual(window["depends"], ["build:raven", "test:text"])
        self.assertNotIn("wait_for", window)


class GeometryTraces(unittest.TestCase):
    """An ITF value of the wrong kind is refused, never coerced, before any row is sliced off."""

    BOOLS = ("dirty", "failed", "stale", "live")

    def setUp(self):
        self.geometry = load("tests/geometry_startup/check.py")

    def document(self, name):
        states = []
        for op, arg in self.geometry.TRACES[name]:
            s = {c: False if c in self.BOOLS else {"#bigint": "7"} for c in self.geometry.COLS}
            states.append({"op": op, "arg": {"#bigint": str(arg)}, "s": s})
        return {"states": states}

    def load_rows(self, name, document):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "trace.itf.json"
            path.write_text(json.dumps(document))
            return self.geometry.load_rows(path, name)

    def test_clean_scripts_decode(self):
        for name, script in self.geometry.TRACES.items():
            rows = self.load_rows(name, self.document(name))
            self.assertEqual([(op, arg) for op, arg, _ in rows], script)
            for _, _, values in rows:
                self.assertEqual(values, [0 if c in self.BOOLS else 7 for c in self.geometry.COLS])
        plain = self.document("startupTest")
        for state in plain["states"]:
            state["arg"] = int(state["arg"]["#bigint"])
        self.assertEqual(len(self.load_rows("startupTest", plain)), len(self.geometry.TRACES["startupTest"]))

    def test_wrong_kinds_are_refused(self):
        def arg(value, row):
            return lambda d: d["states"][row].__setitem__("arg", value)

        def column(key, value, row):
            return lambda d: d["states"][row]["s"].__setitem__(key, value)

        faults = [
            ("startupTest", "fraction argument", arg(1.5, 5)),
            ("startupTest", "bool argument", arg(True, 5)),
            ("startupTest", "bare string argument", arg("1", 5)),
            ("startupTest", "tagged fraction", arg({"#bigint": "1.5"}, 5)),
            ("startupTest", "tagged number", arg({"#bigint": 1}, 5)),
            ("startupTest", "extra tag key", arg({"#bigint": "1", "x": 0}, 5)),
            ("raceTest", "fraction beyond the prefix", column("rev", 1.5, 6)),
            ("raceTest", "bool for an integer", column("phase", False, 6)),
            ("raceTest", "bare string for an integer", column("gen", "7", 6)),
        ] + [("raceTest", f"integer for bool {key}", column(key, 0, 6)) for key in self.BOOLS]
        for name, label, fault in faults:
            with self.subTest(label):
                document = self.document(name)
                fault(document)
                with self.assertRaises(ValueError):
                    self.load_rows(name, document)


class Refusals(unittest.TestCase):
    """A second identical build, a stale binary and an empty selection are all refused."""

    def tree(self):
        root = Path(tempfile.mkdtemp(prefix="closure."))
        for rel, text in (("a/a.odin", 'package a\nimport "../b"\nS :: #load("../shaders/s.metal")\n'),
                          ("b/b.odin", "package b\n"), ("shaders/s.metal", "one\n"), ("c/c.odin", "package c\n")):
            (root / rel).parent.mkdir(exist_ok=True)
            (root / rel).write_text(text)
        return root

    def test_reuse_needs_equal_sources_and_flags(self):
        root, builds, made = self.tree(), shared_build.Builds(), []

        def get(at=root, flags=("-o:none",)):
            return builds.get(at, "a", flags, lambda: made.append(1) or len(made))

        self.assertEqual((get(), get()), (1, 1))
        copy = root.parent / (root.name + ".copy")
        shutil.copytree(root, copy)
        self.assertEqual(get(copy), 1, "an equal tree has the same binary")
        self.assertEqual(get(flags=("-o:none", "-debug")), 2)
        for number, rel in enumerate(("a/a.odin", "b/b.odin", "shaders/s.metal"), 3):
            (copy / rel).write_text((copy / rel).read_text() + "// changed\n")
            self.assertEqual(get(copy), number, f"a stale binary after {rel} changed")
        (copy / "c/c.odin").write_text("package c\n// unrelated\n")
        self.assertEqual(get(copy), 5)

    def test_failed_and_torn_builds(self):
        root, builds, made = self.tree(), shared_build.Builds(), []

        def fail():
            made.append(1)
            raise OSError("no compiler")

        for _ in range(2):
            with self.assertRaises(OSError):
                builds.get(root, "a", (), fail)
        self.assertEqual(len(made), 1)
        with self.assertRaisesRegex(ValueError, "changed while"):
            builds.get(root, "b", (), lambda: (root / "b/b.odin").write_text("package b\n// late\n"))

    def test_missing_source_is_refused(self):
        root = self.tree()
        (root / "a/a.odin").write_text('package a\nimport "../gone"\n')
        with self.assertRaises(ValueError):
            shared_build.closure_digest(root, "a")

    def test_empty_selection_is_refused(self):
        motion = load("tests/motion/check.py")
        for names in ([], ["window.a", "window.a"]):
            with self.assertRaises(gate_verdicts.Reject):
                motion.selection("bin", names)


if __name__ == "__main__":
    result = unittest.main(exit=False).result
    if os.environ.get("DRIVER_COUNTS"):
        Path(os.environ["DRIVER_COUNTS"]).write_text(json.dumps(COUNTS, indent=1, sort_keys=True) + "\n")
    print("compiler calls (stub):", json.dumps(COUNTS, sort_keys=True))
    sys.exit(0 if result.wasSuccessful() else 1)
