#!/usr/bin/env python3
"""Fail-closed gate for the consumer gaps (run: mise run verify:consumer-gaps).

Gates in order, stopping at the first failure: tools, the public package list and the
runner import rule; the consumer beside a second quint-odin and the new accessibility,
text and image_codec tests (each selected mode (-o:none; -o:speed only in the release check), -vet, bad memory fails, one test
thread, exact counts) plus the whole text package. The two accessibility groups share one test
binary per mode and select their tests at run time. Mutation controls on private
copies; unchanged pinned sources. A failed step is never retried. The popup work is
covered by verify:popup. The press decision and FIFO tests, the press model (Veil, traces and
witnesses) with its replay and two replay mutants run here as well.

Evidence (logs, binaries, mutation copies, manifest.json) stays in a unique
`consumer-gaps-check.*` directory under Raven home. Nothing here writes to git or edits sources.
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
import fault_controls
import check_runner
import odin_build
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
CONSUMER = "tests/consumer_gaps/consumer"
RUNNER = "vendor/raven/quint-odin"
MODES = check_modes.modes()
DUPLICATE = "Duplicate declaration of 'package quint_odin'"
MEMORY = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
INLINE = "-define:ODIN_TEST_INLINE=true"  # AppKit objects need the main thread
HOOKS = "-define:IMAGE_CODEC_TEST_HOOKS=true"
COUNT_WORK = "-define:TEXT_COUNT_WORK=true"
# label: package directory, test package name, test files, extra flags, number of tests
NEW_TESTS = {
    "accessibility": ("accessibility", "accessibility", "accessibility/tree_test.odin", [INLINE], 5),
    "text": ("text", "gekko_text", "text/fit_test.odin", [COUNT_WORK], 7),
    "image_codec": ("tests/image_codec", "image_codec_tests", None, [HOOKS], 2),
    "press": ("accessibility", "accessibility", ("accessibility/press_test.odin", "accessibility/press_model_test.odin"),
              [INLINE], 4),
}
IMAGE_TESTS = ("orientation_given", "orientation_given_refused")
CONTROLS = 9
# Mutations of the press package that the model replay must refuse: name, old, new, evidence.
PRESS_MUTATIONS = (
    ("identity-ignored", "attached && current_identity && enabled", "attached && enabled", " action press expected "),
    ("older-entry-overwritten", "\treturn enqueue(queue, {id, element_generation})",
     "\tif queue.count > 0 {queue.items[queue.head] = {}}\n\treturn enqueue(queue, {id, element_generation})",
     "press replay: queue position 0:"),
)


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def walk():
    for directory, subdirs, files in os.walk(REPO):
        rel = Path(directory).relative_to(REPO)
        subdirs[:] = sorted(d for d in subdirs
                            if not d.startswith(".") and not (rel == Path(".") and d in ("tests", "vendor")))
        yield rel, sorted(f for f in files if f.endswith(".odin"))


def public_packages():
    """Every directory with a non-test source file whose package is not main."""
    found = []
    for rel, files in walk():
        if "consumer" in rel.parts or rel.as_posix() == "text/sweep/replay/sut":
            continue
        for name in files:
            if name.endswith("_test.odin"):
                continue
            text = (REPO / rel / name).read_text()
            if re.search(r"(?m)^#\+(test|ignore)\b", text):
                continue
            package = re.search(r"(?m)^package\s+(\w+)", text)
            if package and package.group(1) != "main":
                found.append(rel.as_posix())
                break
    return found


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("consumer-gaps-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp))
        for sub in ("logs", "bin", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.builds = shared_build.Builds()
        self.lock = threading.Lock()

    def run(self, name, argv, expect_fail=False, timeout=shared_build.CHILD_SECONDS):
        """Runs one child in its own process group; 124 is a timeout."""
        if not expect_fail:
            argv = odin_build.shared(argv, REPO)
        with self.lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        child = subprocess.Popen(argv, cwd=REPO, env=self.env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, start_new_session=True)
        try:
            out, _ = child.communicate(timeout=timeout)
            rc = child.returncode
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            out, _ = child.communicate()
            rc = 124
        out = out.decode("utf-8", "replace")
        log.write_text("$ " + " ".join(argv) + "\n" + out + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc,
                                  "expected_failure": expect_fail})
        if rc == 124 or (rc != 0) != expect_fail:
            wanted = "failure" if expect_fail else "success"
            raise Gate(f"{name}: exit {rc} (expected {wanted}), log {log}")
        return out

    def finish(self, error):
        manifest = {"overall_exit": 0 if error is None else 1, "error": error, "started": self.started,
                    "evidence": str(self.evidence), "coverage": self.coverage, "commands": self.commands}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


def parallel(jobs):
    return check_runner.parallel([(str(index), job) for index, job in enumerate(jobs)])


def check_tests(log, expected, label):
    finished = re.search(r"Finished (\d+) tests?", log)
    if not finished or (expected is not None and int(finished.group(1)) != expected):
        raise Gate(f"{label}: expected {expected} executed tests, saw {finished.group(0) if finished else None}")
    if "All tests were successful." not in log and "The test was successful." not in log:
        raise Gate(f"{label}: failing tests")
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp", log):
        raise Gate(f"{label}: memory or skip diagnostics")


def gate_static(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    if shutil.which("odin") is None:
        raise Gate("missing tool: odin")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    if not (REPO / RUNNER / "itf.odin").is_file():
        raise Gate(f"missing {RUNNER}")

    packages = public_packages()
    imported = re.findall(r'(?m)^import\s+(?:\w+\s+)?"gekko:([^"]+)"', (REPO / CONSUMER / "consumer_test.odin").read_text())
    if sorted(imported) != sorted(packages):
        raise Gate(f"consumer imports differ from the public packages: missing {sorted(set(packages) - set(imported))}, "
                   f"extra {sorted(set(imported) - set(packages))}")
    # Odin compiles the test files of an imported package in a consumer's odin test.
    for rel in packages:
        for path in sorted((REPO / rel).glob("*.odin")):
            if re.search(r'(?m)^\s*import\s+(?:\w+\s+)?"[^"]*quint-odin"', path.read_text()):
                raise Gate(f"{path.relative_to(REPO)} imports the Raven runner")
    h.coverage["public_packages"] = len(packages)


def consumer_command(h, root, mode, label, binary):
    """The consumer beside a private copy of the runner under a second collection name."""
    runner = h.evidence / "runner" / label
    shutil.copytree(REPO / RUNNER, runner / "quint-odin")
    return ["odin", "build", root / CONSUMER, "-build-mode:test", f"-o:{mode}", f"-collection:gekko={root}",
            f"-collection:raven={runner}", *MEMORY, f"-out:{binary}"]


def require_same_runner(folder):
    """`folder` holds exactly the file names and bytes of the runner that gets copied to compile."""
    def files(top):
        return {p.relative_to(top).as_posix(): p.read_bytes() for p in Path(top).rglob("*") if p.is_file()}

    if files(folder) != files(REPO / RUNNER):
        raise Gate(f"the runner in {folder} differs from {REPO / RUNNER}")


def consumer_binary(h, root, mode, label):
    """The compiler reads a private copy of the runner, byte equal for every label. The digest
    reads the runner at the same place under every root, so equal trees share one build."""
    require_same_runner(root / RUNNER)

    def build():
        binary = h.evidence / "bin" / label
        h.run(f"{label}-build", consumer_command(h, root, mode, label, binary))
        require_same_runner(h.evidence / "runner" / label / "quint-odin")
        require_same_runner(root / RUNNER)
        return binary

    return h.builds.get(root, CONSUMER, ["consumer", mode, *MEMORY], build,
                        collections={"gekko": root, "raven": root / "vendor/raven"})


def new_names(key):
    """The tests a configuration adds, read from their files and held to the expected count."""
    _, _, test_file, _, count = NEW_TESTS[key]
    if test_file is None:
        names = list(IMAGE_TESTS)
    else:
        files = (test_file,) if isinstance(test_file, str) else test_file
        names = [name for f in files
                 for name in re.findall(r"(?m)^[ \t]*@\(test\)\s*\n[ \t]*(\w+) ::", (REPO / f).read_text())]
    if len(names) != count:
        raise Gate(f"{key}: expected {count} new tests, found {names}")
    return names


def shared_builds():
    """Keys that compile the same package with the same flags, built once and selected at run time."""
    groups = {}
    for key, (directory, _, _, extra, _) in NEW_TESTS.items():
        if extra == [INLINE]:
            groups.setdefault((directory, tuple(extra)), []).append(key)
    return groups


def build_command(root, directory, extra, mode, binary):
    return ["odin", "build", root / directory, "-build-mode:test", "-vet", f"-o:{mode}", *MEMORY, *extra,
            f"-out:{binary}"]


def test_binary(h, root, directory, extra, mode, label):
    """The test binary of one configuration; equal sources and flags share one build."""
    def build():
        binary = h.evidence / "bin" / label
        h.run(f"build-{label}", build_command(root, directory, extra, mode, binary))
        return binary

    return h.builds.get(root, directory, ["test", mode, *MEMORY, *extra], build)


def run_selected(h, label, binary, key, names, expect_fail=False):
    package = NEW_TESTS[key][1]
    log = h.run(label, gate_verdicts.selection_argv(binary, package, names), expect_fail=expect_fail)
    gate_verdicts.tests_ran(log, names)
    return log


def gate_tests(h):
    def consumer(mode):
        label = f"consumer-{mode}"
        check_tests(h.run(label, [consumer_binary(h, REPO, mode, label)]), 1, label)
        h.coverage[label] = 1

    def new(key, mode):
        label = f"test-{key}-{mode}"
        directory, _, _, extra, _ = NEW_TESTS[key]
        names = new_names(key)
        binary = test_binary(h, REPO, directory, extra, mode, label)
        check_tests(run_selected(h, label, binary, key, names), len(names), label)
        h.coverage[label] = len(names)

    def shared(directory, extra, keys, mode):
        binary = test_binary(h, REPO, directory, extra, mode, f"test-{'-'.join(keys)}-{mode}")
        for key in keys:
            label = f"test-{key}-{mode}"
            names = new_names(key)
            check_tests(run_selected(h, label, binary, key, names), len(names), label)
            h.coverage[label] = len(names)

    def whole_text():
        label = "test-text-all"
        log = h.run(label, ["odin", "test", "text", "-vet", "-o:none", *MEMORY, f"-out:{h.evidence / 'bin' / label}"])
        check_tests(log, None, label)

    jobs = [lambda mode=mode: consumer(mode) for mode in MODES]
    groups = shared_builds()
    grouped = [key for keys in groups.values() for key in keys]
    jobs += [lambda group=group, keys=keys, mode=mode: shared(*group, keys, mode)
             for group, keys in groups.items() for mode in MODES]
    jobs += [lambda key=key, mode=mode: new(key, mode) for key in NEW_TESTS if key not in grouped
             for mode in MODES]
    jobs.append(whole_text)
    parallel(jobs)


def gate_press(h):
    """The press model (Veil, seeded traces and directed witnesses) against production, then the
    same traces against mutated copies of the press package."""
    run = h.evidence / "press-run"
    run.mkdir()
    out = h.run("press-model", ["env", f"RAVEN_RUN_DIR={run}", "sh", "tests/accessibility/verify_press.sh"])
    if "press replay succeeded: 256 traces, 3 witnesses and all coverage cases" not in out:
        raise Gate("the press replay reported no success")
    return run


def press_controls(h, run):
    for name, old, new, evidence in PRESS_MUTATIONS:
        root = h.evidence / "mut" / f"press-{name}"
        for rel in ("accessibility/press", "accessibility/replay"):
            shutil.copytree(REPO / rel, root / rel)
        main = root / "accessibility/replay/main.odin"
        apply_once(main, '"../../vendor/raven/quint-odin"', f'"{os.path.relpath(REPO / RUNNER, main.parent)}"')
        apply_once(root / "accessibility/press/press.odin", old, new)
        binary = h.evidence / "bin" / f"press-{name}"
        h.run(f"press-{name}-build", ["odin", "build", root / "accessibility/replay", "-o:none", f"-out:{binary}"])
        log = h.run(f"press-{name}-replay", [binary, run / "press-traces", run / "press-directed"], expect_fail=True)
        if evidence not in log:
            raise Gate(f"press mutant {name}: not refused for its reason")
    h.coverage["press_mutants"] = len(PRESS_MUTATIONS)


def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    skip = shutil.ignore_patterns(".git", ".raven", ".riela", "vendor", "_apalache-out", "lean-odin",
                                  "__pycache__", "*.olean")
    shutil.copytree(REPO, root, ignore=skip)
    shutil.copytree(REPO / RUNNER, root / RUNNER)
    return root


def apply_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path.name} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def shared_control(h, case, key, test, rel, old, new):
    """A mutant of a shared build. Its clean control is the pristine run of `test`, which passed
    from the same sources and flags, so only the changed copy is compiled."""
    if f"test-{key}-none" not in h.coverage or test not in new_names(key):
        raise Gate(f"control {case}: no passed pristine run of {test}")
    root = mutation_copy(h, case)
    apply_once(root / rel, old, new)
    directory, _, _, extra, _ = NEW_TESTS[key]
    binary = test_binary(h, root, directory, extra, "none", f"control-{case}-mutant")
    log = run_selected(h, f"control-{case}-mutant", binary, key, [test], expect_fail=True)
    if f"{test}()" not in log:
        raise Gate(f"control {case}: no assertion failure in {test} (crash)")
    h.coverage.setdefault("controls", []).append(case)


def control(h, case, key, test, rel, old, new):
    if any(key in keys for keys in shared_builds().values()):
        return shared_control(h, case, key, test, rel, old, new)
    root = mutation_copy(h, case)
    baseline = f"control-{case}-baseline"
    mutant = f"control-{case}-mutant"
    if key is None:  # the consumer build
        check_tests(h.run(baseline, [consumer_binary(h, root, "none", baseline)]), 1, baseline)
        apply_once(root / rel, old, new)
        log = h.run(mutant, consumer_command(h, root, "none", mutant, h.evidence / "bin" / mutant),
                    expect_fail=True)
        if DUPLICATE not in log:
            raise Gate(f"control {case}: expected diagnostic {DUPLICATE!r} missing")
    else:
        directory, _, _, extra, _ = NEW_TESTS[key]
        binary = test_binary(h, root, directory, extra, "none", baseline)
        check_tests(run_selected(h, baseline, binary, key, [test]), 1, baseline)
        apply_once(root / rel, old, new)
        binary = test_binary(h, root, directory, extra, "none", mutant)
        log = run_selected(h, mutant, binary, key, [test], expect_fail=True)
        if f"{test}()" not in log:
            raise Gate(f"control {case}: no assertion failure in {test} (crash)")
    h.coverage.setdefault("controls", []).append(case)


ax, element = "accessibility", "accessibility/element_darwin.odin"
MUTANTS = [
    ("runner-in-tests", None, None, "accessibility/press_model_test.odin",
     'import "core:testing"\n', 'import "core:testing"\nimport q "../vendor/raven/quint-odin"\n'),
    ("flat-children", ax, "group_tree", "accessibility/view_darwin.odin",
     "return state == nil || state.box.parent == 0", "return state == nil || state.box.parent >= 0"),
    ("late-parent", ax, "parent_validation", "accessibility/bridge_darwin.odin",
     "for earlier in boxes[:i] {", "for earlier in boxes[:max(i, len(boxes))] {"),
    ("blind-group", ax, "group_hit_and_press", element,
     "return element_hit_test(child, nil, point)", "return self"),
    ("unmeasured-guess", "text", "fit_breaks_where_it_must", "text/fit.odin",
     "last := max(lo, 1)", "last := guess"),
    ("cut-cluster", "text", "fit_giant_cluster", "text/fit.odin",
     "stops = stops[:len(stops) - 1] // that cluster may continue past the window", ""),
    ("font-per-probe", "text", "fit_cost", "text/font.odin",
     "work_probes += 1\n\t}\n",
     'work_probes += 1\n\t}\n\trelease(rawptr(create_font("", font.size, font.weight)))\n'),
    ("given-ignored", "image_codec", "orientation_given", "image_codec/decode_darwin.odin",
     "return options.given_orientation", "return file"),
    ("identity-unchecked", "press", "press_decisions", "accessibility/press/press.odin",
     "attached && current_identity && enabled", "attached && enabled"),
]


def gate_controls(h):
    parallel([lambda c=c: control(h, *c) for c in MUTANTS])
    h.coverage["controls"].sort()
    if len(h.coverage["controls"]) != CONTROLS:
        raise Gate(f"expected {CONTROLS} controls, ran {h.coverage['controls']}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    files += [REPO / rel / name for rel, names in walk() for name in names]
    files += [p for p in (REPO / "tests").rglob("*") if p.is_file() and p.suffix in (".odin", ".py", ".qnt", ".sh")]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(files)}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        gate_static(h)
        (h.evidence / "runner").mkdir()
        gate_tests(h)
        run = gate_press(h)

        def controls():
            gate_controls(h)
            press_controls(h, run)

        anchors = [fault_controls.Anchor(name, path, old) for name, _, _, path, old, _ in MUTANTS]
        anchors += [fault_controls.Anchor(name, "accessibility/press/press.odin", old)
                    for name, old, _, _ in PRESS_MUTATIONS]
        real = sum(count for label, count in h.coverage.items() if label.startswith("test-"))
        fault_controls.gate("verify:consumer-gaps", real, anchors, controls, root=REPO)
        if pinned_sources() != pinned:
            raise Gate("sources changed while the gate ran")
        h.coverage["pinned_sources"] = len(pinned)
    except Gate as e:
        error = str(e)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
    finally:
        if h is not None:
            h.finish(error)
            print(f"coverage: {json.dumps(h.coverage)}")
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("CONSUMER GAPS CHECK PASS" if error is None else f"CONSUMER GAPS CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
