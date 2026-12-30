"""Fault injection for the random trace gate. Run with python -B pixel_buffer/test_check.py."""

import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import check

sys.path.append(str(Path(__file__).resolve().parent / "pass"))
sys.path.append(str(Path(__file__).resolve().parent / "optimization"))
import check_native  # noqa: E402
import gate_verdicts  # noqa: E402
import region_evidence  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

PACKAGES = {"pixel_buffer/decisions": "gekko_pixel_buffer_decisions", "pixel_buffer": "gekko_pixel_buffer"}


def functional(root, package):
    """The test's own reading of the source, independent of the drivers."""
    text = "".join(p.read_text() for p in sorted((root / package).glob("*_test.odin")))
    names = re.findall(r"^@\(test\)\s*\n(\w+)\s*::", text, re.M)
    return [n for n in names if not n.startswith("test_benchmark_")]


# One line of every kind the three benchmark bodies print.
BENCHMARK_LINES = (
    "ALLOC allocations=1", "PARITY arm=legacy", "REGION device=x", "AUDIT index=0", "ROUND index=0",
    "BENCH path=direct", "SAMPLES path=direct", "COUNTS path=direct", "HARDWARE device=x",
    "OPT_PARITY arm=x", "OPT_FRAME group=x", "OPT_ROUND group=x", "OPT_SUMMARY group=x",
    "OPT_COLD group=x", "OPT_AUDIT group=x", "OPT_HIGHWATER group=x", "OPT_TEARDOWN group=x",
    "OPT_HARDWARE device=x",
)
SUCCESS = "All tests were successful."
FALSE_SUCCESS = "Tests were unsuccessful."


def parent_log(root, mode, selected=None, count=None, extra="", success=SUCCESS):
    """The archive the region verifier writes for one mode, for the given selection."""
    lines, outputs, counts = [], [], {}
    for package, odin in PACKAGES.items():
        names = (selected or {}).get(package, functional(root, package))
        label = f"test-{package.replace('/', '-')}-{mode}"
        argv = ["odin", "test", package, "--", "-tests:" + ",".join(f"{odin}.{n}" for n in names)]
        finished = (count or {}).get(package, len(names))
        lines.append(json.dumps({"label": label, "argv": argv, "exit": 0}))
        output = f"Finished {finished} tests in 1ms. {success}\n"
        if package == "pixel_buffer":
            output = ("VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer\n"
                      "Metal API Validation Enabled\n" + output + extra)
        outputs.append(output)
        counts[label] = finished
    summary = {"test_counts": counts, "validation": {f"test-pixel_buffer-{mode}":
               [["MTLDebugDevice", "MTLDebugCommandBuffer"]]}}
    body = "".join(line + "\n" + output for line, output in zip(lines, outputs))
    return body + json.dumps(summary) + "\n"


class Inventory(unittest.TestCase):
    def fake_run(self, directory, extra="", success=SUCCESS):
        art = Path(directory)
        run = SimpleNamespace(art=art, env={}, log=lambda line: None, commands=[], manifest_extra={})

        def invoke(argv, **kwargs):
            package = argv[argv.index("test") + 1]
            selected = [a for a in argv if a.startswith("-tests:")]
            count = len(selected[0].split(",")) if selected else len(functional(check.ROOT, package))
            output = f"Finished {count} tests in 1ms. {success}\n"
            if package == "pixel_buffer":
                output = ("VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer\n"
                          + output + extra)
            return subprocess.CompletedProcess(argv, 0, stdout=output, stderr="")

        return run, invoke

    def readers(self, extra="", success=SUCCESS):
        """The verdict of each of the three ordinary readers on the same child output."""
        def parent_package():
            with tempfile.TemporaryDirectory(dir=check.raven_output.home()) as directory:
                run, invoke = self.fake_run(directory, extra, success)
                with patch.object(subprocess, "run", side_effect=invoke):
                    check.odin_test(run)

        def optimization():
            for package in PACKAGES:
                names = functional(check.ROOT, package)
                text = f"Finished {len(names)} tests in 1ms. {success}\n"
                if package == "pixel_buffer":
                    text = ("Metal API Validation Enabled\n"
                            "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer\n"
                            + text + extra)
                check_native.audit_odin_test_output(text, package, "debug")

        def archive():
            region_evidence.audit("debug", parent_log(check.ROOT, "debug", extra=extra, success=success))

        return {"check": parent_package, "optimization": optimization, "archive": archive}

    def refused(self, reader):
        try:
            reader()
        except (check.Fail, ValueError, gate_verdicts.Reject):
            return True
        return False

    def test_every_reader_admits_clean_output(self):
        for label, reader in self.readers().items():
            with self.subTest(label):
                reader()

    def test_every_reader_refuses_each_benchmark_line(self):
        for line in BENCHMARK_LINES:
            for label, reader in self.readers(line + "\n").items():
                with self.subTest(label, line=line):
                    self.assertTrue(self.refused(reader))

    def test_every_reader_requires_the_success_sentence(self):
        for label, reader in self.readers(success=FALSE_SUCCESS).items():
            with self.subTest(label):
                self.assertTrue(self.refused(reader))

    def test_every_benchmark_line_of_the_source_is_covered(self):
        source = (check.ROOT / "pixel_buffer" / "benchmark_test.odin").read_text()
        printed = set(re.findall(r'"([A-Z][A-Z_]+) ', source))
        self.assertEqual(printed, {line.split()[0] for line in BENCHMARK_LINES})

    def test_ordinary_run_selects_the_functional_tests(self):
        with tempfile.TemporaryDirectory(dir=check.raven_output.home()) as directory:
            run, invoke = self.fake_run(directory)
            with patch.object(subprocess, "run", side_effect=invoke) as called:
                check.odin_test(run)
            for call in called.call_args_list:
                argv = call.args[0]
                package = argv[argv.index("test") + 1]
                self.assertEqual(argv[-2], "--")
                self.assertEqual(argv[-1], "-tests:" + ",".join(
                    f"{PACKAGES[package]}.{n}" for n in functional(check.ROOT, package)))
            self.assertNotIn("test_benchmark_", json.dumps([c.args[0] for c in called.call_args_list]))

    def test_benchmark_record_in_ordinary_output_is_refused(self):
        with tempfile.TemporaryDirectory(dir=check.raven_output.home()) as directory:
            run, invoke = self.fake_run(directory, "BENCH path=direct\n")
            with patch.object(subprocess, "run", side_effect=invoke), self.assertRaises(check.Fail):
                check.odin_test(run)

    def test_region_archive_follows_the_source(self):
        for mode in region_evidence.MODES:
            region_evidence.audit(mode, parent_log(check.ROOT, mode))
        names = functional(check.ROOT, "pixel_buffer")
        bench = "test_benchmark_region"
        bad = {
            "omission": parent_log(check.ROOT, "debug", {"pixel_buffer": names[1:]}),
            "substitution": parent_log(check.ROOT, "debug", {"pixel_buffer": names[1:] + ["test_not_declared"]}),
            "benchmark selected": parent_log(check.ROOT, "debug", {"pixel_buffer": names[1:] + [bench]}),
            "short completion": parent_log(check.ROOT, "debug", count={"pixel_buffer": len(names) - 1}),
            "benchmark output": parent_log(check.ROOT, "debug", extra="SAMPLES n=1\n"),
        }
        for label, text in bad.items():
            with self.subTest(label), self.assertRaises(ValueError):
                region_evidence.audit("debug", text)

    def test_an_added_test_needs_no_number_edit(self):
        with tempfile.TemporaryDirectory(dir=check.raven_output.home()) as directory:
            root = Path(directory)
            for package in PACKAGES:
                shutil.copytree(check.ROOT / package, root / package, dirs_exist_ok=True,
                                ignore=shutil.ignore_patterns("consumer", "probe", "region", "pass",
                                                              "optimization", "replay", "vectors", "__pycache__"))
            stale = parent_log(root, "debug")
            (root / "pixel_buffer" / "added_test.odin").write_text(
                "package gekko_pixel_buffer\n@(test)\ntest_added :: proc(t: ^testing.T) {}\n")
            region_evidence.audit("debug", parent_log(root, "debug"), root=root)
            with self.assertRaises(ValueError):
                region_evidence.audit("debug", stale, root=root)


class RandomTraces(unittest.TestCase):
    def test_requires_success_and_exact_count(self):
        for status, count in ((1, 100), (0, 99), (0, 101), (0, 100)):
            with self.subTest(status=status, count=count), tempfile.TemporaryDirectory(
                dir=check.raven_output.home(), prefix="trace gate."
            ) as directory:
                art = Path(directory)
                run = SimpleNamespace(art=art, env={}, log=lambda line: None, commands=[])
                for index in range(count):
                    (art / f"random{index}.itf.json").touch()
                with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], status, stdout="", stderr=""
                )) as invoke:
                    if status or count != 100:
                        with self.assertRaises(check.Fail):
                            check.random_traces(run, "unused.qnt", art)
                    else:
                        self.assertEqual(len(check.random_traces(run, "unused.qnt", art)), 100)
                    invoke.assert_called_once()
                    self.assertEqual(invoke.call_args.kwargs["cwd"], check.ROOT)
                    self.assertIn(str(art), invoke.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
