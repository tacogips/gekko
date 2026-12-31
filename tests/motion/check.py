#!/usr/bin/env python3
"""Fail-closed gate for the frame clock, reduce-motion setting and visibility sample.

`mise run verify:motion` shows no window. Gates in order, stopping at the first failure:
tools; source hygiene; vet output of the window test binary and the example; the frame clock
and setting tests and the judgement of the stall (-o:none, -o:speed, -vet, bad memory fails,
one test thread); the selected window cases (adapter binding, backdrop release, fake
completion, retained owner); mutation controls on private copies; unchanged sources.

`mise run smoke:motion` (check.py --smoke, holds the screen) runs the native scenarios of the
example on a window that never activates the application, one process at a time in each
selected mode, and the three controls only a window can judge.

A failed step is never retried. Evidence (logs, binaries, mutation copies, manifest.json)
stays in a unique `motion-check.*` directory under Raven home. Nothing here writes to git or edits
sources. The system reduce-motion setting is never written.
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
import odin_build
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
CONSUMER = "tests/motion/consumer"
MODES = check_modes.modes()
SCENARIOS = ("frames", "hidden", "idle", "move", "setting")
SCENARIO_TIMEOUT = 20
TEST_FILES = ("window/frame_clock_test.odin", "window/motion_test.odin")
TEST_COUNT = 8
STALL_FILES = ("tests/motion/consumer/stall_test.odin",)
STALL_COUNT = 2
# Window cases run by name from the same window test binary; none opens a window.
CASES = tuple("window." + name for name in (
    "normal_class_binds_one_to_one_and_detached_is_inert",
    "class_collisions_and_incomplete_installers_are_rejected_unregistered",
    "text_client_class_has_exactly_one_key_down_dispatch",
    "backdrop_fake_per_token_view_failure_independent_counts",
    "backdrop_verify3_darwin_token_stack_remove_and_overflow",
    "backdrop_detached_content_is_released_once",
    "fake_completion_needs_a_fake_backend",
    "immediate_completion_during_commit_is_accounted",
    "two_out_of_order_completions_settle_only_when_both_finish",
    "drain_timeout_is_sticky_and_late_completion_is_safe",
    "retained_stale_handle_across_reuse_and_nested_admission",
    "retained_budget_zero_pending_until_late_completion",
    "retained_independent_combined_hook_ledger_order",
    "finalize_ordinary_slot_failures",
    "finalize_resident_slot_failures",
    "finalize_retained_slot_failures",
))
NO_IMPORTS = ("window/frame_clock.odin", "window/reduce_motion.odin")
PRODUCTION = NO_IMPORTS + ("window/frame_clock_darwin.odin", "window/reduce_motion_darwin.odin")
NATIVE_COPY = ("window", "metal", "gpu", "tests")
SUFFIXES = (".odin", ".metal", ".py")
PINNED = ("window", "metal", "gpu", "tests/motion", "tests/screen_diagnostics")
SKIP_MOVE = "SKIP move: one display"


class Gate(Exception):
    pass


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
        self.evidence = raven_output.fresh("motion-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
                        MTL_DEBUG_LAYER="1")
        for sub in ("logs", "bin", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.builds = shared_build.Builds()
        self.lock = threading.Lock()
        self.native = threading.Lock()  # one native window process at a time

    def run(self, name, argv, timeout=shared_build.CHILD_SECONDS):
        """Runs one child in its own process group. Returns (exit, output); 124 is a timeout."""
        with self.lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        child = subprocess.Popen(argv, cwd=REPO, env=self.env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, start_new_session=True)
        try:
            out, err = child.communicate(timeout=timeout)
            rc = child.returncode
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            out, err = child.communicate()
            rc = 124
        except BaseException:
            os.killpg(child.pid, signal.SIGKILL)
            child.communicate()
            raise
        out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        log.write_text("$ " + " ".join(argv) + "\n" + out + err + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc})
        return rc, out + err

    def ok(self, name, argv, timeout=shared_build.CHILD_SECONDS):
        argv = odin_build.shared(argv, REPO)
        rc, out = self.run(name, argv, timeout=timeout)
        if rc != 0:
            raise Gate(f"{name}: exit {rc}, see {self.evidence / 'logs'}")
        return out

    def finish(self, error):
        manifest = {"overall_exit": 0 if error is None else 1, "error": error, "started": self.started,
                    "evidence": str(self.evidence), "coverage": self.coverage, "commands": self.commands}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


def parallel(jobs):
    return check_runner.parallel([(str(index), job) for index, job in enumerate(jobs)])


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    if shutil.which("odin") is None:
        raise Gate("missing tool: odin")
    version = h.ok("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")


def gate_hygiene(h):
    for rel in NO_IMPORTS:
        if re.search(r"(?m)^\s*(foreign\s+)?import\b", code_of(REPO / rel)):
            raise Gate(f"{rel} must import nothing")
    if re.search(r"AppKit|core:sys/darwin|objc_send", code_of(REPO / CONSUMER / "main.odin")):
        raise Gate("the example's main.odin must use the public API only")
    for rel in PRODUCTION:
        if re.search(r"NSTimer|CVDisplayLink", code_of(REPO / rel)):
            raise Gate(f"{rel} uses a timer or CVDisplayLink")


def window_binary(h, root, label, flags):
    """(executable, exit, output) of the window test binary of `root`, built once per sources
    and flags, so the vet gate, the tests and the cases share it."""
    flags = ["-build-mode:test", *flags, "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]

    def build():
        exe = h.evidence / "bin" / label
        rc, out = h.run(f"{label}-build", ["odin", "build", root / "window", *flags, f"-out:{exe}"])
        return exe, rc, out

    return h.builds.get(root, "window", flags, build)


def gate_vet(h):
    """Consumers treat warnings as failures. The warning appears only in a test binary."""
    results = [window_binary(h, REPO, "test-none", ["-vet", "-o:none"])[1:],
               h.run("vet-consumer", ["odin", "build", REPO / CONSUMER, "-vet",
                                      f"-out:{h.evidence / 'bin' / 'vet-consumer'}"])]
    for rc, out in results:
        if rc != 0 or "Warning:" in out:
            raise Gate(f"vet: exit {rc} or a warning, see {h.evidence / 'logs'}")


def test_names(files, package="window"):
    names = []
    for rel in files:
        text = (REPO / rel).read_text()
        found = re.findall(r"(?m)^@\(test\)\n(\w+)\s*::", text)
        if not found or len(found) != len(re.findall(r"(?m)^@\(test\)", text)):
            raise Gate(f"could not list the tests of {rel}")
        names += [f"{package}.{n}" for n in found]
    return names


def build_test(h, root, label, flags, package="window"):
    """The test binary of `package` under `root`; a failed build stops the gate."""
    if package == "window":
        exe, rc, _ = window_binary(h, root, label, flags)
    else:
        flags = ["-build-mode:test", *flags, "-define:ODIN_TEST_THREADS=1",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]

        def build():
            exe = h.evidence / "bin" / label
            rc, out = h.run(f"{label}-build", ["odin", "build", root / package, *flags, f"-out:{exe}"])
            return exe, rc, out

        exe, rc, _ = h.builds.get(root, package, flags, build)
    if rc != 0:
        raise Gate(f"{label}: exit {rc}, see {h.evidence / 'logs'}")
    return exe


def selection(exe, selected):
    """argv that runs exactly the qualified `selected` tests; an empty selection is refused."""
    package = selected[0].split(".", 1)[0] if selected else ""
    names = [n.split(".", 1)[1] for n in selected]
    return gate_verdicts.selection_argv(exe, package, names), names


def run_test(h, exe, label, selected):
    argv, names = selection(exe, selected)
    out = h.ok(f"{label}-run", argv)
    gate_verdicts.tests_ran(out, names)
    if not re.search(r"(All tests were|The test was) successful\.", out):
        raise Gate(f"{label}: expected {len(names)} passing tests")
    if re.search(r"(?i)memory leak|bad free|incorrect free|skipp", out):
        raise Gate(f"{label}: memory or skip diagnostics")


def gate_tests(h):
    names = test_names(TEST_FILES)
    stall = test_names(STALL_FILES, "main")
    if len(names) != TEST_COUNT or len(stall) != STALL_COUNT:
        raise Gate(f"expected {TEST_COUNT} and {STALL_COUNT} tests, found {len(names)} and {len(stall)}")

    def one(mode):
        label = f"test-{mode}"
        exe = build_test(h, REPO, label, ["-vet", f"-o:{mode}"])
        run_test(h, exe, label, names)
        run_test(h, exe, f"cases-{mode}", list(CASES))
        exe = build_test(h, REPO, f"stall-{mode}", ["-vet", f"-o:{mode}"], CONSUMER)
        run_test(h, exe, f"stall-{mode}", stall)

    parallel([lambda m=m: one(m) for m in MODES])
    h.coverage["tests"] = len(names) + len(stall)
    h.coverage["cases"] = len(CASES)


def build_example(h, root, mode, label):
    flags = ["-vet", f"-o:{mode}", "-define:MOTION_NATIVE_TEST_HOOKS=true"]

    def build():
        exe = h.evidence / "bin" / label
        h.ok(f"{label}-build", ["odin", "build", root / CONSUMER, *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, CONSUMER, flags, build)


def scenario(h, label, exe, name):
    """Returns (verdict, exit, output); verdict is "PASS", "SKIP" or None."""
    with h.native, check_runner.exclusive("screen"):
        rc, out = h.run(label, [exe, "--scenario", name], timeout=SCENARIO_TIMEOUT)
    final = [line for line in out.splitlines() if line.startswith(("PASS ", "SKIP ", "CHECK FAILED"))]
    verdict = None
    if rc == 0 and final == [f"PASS {name}"]:
        verdict = "PASS"
    elif rc == 0 and name == "move" and final == [SKIP_MOVE]:
        verdict = "SKIP"
    return verdict, rc, out


def gate_native(h):
    exes = parallel([lambda m=m: build_example(h, REPO, m, f"consumer-{m}") for m in MODES])
    moved = True
    for mode, exe in zip(MODES, exes):
        for name in SCENARIOS:
            verdict, rc, out = scenario(h, f"native-{mode}-{name}", exe, name)
            if verdict is None:
                heard = [line for line in out.splitlines() if line.startswith("CHECK FAILED")]
                raise Gate(f"native {mode} {name}: exit {rc} without a passing final line: {heard[:3]}")
            moved &= verdict != "SKIP"
    h.coverage["scenarios"] = {mode: len(SCENARIOS) for mode in MODES}
    h.coverage["display_move"] = moved


# name: (file, anchor, replacement, what must fail)
# A string is a test (window.* of the window binary, main.* of the example); a pair is a native
# scenario and the check it must report; None is the vet gate. Pairs run in the smoke only.
CONTROLS = {
    "end-ignored": ("window/frame_clock.odin", "if !more && !c.again && c.phase == .Running {", "if false {",
                    "window.clock_sequences"),
    "restart-lost": ("window/frame_clock.odin", "!c.again && ", "", "window.clock_sequences"),
    "hidden-tick": ("window/frame_clock.odin", "window_frame_clock_sync(w)\n\tc := &w.clock\n\tif !c.on",
                    "c := &w.clock\n\tif !c.on", "window.clock_sequences"),
    "after-stop": ("window/session.odin",
                   "\twindow_frame_clock_end(w) // before native teardown: no tick after stop\n", "",
                   "window.clock_sequences"),
    "gap-counted": ("window/frame_clock.odin", "\tc.stamped = false\n", "", "window.clock_sequences"),
    "slot-skipped": ("window/session.odin", "[?]Slot{.Timer, .Delegates, .View, .Block, .Renderer}",
                     "[?]Slot{.Timer, .View, .Block, .Renderer}", "window.finalize_ordinary_slot_failures"),
    "uncapped": ("window/frame_clock.odin", "min(raw, MAX_STEP_US)", "raw", "window.clock_step_table"),
    "stall-uncapped": ("window/frame_clock.odin", "min(raw, MAX_STEP_US)", "raw",
                       "main.stall_is_judged_at_every_refresh_rate"),
    "time-back": ("window/frame_clock.odin", "max(now_us, c.last_us) if c.stamped else now_us", "now_us",
                  "window.clock_step_table"),
    "told-again": ("window/reduce_motion.odin", "if now == w.motion.reduced {", "if false {",
                   "window.motion_setting"),
    "nested": ("window/reduce_motion.odin", "w.depth != 0 || ", "", "window.motion_setting"),
    "mode-literal": ("window/frame_clock_darwin.odin", "loop, NS.RunLoopCommonModes)",
                     'loop, NS.AT("kCFRunLoopCommonModes"))', ("frames", "only 0 ticks")),
    "link-kept": ("window/frame_clock_darwin.odin", '\t\t\tintrinsics.objc_send(nil, link, "invalidate")\n', "",
                  ("idle", "the link advanced")),
    "no-observer": ("window/backend.odin", "\t\t\tak_motion_observe(w, true)\n", "",
                    ("setting", "after the notification: 0 calls")),
    "vet-warning": ("window/close_request.odin", "(^Window)(rawptr(w))", "w", None),
}


def copy_tree(h, name, copied):
    """Real copies of the named top level directories beside links to all the others."""
    root = h.evidence / "mut" / name
    root.mkdir()
    for d in sorted(REPO.iterdir()):
        if not d.is_dir() or d.name.startswith("."):
            continue
        if d.name in copied:
            shutil.copytree(d, root / d.name, ignore=shutil.ignore_patterns("__pycache__", "*.log"))
        else:
            (root / d.name).symlink_to(d)
    return root


def mutate(root, name, rel, old, new):
    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"control {name}: anchor occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def control(h, name):
    rel, old, new, target = CONTROLS[name]
    label = f"control-{name}"
    if target is None:
        root = copy_tree(h, name, ("window",))
        _, rc, out = window_binary(h, root, f"{label}-baseline", ["-vet", "-o:none"])
        if rc != 0 or "Warning:" in out:
            raise Gate(f"control {name}: the unchanged copy failed")
        mutate(root, name, rel, old, new)
        _, rc, out = window_binary(h, root, f"{label}-mutant", ["-vet", "-o:none"])
        if rc != 0 or not any("Warning:" in line for line in out.splitlines()) or "g_close.windows" not in out:
            raise Gate(f"control {name}: the build must warn about g_close.windows, exit {rc}")
    elif isinstance(target, tuple):
        scene, expected = target
        root = copy_tree(h, name, NATIVE_COPY)
        exe = build_example(h, root, "none", f"{label}-baseline")
        if scenario(h, f"{label}-baseline-run", exe, scene)[0] != "PASS":
            raise Gate(f"control {name}: the unchanged copy failed")
        mutate(root, name, rel, old, new)
        exe = build_example(h, root, "none", f"{label}-mutant")
        verdict, rc, out = scenario(h, f"{label}-mutant-run", exe, scene)
        if verdict is not None or rc != 1 or expected not in out:
            raise Gate(f"control {name}: {scene} must fail with {expected!r}, exit {rc}")
    else:
        in_example = target.startswith("main.")
        root = copy_tree(h, name, NATIVE_COPY if in_example else ("window",))
        package = CONSUMER if in_example else "window"
        base = build_test(h, root, f"{label}-baseline", ["-o:none"], package)
        run_test(h, base, f"{label}-baseline", [target])
        mutate(root, name, rel, old, new)
        # The build must succeed, so the failure below comes from behavior.
        mutant = build_test(h, root, f"{label}-mutant", ["-o:none"], package)
        rc, out = h.run(f"{label}-mutant-run", selection(mutant, [target])[0])
        short = target.split(".", 1)[1]
        if rc == 0 or not re.search(r"Finished 1 test\b.*The test failed", out) or short not in out:
            raise Gate(f"control {name}: {target} must fail, exit {rc}")
    return name


def gate_controls(h, native=False):
    """The controls a window must judge run in the smoke; all others run headless."""
    chosen = [n for n, c in CONTROLS.items() if isinstance(c[3], tuple) == native]
    done = parallel([lambda n=n: control(h, n) for n in chosen])
    h.coverage["controls"] = done
    expected = 3 if native else 12
    if len(done) != expected:
        raise Gate(f"expected {expected} controls, ran {len(done)}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in PINNED:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(set(files))}


HEADLESS = (("tools", gate_tools), ("hygiene", gate_hygiene), ("vet", gate_vet),
            ("tests", gate_tests))
SMOKE = (("tools", gate_tools), ("hygiene", gate_hygiene), ("native scenarios", gate_native))


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv not in ([], ["--smoke"]):
        print("usage: check.py [--smoke]", file=sys.stderr)
        return 2
    smoke = argv == ["--smoke"]
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        for label, gate in SMOKE if smoke else HEADLESS:
            gate(h)
            print(f"ok {label}", flush=True)
        anchors = [fault_controls.Anchor(name, rel, old)
                   for name, (rel, old, _, target) in CONTROLS.items()
                   if isinstance(target, tuple) == smoke]
        task = "smoke:motion" if smoke else "verify:motion"
        real = sum(h.coverage["scenarios"].values()) if smoke else h.coverage["tests"]
        fault_controls.gate(task, real, anchors, lambda: gate_controls(h, native=smoke), root=REPO)
        if pinned_sources() != pinned:
            raise Gate("tracked sources changed while the gate ran")
        h.coverage["pinned_sources"] = len(pinned)
        if smoke and not h.coverage["display_move"]:
            print(SKIP_MOVE + " (not exercised)", flush=True)
    except Gate as e:
        error = str(e)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
    finally:
        if h is not None:
            h.finish(error)
            print(f"manifest: {h.evidence / 'manifest.json'}")
    name = "MOTION SMOKE" if smoke else "MOTION CHECK"
    print(f"{name} PASS" if error is None else f"{name} FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
