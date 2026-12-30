#!/usr/bin/env python3
"""Fail-closed verification gate for gekko image_codec (run: mise run verify:image-codec).

Gates in order, stopping at the first failure: tools and source hygiene; Lean proofs
and executable plan rows; the pure and native tests at each selected mode (-o:none; -o:speed only in the release check) plus the
public-API consumer (no Metal or window framework linked); the device upload test
alone; mutation controls on private copies; unchanged sources. Independent builds,
tests and controls run at most two at a time, each with its own log and output.

Bounds checks stay on in every build. -sanitize:address is not used: it does not link
with the pinned Odin on macOS arm64.

Evidence (logs, binaries, rows, mutation copies, manifest.json) stays in a unique
`image-codec-check.*` directory under Raven home. Nothing here writes to git or edits sources.
"""

import concurrent.futures
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.append(str(REPO / "scripts"))
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODES = check_modes.modes()
JOBS = shared_build.WIDTH
HOOKS = "-define:IMAGE_CODEC_TEST_HOOKS=true"
MEMORY = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
]
CONTAINER = "image_codec/container"
NATIVE = "tests/image_codec"
DEVICE = "tests/image_codec/device"
CONSUMER_IMPORTS = {"core:fmt", "core:os", ".."}
MUTATION_TREE = ("image_codec", "tests/image_codec")
PINNED_DIRS = ("image_codec", "tests/image_codec", "gpu", "metal", "gputest", "images")
SUFFIXES = (".odin", ".metal", ".lean", ".py")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def imports_of(text):
    return set(re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def production(folder):
    return sorted(p for p in (REPO / folder).rglob("*.odin") if not p.name.endswith("_test.odin"))


def test_count(package):
    count = sum(
        len(re.findall(r"^[ \t]*@\(test\)\s*$", p.read_text(), re.M))
        for p in (REPO / package).glob("*_test.odin")
    )
    if count == 0:
        raise Gate(f"{package}: zero tests")
    return count


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        if shutil.which("mise"):
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            root = where.stdout.strip()
            if where.returncode == 0 and (Path(root) / "bin" / "lean").is_file():
                os.environ["PATH"] = raven_output.lean_path(os.environ)["PATH"]
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("image-codec-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(
            os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
            MTL_DEBUG_LAYER="1",
        )
        for sub in ("logs", "bin", "lean", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.builds = shared_build.Builds()
        self.lock = threading.Lock()

    def run(self, name, argv, expect_fail=False, env=None, stdout_to=None, timeout=shared_build.CHILD_SECONDS):
        with self.lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        try:
            with shared_build.SLOTS:
                done = subprocess.run(argv, cwd=REPO, env=env or self.env, capture_output=True, timeout=timeout)
            rc = done.returncode
            out = done.stdout.decode("utf-8", "replace")
            err = done.stderr.decode("utf-8", "replace")
            if stdout_to is not None:
                Path(stdout_to).write_text(out)
                out = ""
            combined = out + err
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        log.write_text("$ " + " ".join(argv) + "\n" + combined + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc,
                                  "expected_failure": expect_fail})
        if rc == 124 or (rc != 0) != expect_fail:
            wanted = "failure" if expect_fail else "success"
            raise Gate(f"{name}: exit {rc} (expected {wanted}), log {log}")
        return combined

    def parallel(self, jobs):
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS) as pool:
            futures = [pool.submit(job) for job in jobs]
            concurrent.futures.wait(futures)
        for future in futures:
            future.result()

    def finish(self, error):
        manifest = {"overall_exit": 0 if error is None else 1, "error": error, "started": self.started,
                    "seconds": round(time.time() - self.started, 1),
                    "evidence": str(self.evidence), "coverage": self.coverage, "commands": self.commands}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    for tool in ("odin", "lean", "otool"):
        if shutil.which(tool) is None:
            raise Gate(f"missing tool: {tool}")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")
    h.run("lean-version", ["lean", "--version"])


def foreign_data(text):
    """Data declarations inside `foreign name { ... }` blocks."""
    found = []
    for block in re.finditer(r"^[ \t]*(?:@\([^\n]*\)\s*\n[ \t]*)?foreign\s+\w+\s*\{(.*?)^\}", text, re.M | re.S):
        for line in block.group(1).splitlines():
            line = line.split("//")[0].strip()
            if re.match(r"\w+\s*:", line) and not re.match(r"\w+\s*::", line):
                found.append(line)
    return found


def gate_hygiene(h):
    for path in production(CONTAINER):
        text = path.read_text()
        name = path.relative_to(REPO)
        for banned in ("#no_bounds_check", "raw_data", "[^]"):
            if banned in text:
                raise Gate(f"{name}: {banned} is not allowed in the pure scanner package")
        bad = [i for i in imports_of(text) if re.search(r"darwin|vendor:|\.framework|posix", i)]
        if bad:
            raise Gate(f"{name}: platform imports {bad}")
    for path in production("image_codec"):
        data = foreign_data(path.read_text())
        if data:
            raise Gate(f"{path.relative_to(REPO)}: foreign data declarations {data}")
        if "-no-bounds-check" in path.read_text():
            raise Gate(f"{path.relative_to(REPO)}: bounds checks must stay on")
    # The detector itself must see the pattern it forbids.
    if foreign_data("foreign lib {\n\tkKey: rawptr\n\tf :: proc() ---\n}\n") != ["kKey: rawptr"]:
        raise Gate("the foreign data detector is broken")
    seen = set()
    for path in sorted((REPO / "image_codec/consumer").glob("*.odin")):
        seen |= imports_of(path.read_text())
    if seen != CONSUMER_IMPORTS:
        raise Gate(f"consumer imports {sorted(seen)} != {sorted(CONSUMER_IMPORTS)}")
    if "#config(IMAGE_CODEC_TEST_HOOKS, false)" not in (REPO / "image_codec/hooks.odin").read_text():
        raise Gate("the hook switch must default to false")


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    out = h.run("lean-prove", ["bin/raven", "lean", "prove", "image_codec/Plan.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.run("lean-olean", ["bin/raven", "lean", "olean", "image_codec/Plan.lean"], env=env)
    rows = lean_dir / "rows.txt"
    h.run("lean-rows", ["lean", "-DwarningAsError=true", "--run", "image_codec/PlanDriver.lean"],
          env=env, stdout_to=rows)
    lines = rows.read_text().splitlines()
    if not lines or not all(line.startswith("ROW ") for line in lines):
        raise Gate("empty or malformed Lean rows")
    h.coverage["lean_rows"] = len(lines)
    return rows


def scan_diagnostics(log, label):
    # Metal prints this banner when MTL_DEBUG_LAYER=1 is honoured; it is not a diagnostic.
    scan = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", log)
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation|mtldebug|skipp", scan):
        raise Gate(f"{label}: memory, validation or skip diagnostics")


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    success = "The test was successful." if expected == 1 else "All tests were successful."
    if success not in log:
        raise Gate(f"{label}: failing tests")
    scan_diagnostics(log, label)


def test_binary(h, root, package, mode, label, extra=()):
    """The test binary of one package; equal sources and flags share one build."""
    flags = ["-vet", f"-o:{mode}", *MEMORY, *extra]

    def build():
        exe = h.evidence / "bin" / label
        h.run(f"{label}-build", ["odin", "build", root / package, "-build-mode:test", *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, package, flags, build)


def run_test(h, package, mode, env, extra=()):
    label = f"test-{package.replace('/', '-')}-{mode}"
    log = h.run(label, [test_binary(h, REPO, package, mode, label, extra)], env=env)
    count = test_count(package)
    check_test_log(log, count, label)
    h.coverage[label] = count


def run_consumer(h, mode):
    exe = h.evidence / "bin" / f"consumer-{mode}"
    h.run(f"consumer-build-{mode}", ["odin", "build", "image_codec/consumer", "-vet", f"-o:{mode}",
                                     f"-out:{exe}"])
    out = h.run(f"consumer-run-{mode}", [exe])
    if not re.search(r"^CONSUMER ok=1 code=0$", out, re.M):
        raise Gate(f"consumer-{mode}: no passing CONSUMER line")
    scan_diagnostics(out, f"consumer-{mode}")
    linked = h.run(f"consumer-otool-{mode}", ["otool", "-L", exe])
    if "ImageIO.framework" not in linked:
        raise Gate(f"consumer-{mode}: otool shows no ImageIO")
    bad = re.findall(r"/(Metal|MetalKit|AppKit|QuartzCore)\.framework", linked)
    if bad:
        raise Gate(f"consumer-{mode}: links {sorted(set(bad))}")


def gate_tests(h, rows):
    env = dict(h.env, IMAGE_CODEC_PLAN_ORACLE=str(rows))
    jobs = []
    for mode in MODES:
        jobs.append(lambda mode=mode: run_test(h, CONTAINER, mode, env))
        jobs.append(lambda mode=mode: run_test(h, NATIVE, mode, env, [HOOKS]))
        jobs.append(lambda mode=mode: run_consumer(h, mode))
    h.parallel(jobs)
    # The device test runs alone.
    for mode in MODES:
        run_test(h, DEVICE, mode, env, ["-define:ODIN_TEST_THREADS=1"])


def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    for name in MUTATION_TREE:
        shutil.copytree(REPO / name, root / name, dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    return root


def apply_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path.name} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def named_test(h, root, label, test, rows, expect_fail):
    env = dict(h.env, IMAGE_CODEC_PLAN_ORACLE=str(rows))
    package, name = test
    prefix = "gekko_image_container" if package == CONTAINER else "image_codec_tests"
    binary = test_binary(h, root, package, "none", label, [HOOKS])
    argv = gate_verdicts.selection_argv(binary, prefix, [name])
    log = h.run(label, argv, env=env, expect_fail=expect_fail)
    gate_verdicts.tests_ran(log, [name])
    return log


def expect_mutant_failure(case, log, needle):
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    if needle not in log:
        raise Gate(f"control {case}: expected diagnostic {needle!r} missing")


def control(h, rows, case, test, rel, old, new, needle):
    root = mutation_copy(h, case)
    log = named_test(h, root, f"control-{case}-baseline", test, rows, False)
    check_test_log(log, 1, f"control-{case}-baseline")
    apply_once(root / rel, old, new)
    log = named_test(h, root, f"control-{case}-mutant", test, rows, True)
    expect_mutant_failure(case, log, needle)
    h.coverage.setdefault("controls", []).append(case)


def missing_row_control(h, rows):
    # Delete one Lean row from a copy: the same test fails naming the key.
    case, key = "missing-lean-row", "range len=100 at=101 n=1"
    plan = (CONTAINER, "plan_rows")
    root = mutation_copy(h, case)
    check_test_log(named_test(h, root, "control-row-baseline", plan, rows, False), 1, "control-row-baseline")
    lines = Path(rows).read_text().splitlines(keepends=True)
    kept = [line for line in lines if not line.startswith(f"ROW {key} |")]
    if len(kept) != len(lines) - 1:
        raise Gate(f"control {case}: the row was not found exactly once")
    cut = root / "rows.txt"
    cut.write_text("".join(kept))
    log = named_test(h, root, "control-row-mutant", plan, cut, True)
    expect_mutant_failure(case, log, f'missing plan key "{key}"')
    h.coverage.setdefault("controls", []).append(case)


def native(name):
    return (NATIVE, name)


def gate_controls(h, rows):
    decode = "image_codec/decode_darwin.odin"
    six = "\tcase 6:\n\t\treturn {0, -1, 1, 0, 0, w}\n"
    seven = "\tcase 7:\n\t\treturn {0, 1, 1, 0, 0, 0}\n"
    eight = "\tcase 8:\n\t\treturn {0, 1, -1, 0, h, 0}\n"
    cases = [
        ("multiply-blend", native("copy_blend"), decode,
         "CG.BlendMode.Copy", "CG.BlendMode.Multiply", "copy blend"),
        ("swapped-rotation", native("orientation_table"), decode,
         six + seven + eight,
         six.replace("{0, -1, 1, 0, 0, w}", "{0, 1, -1, 0, h, 0}") + seven
         + eight.replace("{0, 1, -1, 0, h, 0}", "{0, -1, 1, 0, 0, w}"), "orientation 6"),
        ("accept-truncated", native("truncated_is_not_success"), "image_codec/container/scan.odin",
         "if !have(b, pos + 8, int(n) + 4) {\n\t\t\treturn {}, .Truncated",
         "if !have(b, pos + 8, int(n) + 4) {\n\t\t\treturn s, .None", "truncated png"),
        ("late-limit", native("limits_before_native"), decode,
         "if !container.pixels_ok(scan.width, scan.height, limits.axis, limits.pixels) {\n\t\treturn {}, .Too_Large\n\t}",
         "", "native before limit"),
        ("leaked-frame", native("faults_everywhere"), decode,
         "defer release(rawptr(frame)) // frame", "", "live objects"),
        ("linear-space", native("colour_conversion"), "image_codec/native_darwin.odin",
         "CG.ColorSpaceSRGB", "CG.ColorSpaceLinearSRGB", "colour"),
    ]
    jobs = [lambda c=c: control(h, rows, *c) for c in cases]
    jobs.append(lambda: missing_row_control(h, rows))
    h.parallel(jobs)
    h.coverage["controls"].sort()
    if len(h.coverage["controls"]) != 7:
        raise Gate(f"expected 7 controls, ran {h.coverage['controls']}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in PINNED_DIRS:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(set(files))}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        gate_tools(h)
        gate_hygiene(h)
        rows = gate_proof(h)
        gate_tests(h, rows)
        gate_controls(h, rows)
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
            print(f"coverage: {json.dumps(h.coverage)}")
            print(f"seconds: {time.time() - h.started:.1f}")
    print("IMAGE CODEC CHECK PASS" if error is None else f"IMAGE CODEC CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
