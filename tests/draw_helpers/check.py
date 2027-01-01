#!/usr/bin/env python3
"""Fail-closed gate for the drawing and window helpers (run: mise run verify:draw-helpers).

Gates in order, stopping at the first failure: tools; source hygiene; key names against the
SDK header; the Lean proof; the new tests (-o:none, -o:speed, -vet, bad memory fails, one
test thread); the native scenarios of the example on a window that never activates the
application, one process at a time in each selected mode; mutation controls on private copies;
unchanged sources. A failed step is never retried.

Evidence (logs, binaries, mutation copies, manifest.json) stays in a unique
`draw-helpers-check.*` directory under Raven home. Nothing here writes to git or edits sources.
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
CONSUMER = "tests/draw_helpers/consumer"
MODES = check_modes.modes()
SCENARIOS = ("visibility", "cover", "rows")
COVER_RUNS = 10
SCENARIO_TIMEOUT = 20
LEAN = "ui/Areas.lean"
THEOREMS = ("meet_exact", "empty_iff", "cover", "disjoint")
EVENTS = ("System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/"
          "HIToolbox.framework/Versions/A/Headers/Events.h")
# package directory: test files whose tests are run
TESTS = {
    "ui": ("ui/areas_test.odin",),
    "shapes": ("shapes/panel_test.odin",),
    "window": ("window/visibility_test.odin", "window/keys_test.odin"),
    "accessibility": ("accessibility/validation_test.odin", "accessibility/roles_test.odin"),
    "gputest": ("gputest/image_test.odin",),
}
# What the mutation copies hold as real directories: the native control builds the example
# against the changed window package, so everything that imports it is copied too.
NATIVE_COPY = ("window", "metal", "gpu", "popup", "shapes", "accessibility", "tests")
SUFFIXES = (".odin", ".metal", ".py", ".lean", ".qnt")
PINNED = ("ui", "shapes", "window", "accessibility", "gputest", "popup", "gpu", "metal", "tests/draw_helpers", "tests/screen_diagnostics")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def code_of(path):
    """Source text without line comments."""
    return re.sub(r"(?m)//.*$", "", Path(path).read_text())


def imports_of(path):
    return re.findall(r'(?m)^\s*import\s+(?:\w+\s+)?"([^"]+)"', code_of(path))


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("draw-helpers-check.")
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
        argv = odin_build.shared(argv, REPO)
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
        out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        log.write_text("$ " + " ".join(argv) + "\n" + out + err + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc})
        return rc, out + err

    def ok(self, name, argv, timeout=shared_build.CHILD_SECONDS):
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
    for tool in ("odin", "lean", "xcrun"):
        if shutil.which(tool) is None:
            raise Gate(f"missing tool: {tool}")
    version = h.ok("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")


def gate_hygiene(h):
    wanted = {
        "ui/areas.odin": ["base:intrinsics"],
        "window/visibility.odin": [],
        "window/keys.odin": [],
        "gputest/image.odin": ["core:fmt", "core:math", "../gpu"],
    }
    for rel, allowed in wanted.items():
        found = imports_of(REPO / rel)
        if sorted(found) != sorted(allowed):
            raise Gate(f"{rel} imports {found}, expected {allowed}")
    if re.search(r"AppKit|core:sys/darwin|objc_send", code_of(REPO / CONSUMER / "main.odin")):
        raise Gate("the example's main.odin must use the public API only")


def sdk_name(name):
    name = name.replace("ANSI_", "")
    name = re.sub(r"^(\w+?)Arrow$", r"\1", name)
    return re.sub(r"(?<=[a-z])(?=[A-Z0-9])", "_", name).upper()


def gate_keys(h):
    sdk = h.ok("sdk-path", ["xcrun", "--show-sdk-path"]).strip().splitlines()[-1]
    header = Path(sdk) / EVENTS
    if not header.is_file():
        raise Gate(f"missing SDK header {header}")
    apple = {sdk_name(n): int(v, 16) for n, v in
             re.findall(r"\bkVK_(\w+)\s*=\s*0x([0-9A-Fa-f]+)", header.read_text(errors="replace"))}
    ours = [(n, int(v, 16)) for n, v in
            re.findall(r"(?m)^KEY_(\w+)\s*::\s*0x([0-9A-Fa-f]+)\s*$", code_of(REPO / "window/keys.odin"))]
    if len(apple) != 120 or len(ours) != 120 or len(dict(ours)) != 120:
        raise Gate(f"expected 120 key codes, header {len(apple)}, window/keys.odin {len(ours)}")
    if dict(ours) != apple:
        diff = sorted(set(dict(ours).items()) ^ set(apple.items()))
        raise Gate(f"window/keys.odin differs from the SDK header: {diff[:6]}")
    listed = re.findall(r"\bKEY_(\w+),", code_of(REPO / "window/keys_test.odin"))
    if sorted(listed) != sorted(dict(ours)):
        raise Gate("window/keys_test.odin does not list every key code exactly once")
    h.coverage["key_codes"] = len(ours)


def gate_lean(h):
    print(f"proofs of {LEAN}: verify:formal", flush=True)
    text = (REPO / LEAN).read_text()
    for name in THEOREMS:
        if not re.search(rf"(?m)^theorem {name}\b", text):
            raise Gate(f"{LEAN}: theorem {name} is missing")
    if re.search(r"\b(sorry|axiom|native_decide)\b", text):
        raise Gate(f"{LEAN}: forbidden proof escape")


def test_names(files):
    names = []
    for rel in files:
        text = (REPO / rel).read_text()
        package = re.search(r"(?m)^package (\w+)", text).group(1)
        found = re.findall(r"(?m)^@\(test\)\n(\w+)\s*::", text)
        if not found or len(found) != len(re.findall(r"(?m)^@\(test\)", text)):
            raise Gate(f"could not list the tests of {rel}")
        names += [f"{package}.{n}" for n in found]
    return names


def build_test(h, root, package, label, flags):
    """The test binary of one package; equal sources and flags share one build."""
    flags = ["-build-mode:test", *flags, "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]

    def build():
        exe = h.evidence / "bin" / label
        h.ok(f"{label}-build", ["odin", "build", root / package, *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, package, flags, build)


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
    def one(package, mode):
        names = test_names(TESTS[package])
        label = f"test-{package}-{mode}"
        exe = build_test(h, REPO, package, label, ["-vet", f"-o:{mode}"])
        run_test(h, exe, label, names)
        return len(names)

    jobs = [lambda p=p, m=m: one(p, m) for p in TESTS for m in MODES]
    counts = parallel(jobs)
    h.coverage["tests"] = sum(counts) // len(MODES)


def build_example(h, root, mode, label):
    flags = ["-vet", f"-o:{mode}", "-define:AX_TEST_POSTS=true"]

    def build():
        exe = h.evidence / "bin" / label
        h.ok(f"{label}-build", ["odin", "build", root / CONSUMER, *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, CONSUMER, flags, build)


def scenario(h, label, exe, name):
    """Returns (passed, exit, output). Passing needs exit 0 and the final PASS line."""
    with h.native, check_runner.exclusive("screen"):
        rc, out = h.run(label, [exe, "--scenario", name], timeout=SCENARIO_TIMEOUT)
    passed = [line for line in out.splitlines() if line.startswith(("PASS ", "CHECK FAILED"))]
    return rc == 0 and passed == [f"PASS {name}"], rc, out


def gate_native(h):
    counts = {}
    for mode in MODES:
        exe = build_example(h, REPO, mode, f"consumer-{mode}")
        count = 0
        for name in SCENARIOS:
            runs = COVER_RUNS if name == "cover" and mode == "none" else 1
            for run in range(1, runs + 1):
                label = f"native-{mode}-{name}"
                if runs > 1:
                    label += f"-{run:02d}"
                passed, rc, out = scenario(h, label, exe, name)
                if not passed:
                    heard = [line for line in out.splitlines() if line.startswith("CHECK FAILED")]
                    raise Gate(f"{label}: exit {rc} without a passing final line: {heard[:3]}")
                count += 1
        counts[mode] = count
    h.coverage["scenarios"] = counts


# name: (package, file, anchor, replacement, named test or None for the native scenario)
CONTROLS = {
    "closed-edge": ("ui", "ui/areas.odin", "px < e[2]", "px <= e[2]", "ui.areas_rules"),
    "lost-strip": ("ui", "ui/areas.odin", ", {h[2], h[1], c[2], h[3]}}", ", {}}", "ui.areas_partition"),
    "empty-dropped": ("ui", "ui/areas.odin", "if !edges_some(a) || !edges_some(b) {return}", "", "ui.areas_rules"),
    "segment-parallel": ("ui", "ui/areas.odin", "{return 0, 0, false}\n\t\t\tcontinue", "{}\n\t\t\tcontinue",
                         "ui.areas_segment"),
    "shadow-under": ("shapes", "shapes/shapes.metal", " * (1.0 - clamp(0.5 - panel, 0.0, 1.0))", "",
                     "gekko_shapes.panel_pixels"),
    "border-half": ("shapes", "shapes/panel.odin", "max(snap(p.border, scale), 1)", "max(f32(p.border), 1)",
                    "gekko_shapes.panel_pixels"),
    "covered-at-once": ("window", "window/visibility.odin", "if !w.vis.covered {", "if false {",
                        "window.visibility_sequences"),
    "repeat": ("window", "window/visibility.odin", "if now == w.vis.told || ", "if ",
               "window.visibility_sequences"),
    "after-stop": ("window", "window/visibility.odin", " || !deliverable(w) {", " {",
                   "window.visibility_sequences"),
    "hidden-native": ("window", "window/visibility_darwin.odin",
                      '!intrinsics.objc_send(bool, win, "isVisible") || ', "", None),
    "ordinary-level": ("tests", f"{CONSUMER}/driver.odin",
                       "native->setLevel(AK.FloatingWindowLevel)", "native->setLevel(AK.NormalWindowLevel)", None),
    "rows-selected": ("accessibility", "accessibility/element_darwin.odin",
                      "s.bridge != nil && s.box.selected", "s.bridge != nil && s.box.selected && false",
                      "accessibility.row_roles_on_native_elements"),
    "tolerance": ("gputest", "gputest/image.odin", "if e <= tolerance {continue}", "if e <= 255 {continue}",
                  "gputest.image_round_trip"),
    "bgra": ("gputest", "gputest/image.odin", "bytes[i], bytes[i + 2] = bytes[i + 2], bytes[i]", "_ = i",
             "gputest.image_round_trip"),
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
    package, rel, old, new, test = CONTROLS[name]
    label = f"control-{name}"
    if test is None:
        root = copy_tree(h, name, NATIVE_COPY)
        exe = build_example(h, root, "none", f"{label}-baseline")
        scenario_name = "cover" if name == "ordinary-level" else "visibility"
        if not scenario(h, f"{label}-baseline-run", exe, scenario_name)[0]:
            raise Gate(f"control {name}: the unchanged copy failed")
        mutate(root, name, rel, old, new)
        exe = build_example(h, root, "none", f"{label}-mutant")
        passed, rc, out = scenario(h, f"{label}-mutant-run", exe, scenario_name)
        if passed or rc != 1 or "Covered was heard" not in out:
            raise Gate(f"control {name}: the scenario must fail hearing Covered, exit {rc}")
        if name == "ordinary-level" and "cover helper above target" not in out.splitlines():
            raise Gate(f"control {name}: Covered arrived without the helper above the test window")
        return name
    root = copy_tree(h, name, (package,))
    base = build_test(h, root, package, f"{label}-baseline", ["-o:none"])
    run_test(h, base, f"{label}-baseline", [test])
    mutate(root, name, rel, old, new)
    # The build must succeed, so the failure below comes from behavior.
    mutant = build_test(h, root, package, f"{label}-mutant", ["-o:none"])
    rc, out = h.run(f"{label}-mutant-run", selection(mutant, [test])[0])
    short = test.split(".", 1)[1]
    if rc == 0 or not re.search(r"Finished 1 test\b.*The test failed", out) or f"{short}" not in out:
        raise Gate(f"control {name}: {test} must fail, exit {rc}")
    return name


def gate_controls(h):
    done = parallel([lambda n=n: control(h, n) for n in CONTROLS])
    h.coverage["controls"] = done
    if len(done) != 14:
        raise Gate(f"expected 14 controls, ran {len(done)}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in PINNED:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(set(files))}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        for label, gate in (("tools", gate_tools), ("hygiene", gate_hygiene), ("key names", gate_keys),
                            ("lean", gate_lean), ("tests", gate_tests), ("native scenarios", gate_native)):
            gate(h)
            print(f"ok {label}", flush=True)
        fault_controls.gate("verify:draw-helpers", h.coverage["tests"],
                            [fault_controls.Anchor(name, rel, old)
                             for name, (_, rel, old, _, _) in CONTROLS.items()],
                            lambda: gate_controls(h), root=REPO)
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
    print("DRAW HELPERS CHECK PASS" if error is None else f"DRAW HELPERS CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
