#!/usr/bin/env python3
"""Verify AppKit Command characters, text field routing and the plain-key rule."""

import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import check_runner
import fault_controls
import gate_verdicts
import raven_output
import shared_build

TASK = "verify:command-keys"
KEYS = "tests/command_keys"
FIELD = "tests/text_field"
TRANSLATION = "ime/command_key.odin"
IME = "ime"
ASCII = "ime/ascii_key.odin"
TESTS = {
    KEYS: ("command_keys_test", (
        "no_value", "chosen_characters", "layouts", "appkit_uses_the_command_plane",
    ), ()),
    FIELD: ("text_field_tests", (
        "key_equivalents_use_the_shortcuts", "key_equivalents_obey_permit",
        "shortcuts_read_the_command_character",
    ), ("-define:TEXT_FIELD_COUNT_WORK=true",)),
    IME: ("gekko_ime", (
        "ascii_layouts", "ascii_dead_key", "ascii_no_value", "ascii_uses_the_ascii_layout",
    ), ()),
}
MUTANTS = (
    ("plain-character", FIELD,
     'chars := intrinsics.objc_send(^NS.String, o, "charactersByApplyingModifiers:", COMMAND | (flags & SHIFT))',
     '_ = flags\n\tchars := intrinsics.objc_send(^NS.String, o, "charactersIgnoringModifiers")',
     "shortcuts_read_the_command_character", "kana undo is handled"),
    ("lost-shift", KEYS, "COMMAND | (flags & SHIFT)", "COMMAND | (flags & 0)",
     "chosen_characters", "asked 100000"),
    ("all-modifiers", KEYS, "COMMAND | (flags & SHIFT)", "COMMAND | flags",
     "chosen_characters", "asked 140000"),
    ("half-a-character", KEYS, "if unit >= 0xD800 && unit <= 0xDFFF do return",
     "if unit > 0xFFFE do return", "no_value", "lone high surrogate"),
    ("ascii-command-plane", IME, "SHIFT_STATE if shift else 0,", "(SHIFT_STATE if shift else 0) | 1,",
     "ascii_layouts", "Dvorak - QWERTY Command code 4"),
    ("ascii-lost-shift", IME, "& SHIFT_FLAG != 0", "& (SHIFT_FLAG & 0) != 0",
     "ascii_uses_the_ascii_layout", "flags 20000"),
    ("ascii-dead-key", IME, "NO_DEAD_KEYS, &dead", "NO_DEAD_KEYS & 0, &dead",
     "ascii_dead_key", "circumflex"),
)


def mutated(package):
    """The source file that the controls of this test package change."""
    return ASCII if package == IME else TRANSLATION


def stage_mutant(root, rel, before, after):
    """Stage the mutated file and link the remaining sources into its private tree."""
    rel = Path(rel)
    root.mkdir()
    current = Path()
    for component in rel.parts:
        for entry in (ROOT / current).iterdir():
            if not entry.name.startswith(".") and entry.name != component:
                (root / current / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
        current /= component
        if current != rel:
            (root / current).mkdir()
    (root / rel).write_text((ROOT / rel).read_text().replace(before, after, 1))


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.scratch = Path(scratch)
        self.env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch, NO_COLOR="1")
        self.builds = shared_build.Builds()

    def execute(self, label, args, expected=0):
        argv = list(map(str, args))
        log = self.evidence / f"{label}.log"
        with log.open("w") as output:
            output.write(f"$ {shlex.join(argv)}\n")
            output.flush()
            with subprocess.Popen(argv, cwd=ROOT, env=self.env, stdout=output,
                                  stderr=subprocess.STDOUT, process_group=0) as child:
                try:
                    status = child.wait(timeout=shared_build.CHILD_SECONDS)
                except BaseException as error:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    status = child.wait()
                    output.write(f"\n--- EXIT {status} ({type(error).__name__}) ---\n")
                    raise
            output.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}. See {log}")
        return log.read_text(errors="replace")

    def test(self, package, mode, control=None):
        namespace, names, extra = TESTS[package]
        flags = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                 f"-o:{mode}", "-build-mode:test", "-define:ODIN_TEST_INLINE=true",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", *extra)
        label = f"{package.replace('/', '-')}-{mode}"
        root = ROOT
        if control is not None:
            key, _, before, after, test, assertion = control
            label = f"mut-{key}-{mode}"
            root = self.scratch / f"source-{key}-{mode}"
            stage_mutant(root, mutated(package), before, after)
            names = (test,)

        def build():
            binary = self.evidence / f"{label}.bin"
            self.execute(f"{label}-build", ["odin", "build", root / package, *flags, f"-out:{binary}"])
            return binary

        binary = self.builds.get(root, package, flags, build)
        output = self.execute(label, gate_verdicts.selection_argv(binary, namespace, names),
                              expected=0 if control is None else 1)
        gate_verdicts.tests_ran(output, names)
        if control is None:
            if "All tests were successful." not in output:
                raise gate_verdicts.Reject(f"{label}: missing test success receipt")
        elif "The test failed" not in output or not any(
                f":{test}()]" in line and assertion in line for line in output.splitlines()):
            raise gate_verdicts.Reject(f"{label}: missing targeted failure {assertion!r}")

    def source_rule(self):
        fixture = self.scratch / "source-rule"
        fixture.mkdir()
        argv = [sys.executable, "-B", ROOT / KEYS / "check_key_reads.py"]
        self.execute("source-empty", [*argv, fixture], expected=2)
        source = fixture / "reads.odin"
        source.write_text('send("charactersIgnoringModifiers")\n'
                          'event->charactersIgnoringModifiers()\n'
                          'send("charactersIgnoringModifiers") // plain key: \n'
                          'event->charactersIgnoringModifiers\n'
                          '  ()\n'
                          'use_typing() // plain key: this reason applies to this line only\n'
                          'send("charactersIgnoringModifiers")\n'
                          'quote := \'"\'\n'
                          'send(`charactersIgnoringModifiers`)\n')
        output = self.execute("source-refused", [*argv, fixture], expected=1)
        if re.findall(r"^reads\.odin:(\d+):", output, re.M) != ["1", "2", "3", "4", "7", "9"]:
            raise gate_verdicts.Reject("source rule rejected the wrong lines")
        source.write_text('// plain key: feeds typing\n'
                          'send("charactersIgnoringModifiers")\n'
                          'event->charactersIgnoringModifiers() // plain key: feeds Vim input\n'
                          '// send("charactersIgnoringModifiers")\n'
                          '/* /* " */ send("charactersIgnoringModifiers") */\n'
                          'send("keyEventWithType:charactersIgnoringModifiers:keyCode:")\n')
        (fixture / "fixture_test.odin").write_text('send("charactersIgnoringModifiers")\n')
        self.execute("source-allowed", [*argv, fixture])
        self.execute("source-checkout", [*argv, ROOT])


def main():
    evidence = Path(tempfile.mkdtemp(dir=raven_output.home(), prefix="command-keys."))
    print(f"Command key evidence: {evidence}", flush=True)
    failure = None
    try:
        root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT,
                              check=True, capture_output=True, text=True,
                              timeout=shared_build.CHILD_SECONDS).stdout.strip()
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()
            jobs = [(f"{pkg}-{mode}", lambda p=pkg, m=mode: check.test(p, m))
                    for mode in modes for pkg in TESTS]
            check_runner.parallel([*jobs, ("source rule", check.source_rule)], width=3)

            def controls():
                check_runner.parallel([(f"{spec[0]}-{mode}",
                                        lambda s=spec, m=mode: check.test(s[1], m, s))
                                       for mode in modes for spec in MUTANTS], width=3)

            anchors = [fault_controls.Anchor(key, mutated(package), before)
                       for key, package, before, *_ in MUTANTS]
            fault_controls.gate(TASK, len(jobs) + 1, anchors, controls, root=ROOT)
    except Exception as error:
        failure = str(error)
        print(failure, file=sys.stderr)
    finally:
        (evidence / "manifest.json").write_text(json.dumps({
            "exit": int(failure is not None), "error": failure,
            "logs": sorted(str(path) for path in evidence.glob("*.log")),
        }, indent=2) + "\n")
    return int(failure is not None)


if __name__ == "__main__":
    sys.exit(main())
