#!/usr/bin/env python3
"""Focused checks for prewarm, bounded images, text weights and rounded composition."""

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

MEMORY = ("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1")
CONTAINER = "image_codec/container"
CODEC = "tests/image_codec"
SVG = "image_codec/svg"
MARKUP = "image_codec/svg/markup"
FIXTURE = "tests/file_sheet/fixture"
SHEET = "dialogs/file_sheet/file_sheet.odin"
MARKUP_SOURCE = MARKUP + "/markup.odin"
FONT = "text/font.odin"

TESTS = {
    CONTAINER: ("gekko_image_container", ("plan_rows", "scan_bmp_prefixes", "scan_bmp_rules",
                                        "scan_avif_prefixes", "scan_avif_rules", "scan_avif_mismatch"), ()),
    CODEC: ("image_codec_tests", ("bmp_pixels", "avif_pixels", "avif_damage", "formats_opt_in"),
            ("-define:IMAGE_CODEC_TEST_HOOKS=true",)),
    SVG: ("gekko_image_svg", ("svg_pixels", "svg_fetches_nothing"), ()),
    MARKUP: ("gekko_svg_markup", ("markup_rules", "markup_limits"), ()),
    "text": ("gekko_text", ("weight_faces", "weight_measure_equals_draw"), ()),
    "scene_paint": ("gekko_scene_paint", ("weight_in_cache_key",), ("-define:SCENE_PAINT_TEST_HOOKS=true",)),
    "tests/text_field": ("text_field_tests", ("weight_respecifies_layout",), ("-define:ODIN_TEST_INLINE=true", "-define:TEXT_FIELD_COUNT_WORK=true")),
    "tests/rest_gekko": ("rest_gekko_tests", ("rounded_between_quads_and_text",), ()),
}
PROGRAMS = {
    FIXTURE: ("-define:FILE_SHEET_TEST_HOOKS=true",),
    "tests/rest_gekko/prewarm": (),
}

MUTANTS = (
    ("prewarm-leak", FIXTURE, SHEET,
     (("g_prewarm.panel = nil\n\t\treturn panel", "return panel"),),
     "prewarm", "begin clears the prewarmed slot"),
    ("prewarm-thread", FIXTURE, SHEET,
     (("!on_main() || !g_presenter.app_ready()", "!g_presenter.app_ready()"),),
     "prewarm", "worker prewarm and discard touch nothing"),
    ("bmp-truncated", CONTAINER, CONTAINER + "/scan_bmp.odin",
     (("if !range_ok(u64(len(b)), offset, size)", "if false && !range_ok(u64(len(b)), offset, size)"),),
     "scan_bmp_prefixes", "BMP pixel or header prefix must be truncated"),
    ("avif-coded", CONTAINER, CONTAINER + "/scan_avif.odin",
     (("if size != item.size", "if false && size != item.size"),),
     "scan_avif_mismatch", "AV1 sequence size must agree with ispe"),
    ("avif-unwritten", CODEC, "image_codec/decode_darwin.odin",
     (("if string(data[at:at+4]) == string(unwritten[:])", "if false && string(data[at:at+4]) == string(unwritten[:])"),),
     "avif_damage", "AVIF must reject unwritten pixels"),
    ("svg-reference", MARKUP, MARKUP_SOURCE,
     (('folded_equal(local, "href") && !fragment(value)', 'false && folded_equal(local, "href") && !fragment(value)'),),
     "markup_rules", "external href must be refused"),
    ("svg-attribute-prefix", MARKUP, MARKUP_SOURCE,
     (("attr, local, value := attribute(s, &at) or_return",
       'attr, local, value := attribute(s, &at) or_return\n\t\t\tlocal = "href" if attr == "xlink:href" else attr'),),
     "markup_rules", "prefixed reference or event attribute must be refused"),
    ("svg-element-prefix", MARKUP, MARKUP_SOURCE,
     (("if !element_allowed(full)", 'if !element_allowed(full) && !starts(full, 0, "dc:")'),),
     "markup_rules", "unknown prefixed elements must be refused"),
    ("weight-key", "scene_paint", "scene_paint/paint.odin",
     (("return mix(h, u64(k.weight))", "return h"), (" && a.weight == b.weight", "")),
     "weight_in_cache_key", "distinct weights must allocate two sprites"),
    ("weight-measure", "text", FONT,
     (("create_font(family, size_pt, weight)", "create_font(family, size_pt, .Regular)"),),
     "weight_measure_equals_draw", "font measurement and drawing must use the requested weight"),
)


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), NO_COLOR="1")
        self.builds = shared_build.Builds()

    def execute(self, label, argv, expected=0, env=None):
        if expected == 0:
            argv = odin_build.shared(argv, REPO)
        argv = [str(arg) for arg in argv]
        log = self.evidence / f"{label}.log"
        with log.open("w") as stream:
            stream.write(f"$ {shlex.join(argv)}\n")
            stream.flush()
            try:
                with subprocess.Popen(argv, cwd=REPO, env=self.env if env is None else env, stdout=stream,
                                      stderr=subprocess.STDOUT, process_group=0) as child:
                    try:
                        status = child.wait(timeout=shared_build.CHILD_SECONDS)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        status = 124
                    except BaseException:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        raise
            except OSError as error:
                stream.write(f"{error}\n")
                status = 127
            stream.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}; {log}")
        return log.read_text(errors="replace")

    def binary(self, label, root, package, mode):
        test = package in TESTS
        extra = (*MEMORY, *TESTS[package][2], "-build-mode:test") if test else PROGRAMS[package]

        def build():
            binary = self.evidence / f"{label}.bin"
            if not test:
                self.execute(f"{label}-check", ["odin", "check", root / package, "-vet", *extra])
            self.execute(f"{label}-build", ["odin", "build", root / package,
                                           "-vet", f"-o:{mode}", *extra, f"-out:{binary}"])
            return binary

        return self.builds.get(root, package, (mode, *extra), build)

    def baseline(self, package, mode):
        label = f"{package.replace('/', '-')}-{mode}"
        binary = self.binary(label, REPO, package, mode)
        if package in PROGRAMS:
            argv = [binary, "prewarm"] if package == FIXTURE else [binary]
            output = self.execute(label, argv)
            receipt = r"(?m)^FIXTURE prewarm OK checks=[1-9]\d*$" if package == FIXTURE else r"(?m)^PREWARM OK .+$"
            if not re.search(receipt, output):
                raise gate_verdicts.Reject(f"{label}: missing prewarm receipt")
            return
        name, tests, _ = TESTS[package]
        output = self.execute(label, gate_verdicts.selection_argv(binary, name, tests),
                              env=dict(self.env, IMAGE_CODEC_PLAN_ORACLE=str(self.evidence / "plan-rows.txt")))
        gate_verdicts.tests_ran(output, tests)
        if "test was successful." not in output and "All tests were successful." not in output:
            raise gate_verdicts.Reject(f"{label}: missing test success receipt")

    def prove(self):
        olean = self.evidence / "olean"
        olean.mkdir()
        env = dict(self.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
        plan = "image_codec/Plan.lean"
        print(f"proofs of {plan}: verify:formal", flush=True)
        self.execute("lean-olean", [raven_output.RAVEN, "lean", "olean", plan], env=env)
        output = self.execute("lean-rows", ["mise", "exec", "--", "lean", "-DwarningAsError=true", "--run",
                                           "image_codec/PlanDriver.lean"], env=env)
        rows = [line for line in output.splitlines() if line.startswith("ROW ")]
        if sum(line.startswith("ROW stride ") for line in rows) != 42:
            raise gate_verdicts.Reject("Lean did not emit all 42 BMP stride rows")
        (self.evidence / "plan-rows.txt").write_text("\n".join(rows) + "\n")

    def container(self, modes):
        self.prove()
        for mode in modes:
            self.baseline(CONTAINER, mode)

    def mutation(self, spec, mode, root):
        key, package, _, _, test, assertion = spec
        label = f"mut-{key}-{mode}"
        binary = self.binary(label, root, package, mode)
        if package == FIXTURE:
            output = self.execute(label, [binary, "prewarm"], expected=1)
            if not any(line.startswith(f"FAIL {assertion} (line ") for line in output.splitlines()):
                raise gate_verdicts.Reject(f"{label}: missing fixture assertion {assertion!r}")
            return
        output = self.execute(label, gate_verdicts.selection_argv(binary, TESTS[package][0], (test,)), expected=1)
        gate_verdicts.tests_ran(output, (test,))
        if assertion not in output:
            raise gate_verdicts.Reject(f"{label}: missing targeted assertion {assertion!r}")


def mutation_tree(evidence, spec):
    name, _, relative, edits, _, _ = spec
    root = evidence / f"source-{name}"
    skip = shutil.ignore_patterns(".git", ".raven", ".riela", "vendor", "_apalache-out",
                                  "__pycache__", "*.olean")
    shutil.copytree(REPO, root, ignore=skip, symlinks=True)
    (root / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    source = root / relative
    text = source.read_text()
    for before, after in edits:
        if text.count(before) != 1:
            raise gate_verdicts.Reject(f"{name}: mutation anchor must occur once in {relative}")
        text = text.replace(before, after, 1)
    source.write_text(text)
    return root


def complete_batch(jobs):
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
    build_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"],
                                cwd=REPO, check=True, text=True, capture_output=True,
                                timeout=shared_build.CHILD_SECONDS).stdout.strip()
    output_root = raven_output.home()
    output_root.mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(dir=output_root, prefix="rest-gekko-check."))
    print(f"Rest Gekko evidence: {evidence}", flush=True)
    failure = None
    try:
        with tempfile.TemporaryDirectory(dir=build_root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()
            complete_batch([(check.container, (modes,))] +
                           [(check.baseline, (package, mode))
                            for mode in modes for package in (*TESTS, *PROGRAMS) if package != CONTAINER])
            def controls():
                sources = [(spec, mutation_tree(evidence, spec)) for spec in MUTANTS]
                complete_batch([(check.mutation, (spec, mode, root))
                                for mode in modes for spec, root in sources])

            fault_controls.gate("verify:rest-gekko", len(TESTS) + len(PROGRAMS),
                                [fault_controls.Anchor(label, path, old)
                                 for label, _, path, edits, *_ in MUTANTS for old, _ in edits],
                                controls, root=REPO)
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
