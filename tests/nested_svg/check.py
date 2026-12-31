#!/usr/bin/env python3
"""Check SVG expansion against Lean, flat drawings, and targeted mutations."""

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

MARKUP = "image_codec/svg/markup"
GRAPH = f"{MARKUP}/graph.odin"
NATIVE = "tests/nested_svg"
FLAGS = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", "-build-mode:test",
         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1")
TESTS = {
    MARKUP: ("gekko_svg_markup", ("markup_rules", "markup_limits", "cycles_are_refused",
                                  "budget_matches_lean", "budget_limits", "rewritten_text",
                                  "refused_forms", "doctype_rules", "output_is_closed",
                                  "damaged_input", "allocation_failures")),
    "image_codec/svg": ("gekko_image_svg", ("svg_pixels", "svg_fetches_nothing")),
    NATIVE: ("nested_svg_tests", ("matplotlib_pixels", "nested_pixels", "random_drawings",
                                  "damaged_drawings", "refusals_reach_the_caller")),
}
MUTANTS = (
    ("cycle", MARKUP, GRAPH,
     tuple((f"if {n}.state == .Active", f"if false && {n}.state == .Active") for n in ("node", "bucket")),
     "cycles_are_refused", "a cycle must be refused as a cycle"),
    ("budget", MARKUP, GRAPH, (("if a > cap || b > cap-a", "if false && (a > cap || b > cap-a)"),),
     "budget_matches_lean", "the element budget must match Lean"),
    ("depth", MARKUP, GRAPH,
     tuple((f"if depth+{n}-1 > MAX_EXPANDED_DEPTH", f"if false && depth+{n}-1 > MAX_EXPANDED_DEPTH")
           for n in ("bucket.cost.height", "node.cost.height", "levels")),
     "budget_limits", "expanded depth must be bounded"),
    ("target-transform", NATIVE, f"{MARKUP}/expand.odin",
     (("if !kept_attr(attr.key, index == 0 && !copying)",
       'if !kept_attr(attr.key, index == 0 && !copying) || (copying && attr.key == "transform")'),),
     "nested_pixels", "nested and flat pictures differ"),
    ("star-rule", NATIVE, f"{MARKUP}/style.odin",
     (('STROKE_TYPES if rule.stroke_only && trim(part) == "*" else part', "part"),),
     "matplotlib_pixels", "plot and flat plot differ"),
    ("doctype-host", MARKUP, f"{MARKUP}/markup.odin",
     (('!starts(system_id, 0, "http://www.w3.org/")',
       'false && !starts(system_id, 0, "http://www.w3.org/")'),),
     "doctype_rules", "a foreign document type must be refused"),
    ("missing-row", MARKUP, None, (), "budget_matches_lean", "missing Lean row"),
)


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.rows = evidence / "expansion-rows.txt"
        self.builds = shared_build.Builds()
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), NO_COLOR="1")

    def run(self, label, args, expected=0, env=None):
        if expected == 0:
            args = odin_build.shared(args, REPO)
        args = list(map(str, args))
        log = self.evidence / f"{label}.log"
        with log.open("w") as stream:
            stream.write(f"$ {shlex.join(args)}\n")
            stream.flush()
            try:
                with subprocess.Popen(args, cwd=REPO, stdout=stream, stderr=subprocess.STDOUT,
                                      env=self.env if env is None else env, process_group=0) as child:
                    try:
                        status = child.wait(timeout=shared_build.CHILD_SECONDS)
                    except BaseException as error:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        if not isinstance(error, subprocess.TimeoutExpired):
                            stream.write(f"\n--- EXIT {child.returncode} ---\n")
                            raise
                        status = 124
            except OSError as error:
                stream.write(f"{error}\n")
                status = 127
            stream.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}; {log}")
        return log.read_text(errors="replace")

    def prove(self):
        olean = self.evidence / "olean"
        olean.mkdir()
        env = dict(self.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
        proof = f"{MARKUP}/Expansion.lean"
        raven = raven_output.RAVEN
        print(f"proofs of {proof}: verify:formal", flush=True)
        self.run("lean-olean", [raven, "lean", "olean", proof], env=env)
        # Resolve the pinned compiler explicitly. An Elan binary can precede mise on PATH.
        result = self.run("lean-rows", ["sh", "-eu", "-c", 'lean=$(mise which lean); exec "$lean" "$@"',
                                       "lean", "-DwarningAsError=true", "--run", f"{MARKUP}/ExpansionDriver.lean"],
                          env=env)
        rows = [line for line in result.splitlines() if line.startswith("ROW ")]
        if len(rows) != 16:
            raise gate_verdicts.Reject("Lean did not emit 16 expansion rows")
        self.rows.write_text("\n".join(rows) + "\n")

    def binary(self, label, root, package, mode):
        flags = (*FLAGS, f"-o:{mode}")

        def build():
            binary = self.evidence / f"{label}.bin"
            self.run(f"{label}-build", ["odin", "build", root / package, *flags, f"-out:{binary}"])
            return binary

        return self.builds.get(root, package, flags, build)

    def tests(self, label, root, package, mode, names, assertion=None, rows=None):
        binary = self.binary(label, root, package, mode)
        argv = gate_verdicts.selection_argv(binary, TESTS[package][0], names)
        env = dict(self.env, SVG_EXPANSION_ORACLE=str(self.rows if rows is None else rows))
        result = self.run(label, argv, expected=int(assertion is not None), env=env)
        gate_verdicts.tests_ran(result, names)
        if assertion is None:
            if "test was successful." not in result and "All tests were successful." not in result:
                raise gate_verdicts.Reject(f"{label}: missing test success receipt")
        elif not any(assertion in line and "[ERROR]" in line for line in result.splitlines()):
            raise gate_verdicts.Reject(f"{label}: missing targeted assertion {assertion!r}")

    def mutation(self, spec, mode):
        name, package, path, edits, test, assertion = spec
        label = f"mut-{name}-{mode}"
        root, rows = REPO, self.rows
        if path is None:
            original = self.rows.read_text().splitlines()
            rows = self.evidence / f"{label}-rows.txt"
            rows.write_text("\n".join(original[1:]) + "\n")
        else:
            root = self.evidence / f"source-{label}"
            def dependency_tests(directory, names):
                # Imported container tests use fixtures outside this mutation tree.
                if Path(directory) == REPO / "image_codec/container":
                    return [name for name in names if name.endswith("_test.odin")]
                return []

            shutil.copytree(REPO / "image_codec", root / "image_codec", ignore=dependency_tests)
            shutil.copytree(REPO / NATIVE, root / NATIVE)
            source = root / path
            contents = source.read_text()
            for before, after in edits:
                if contents.count(before) != 1:
                    raise gate_verdicts.Reject(f"{name}: expected one mutation anchor in {path}")
                contents = contents.replace(before, after, 1)
            source.write_text(contents)
        self.tests(label, root, package, mode, (test,), assertion, rows)


def batch(jobs):
    def run(function, args):
        try:
            function(*args)
        except Exception as error:
            return str(error)
        return None

    errors = check_runner.parallel([(function.__name__, lambda function=function, args=args: run(function, args))
                                    for function, args in jobs])
    if any(error is not None for error in errors):
        raise gate_verdicts.Reject("\n".join(error for error in errors if error is not None))


def main():
    if sys.platform != "darwin":
        raise gate_verdicts.Reject("AppKit checks require macOS")
    build_root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"],
                                         cwd=REPO, text=True, timeout=shared_build.CHILD_SECONDS).strip()
    evidence = Path(tempfile.mkdtemp(dir=raven_output.home(), prefix="nested-svg-check."))
    print(f"Nested SVG evidence: {evidence}", flush=True)
    failure = None
    status = 1
    try:
        with tempfile.TemporaryDirectory(dir=build_root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()
            check.prove()
            batch([(check.tests, (f"{package.replace('/', '-')}-{mode}", REPO, package, mode, names))
                   for mode in modes for package, (_, names) in TESTS.items()])
            batch([(check.mutation, (spec, mode)) for mode in modes for spec in MUTANTS if spec[2] is None])
            anchors = [fault_controls.Anchor(label, path, old)
                       for label, _, path, edits, *_ in MUTANTS for old, _ in edits]
            fault_controls.gate("verify:nested-svg", sum(len(names) for _, names in TESTS.values()), anchors,
                                lambda: batch([(check.mutation, (spec, mode))
                                               for mode in modes for spec in MUTANTS if spec[2] is not None]),
                                root=REPO)
        status = 0
    except KeyboardInterrupt:
        failure = "interrupted"
        status = 130
    except Exception as error:
        failure = str(error)
        print(failure, file=sys.stderr)
    finally:
        (evidence / "manifest.json").write_text(json.dumps({
            "exit": status,
            "error": failure,
            "logs": sorted(str(log) for log in evidence.glob("*.log")),
        }, indent=2) + "\n")
    return status


if __name__ == "__main__":
    sys.exit(main())
