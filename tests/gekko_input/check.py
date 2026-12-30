"""Window input tests and mutation controls. No window is ordered or shown."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import check_modes  # noqa: E402
import raven_output  # noqa: E402
import gate_verdicts  # noqa: E402

TESTS = (
    "pinch_phase_table",
    "pinch_reads_a_native_event",
    "extra_hooks_deliver_and_stop",
    "buttons_keep_the_name",
    "extra_events_without_a_hook_go_on",
    "installer_keeps_its_own_methods",
    "cursor_resolve_table",
    "cursor_sequences",
    "cursor_is_restored",
    "cursor_refuses_bad_input",
    "cursor_unattended_decides_only",
)
TIMEOUT = 1800
INSTALLER = """	if !add_extra_input(c, super) {
		ObjC.objc_disposeClassPair(c)
		return nil, .Method
	}
"""
FORWARD = "\t\tif w.hooks.button == nil && deliverable(w) {super_event(self, sel, event)}\n"
CONTROLS = {
    "installer-order": ("classes.odin", "installer_keeps_its_own_methods", "installer must keep its input methods"),
    "stop-restore": ("session.odin", "cursor_is_restored", "cursor must restore the arrow on Stop"),
    "region-order": ("cursor.odin", "cursor_resolve_table", "cursor decision at"),
    "forwarding": ("buttons_darwin.odin", "extra_events_without_a_hook_go_on",
                   "next responder must receive the original event"),
}


def replace_once(source, old, new):
    if source.count(old) != 1:
        raise RuntimeError(f"expected one mutation anchor: {old!r}")
    return source.replace(old, new, 1)


def mutate(name, source):
    if name == "installer-order":
        return replace_once(replace_once(source, INSTALLER, ""),
                            "\tif installer != nil {\n", INSTALLER + "\tif installer != nil {\n")
    if name == "stop-restore":
        return replace_once(source, "\twindow_cursor_end(w)\n", "")
    if name == "region-order":
        return replace_once(source, "for i := s.count; i > 0; i -= 1 {\n\t\tr := s.regions[i - 1]",
                            "for i in 0 ..< s.count {\n\t\tr := s.regions[i]")
    if name == "forwarding":
        return replace_once(source, FORWARD, "")
    raise ValueError(name)


def run(log, argv, env):
    argv = list(map(str, argv))
    with log.open("w") as file:
        print("$ " + shlex.join(argv), file=file, flush=True)
        try:
            status = subprocess.run(
                argv, cwd=REPO, env=env, stdout=file, stderr=subprocess.STDOUT,
                timeout=TIMEOUT,
            ).returncode
        except subprocess.TimeoutExpired:
            status = 124
        except OSError as error:
            print(error, file=file)
            status = 127
        print(f"\n--- EXIT {status} ---", file=file)
    return status, log.read_text(errors="replace")


def build(root, mode, label, evidence, env):
    exe = evidence / label
    log = evidence / f"{label}-build.log"
    rc, output = run(log, [
        "odin", "build", root / "window", "-build-mode:test", "-vet", f"-o:{mode}",
        "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:WINDOW_HIDDEN_PRESENTATION=true",
        f"-out:{exe}",
    ], env)
    if rc != 0 or re.search(r"\bWarning:", output):
        raise RuntimeError(f"vet/build exit {rc}: {log}")
    return exe


def test(exe, names, env, rejected=None):
    log = exe.with_name(exe.name + "-run.log")
    rc, output = run(log, gate_verdicts.selection_argv(exe, "window", names), env)
    try:
        gate_verdicts.tests_ran(output, names)
        if re.search(r"(?i)memory leak|bad free|incorrect free|skipp", output):
            raise RuntimeError("memory or skip diagnostic")
        if rejected is None:
            if rc != 0 or not re.search(r"(All tests were|The test was) successful\.", output):
                raise RuntimeError("expected passing tests")
        elif rc != 1 or "The test failed" not in output or rejected not in output:
            raise RuntimeError(f"expected the designated assertion to fail ({rejected})")
    except (RuntimeError, gate_verdicts.Reject) as error:
        raise RuntimeError(f"{error}, exit {rc}: {log}") from error


def baseline(mode, evidence, env):
    test(build(REPO, mode, f"inputs-{mode}", evidence, env), TESTS, env)


def control(name, mode, evidence, env):
    root = evidence / name
    root.mkdir()
    shutil.copytree(REPO / "window", root / "window")
    for path in REPO.iterdir():
        if path.is_dir() and not path.name.startswith(".") and path.name != "window":
            (root / path.name).symlink_to(path, target_is_directory=True)
    filename, target, diagnostic = CONTROLS[name]
    path = root / "window" / filename
    path.write_text(mutate(name, path.read_text()))
    test(build(root, mode, f"mutant-{name}", evidence, env), [target], env, diagnostic)


def pinned_sources():
    result = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cwd=REPO, check=True, capture_output=True, timeout=TIMEOUT,
    )
    paths = {REPO / os.fsdecode(name) for name in result.stdout.split(b"\0") if name}
    return {path: hashlib.sha256(path.read_bytes()).digest() for path in paths if path.is_file()}


def main():
    modes = check_modes.modes()
    build_root = subprocess.run(
        [sys.executable, "-B", REPO / "scripts/odin_paths.py"],
        cwd=REPO, check=True, capture_output=True, text=True, timeout=TIMEOUT,
    ).stdout.strip()
    evidence_root = raven_output.home()
    evidence_root.mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="gekko-input.", dir=evidence_root))
    print(f"evidence: {evidence}", flush=True)
    status = 1
    try:
        with tempfile.TemporaryDirectory(prefix="run.", dir=build_root) as scratch:
            env = os.environ | dict.fromkeys(("TMPDIR", "TMP", "TEMP"), scratch)
            pinned = pinned_sources()
            with ThreadPoolExecutor(max_workers=3) as pool:
                list(pool.map(lambda mode: baseline(mode, evidence, env), modes))
                list(pool.map(lambda name: control(name, modes[0], evidence, env), CONTROLS))
            if pinned != pinned_sources():
                raise RuntimeError("checkout sources changed during the check")
        status = 0
        print(f"checked {len(TESTS)} tests per mode and {len(CONTROLS)} controls")
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
    finally:
        (evidence / "exit.log").write_text(f"--- EXIT {status} ---\n")
    return status


if __name__ == "__main__":
    sys.exit(main())
