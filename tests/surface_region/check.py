"""Verify clipped surface composition against Lean and offscreen Metal readback."""

from collections import Counter
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import check_runner
import fault_controls
import odin_build
import check_modes
import raven_output
import gate_verdicts
import shared_build

PACKAGE = "tests/surface_region"
PACKAGE_NAME = "surface_region_tests"
PROOF = "surface/placement/Placement.lean"
DRIVER = "surface/placement/PlacementDriver.lean"
ROW_COUNTS = {"snap": 644, "exact": 144, "cover": 576}
ROW = re.compile(r"ROW (?:snap a=-?\d+ b=\d+ \| px=-?\d+|exact d=\d+ s=\d+ \| ok=[01]|"
                 r"cover l=-?\d+ r=-?\d+ cl=\d+ cr=\d+ \| lo=-?\d+ hi=-?\d+)")
CHECK_FLAGS = (
    "-vet", "-vet-nil-deref", "-vet-uninitialized",
    "-define:SURFACE_TEST_HOOKS=true",
)
TEST_FLAGS = (*CHECK_FLAGS, "-build-mode:test", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
              "-define:ODIN_TEST_THREADS=1")
DEPENDENCIES = ("surface", "gpu", "metal", "gputest", "vendor")
MUTANTS = (
    ("clip-ignored", "surface/region.odin",
     "clip_range(clip.x, clip.width, frame.logical.x, size.x)", "{0, size.x}",
     "position_and_clips", "clips: pixel ("),
    ("origin-clamped", "surface/region.metal",
     "int2(in.position.xy) - c.dest.xy", "int2(in.position.xy) - max(c.dest.xy, int2(0))",
     "position_and_clips", "outside: pixel ("),
    ("one-pixel-rounding", "surface/placement/placement.odin",
     "dest - source <= 1 &&", "dest - source <= 0 &&",
     "fractional_scale_stays_sharp", "eleven wide: pixel ("),
    ("edge-rounding", "surface/placement/placement.odin",
     "math.ceil(scaled - 0.5)", "math.ceil(scaled)",
     "quads_cover_the_same_pixels", "quads and region disagree"),
    ("filter-nearest", "surface/region.metal", "filter::linear", "filter::nearest",
     "scaled_source_is_filtered", "worst difference"),
    ("scissor-left", "surface/region.odin", "\tgpu.reset_clip(enc, size)\n", "",
     "quads_cover_the_same_pixels", "quads and region disagree"),
    ("painting-source", "surface/region.odin", " || t.writers != 0", "",
     "refusals_encode_nothing", "to be Invalid_Use, got None"),
    ("retention", "surface/region.odin", " || !bool(frame.command->retainedReferences())", "",
     "refusals_encode_nothing", "to be Incompatible, got None"),
    ("disposal-leak", "surface/surface.odin",
     "if submitted_status(status) {", "if submitted_status(status) || status == .NotEnqueued {",
     "abandoned_frame_stays_silent", "an abandoned frame reported completion"),
    ("no-completion", "surface/region.odin", " || !attach_guarded(frame.command, done)", "",
     "late_completion_reports_once", "to be 1, got 0"),
)


def test_names():
    names = []
    for path in sorted((REPO / PACKAGE).glob("*_test.odin")):
        text = path.read_text()
        declared = re.findall(r"(?m)^@\(test\)[ \t]*\n(\w+) :: proc\b", text)
        if len(declared) != text.count("@(test)"):
            raise gate_verdicts.Reject(f"could not identify every test in {path}")
        names.extend(declared)
    if not names or len(names) != len(set(names)):
        raise gate_verdicts.Reject("test names must be nonempty and distinct")
    return names


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.scratch = scratch
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch),
                        MTL_DEBUG_LAYER="1", NO_COLOR="1")
        self.builds = shared_build.Builds()
        self.rows = evidence / "placement-rows.txt"

    def run(self, label, argv, expected=0, env=None):
        if expected == 0:
            argv = odin_build.shared(argv, REPO)
        argv = [str(arg) for arg in argv]
        log = self.evidence / f"{label}.log"
        with log.open("w") as stream:
            stream.write(f"$ {shlex.join(argv)}\n")
            stream.flush()
            try:
                with subprocess.Popen(argv, cwd=REPO, env=self.env if env is None else env,
                                      stdout=stream, stderr=subprocess.STDOUT, process_group=0) as child:
                    try:
                        status = child.wait(timeout=shared_build.CHILD_SECONDS)
                    except BaseException as error:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        status = child.wait()
                        if isinstance(error, subprocess.TimeoutExpired):
                            stream.write("\nProcess timed out\n")
                            status = 124
                        else:
                            stream.write(f"\n--- EXIT {status} ---\n")
                            raise
            except OSError as error:
                stream.write(f"{error}\n")
                status = 127
            stream.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}; {log}")
        return log.read_text(errors="replace").split("\n", 1)[1].rsplit("\n--- EXIT ", 1)[0]

    def prove(self):
        olean = self.evidence / "olean"
        olean.mkdir()
        lean_root = self.run("lean-toolchain", ["mise", "where", "github:leanprover/lean4"]).strip()
        lean = Path(lean_root) / "bin" / "lean"
        if not lean.is_file():
            raise gate_verdicts.Reject("the pinned Lean compiler is missing")
        env = dict(self.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean), RAVEN_TOOL_LEAN=str(lean))
        raven = raven_output.RAVEN
        print(f"proofs of {PROOF}: verify:formal", flush=True)
        self.run("lean-olean", [raven, "lean", "olean", PROOF], env=env)
        output = self.run("lean-rows", [lean, "-DwarningAsError=true", "--run", DRIVER], env=env)
        rows = output.splitlines()
        if not all(ROW.fullmatch(line) for line in rows):
            raise gate_verdicts.Reject("malformed Lean placement row")
        counts = Counter(line.split()[1] for line in rows)
        keys = {line.split(" | ")[0] for line in rows}
        if counts != ROW_COUNTS or len(keys) != len(rows):
            raise gate_verdicts.Reject(f"wrong Lean placement row counts or duplicate keys: {counts}")
        self.rows.write_text("\n".join(rows) + "\n")

    def typecheck(self, label, root):
        # Plain odin check ignores test-tagged files. Expose the test procedures in a
        # private copy while resolving the same dependencies as the eventual build.
        tree = self.scratch / f"{label}-check"
        package = tree / PACKAGE
        package.mkdir(parents=True)
        for dep in DEPENDENCIES:
            (tree / dep).symlink_to(root / dep, target_is_directory=True)
        for path in (root / PACKAGE).glob("*.odin"):
            text = re.sub(r"(?m)^#\+test[ \t]*\n|^@\(test\)[ \t]*\n", "", path.read_text())
            (package / path.name).write_text(text)
        self.run(f"{label}-check", ["odin", "check", package, "-no-entry-point", *CHECK_FLAGS])

    def binary(self, label, root, mode):
        def build():
            package = root / PACKAGE
            binary = self.evidence / f"{label}.bin"
            self.typecheck(label, root)
            self.run(f"{label}-build", ["odin", "build", package, *TEST_FLAGS,
                                        f"-o:{mode}", f"-out:{binary}"])
            return binary

        return self.builds.get(root, PACKAGE, (mode, *TEST_FLAGS), build)

    def tests(self, label, binary, names, select=False, assertion=None):
        argv = gate_verdicts.selection_argv(binary, PACKAGE_NAME, names) if select else [binary]
        output = self.run(label, argv, expected=0 if assertion is None else 1,
                          env=dict(self.env, SURFACE_REGION_ROWS=str(self.rows)))
        gate_verdicts.tests_ran(output, names)
        scan = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", output)
        if re.search(r"(?i)memory leak|bad free|incorrect free|validation|mtldebug|skipp", scan):
            raise gate_verdicts.Reject(f"{label}: memory, validation or skip diagnostics")
        if assertion is None:
            if not re.search(r"test was successful\.|All tests were successful\.", output):
                raise gate_verdicts.Reject(f"{label}: missing test success receipt")
        elif assertion not in output or "failed" not in output.lower():
            raise gate_verdicts.Reject(f"{label}: missing targeted failure {assertion!r}")

    def mutation(self, spec, mode):
        name, relative, before, after, test, assertion = spec
        tree = self.scratch / name
        (tree / "tests").mkdir(parents=True)
        for path in (*DEPENDENCIES[:-1], PACKAGE):
            shutil.copytree(REPO / path, tree / path, ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
        (tree / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
        baseline = self.binary(f"control-{name}", tree, mode)
        self.tests(f"control-{name}", baseline, (test,), select=True)
        source = tree / relative
        text = source.read_text()
        if text.count(before) != 1:
            raise gate_verdicts.Reject(f"{name}: mutation anchor must occur once in {relative}")
        source.write_text(text.replace(before, after, 1))
        mutant = self.binary(f"mut-{name}", tree, mode)
        self.tests(f"mut-{name}", mutant, (test,), select=True, assertion=assertion)


def main():
    if sys.platform != "darwin":
        raise gate_verdicts.Reject("Metal readback requires macOS")
    build_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=REPO,
                                check=True, text=True, capture_output=True,
                                timeout=shared_build.CHILD_SECONDS).stdout.strip()
    output_root = raven_output.home()
    output_root.mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(dir=output_root, prefix="surface-region-check."))
    print(f"Surface region evidence: {evidence}", flush=True)
    failure = None
    try:
        names = test_names()
        modes = check_modes.modes()
        with tempfile.TemporaryDirectory(dir=build_root, prefix="run.") as scratch:
            check = Check(evidence, Path(scratch))
            builds = check_runner.parallel([("lean", check.prove), *[
                (mode, lambda mode=mode: check.binary(f"baseline-{mode}", REPO, mode)) for mode in modes]])
            for mode, binary in zip(modes, builds[1:]):
                check.tests(f"suite-{mode}", binary, names)

            def mutations():
                def run(spec):
                    try:
                        check.mutation(spec, modes[0])
                    except Exception as error:
                        return str(error)
                    return None

                failures = check_runner.parallel([(spec[0], lambda spec=spec: run(spec)) for spec in MUTANTS])
                if any(failure is not None for failure in failures):
                    raise gate_verdicts.Reject("\n".join(failure for failure in failures if failure is not None))
                return len(MUTANTS)

            anchors = [fault_controls.Anchor(name, rel, old) for name, rel, old, *_ in MUTANTS]
            detected = fault_controls.gate("verify:surface-region", len(names), anchors, mutations, root=REPO)
        print(f"Surface region passed: {len(names)} tests per mode, {sum(ROW_COUNTS.values())} Lean rows, "
              f"{detected or 0} mutation controls")
    except Exception as error:
        failure = str(error)
        print(failure, file=sys.stderr)
    finally:
        (evidence / "manifest.json").write_text(json.dumps({
            "exit": int(failure is not None),
            "error": failure,
            "logs": sorted(str(log) for log in evidence.glob("*.log")),
        }, indent=2) + "\n")
    return int(failure is not None)


if __name__ == "__main__":
    sys.exit(main())
