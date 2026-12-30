"""The build:raven task under overlap, replacement and failure.

The run lines come from mise.toml and run in a disposable project against a fake
compiler, which writes its output in place and slowly, as a linker may. Overlap is
observed, not timed: the first compiler holds its half-written image until the second
build has found the lock held. Two damaged copies of scripts/build_once.py, one without
the lock and one publishing in place, must be caught by the same cases.
"""
import io
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
from shared_build import CHILD_SECONDS as TIMEOUT  # noqa: E402

TASK, DEST = "build:raven", ".raven/raven"
ALIASES = ("raven-ir", "raven-lean", "raven-quint")
# name: (anchor, replacement) in scripts/build_once.py
DAMAGE = {
    "no-lock": ("fcntl.flock(lock, fcntl.LOCK_EX)", "pass"),
    "in-place": ("staged = Path(private) / dest.name", "dest.parent.mkdir(exist_ok=True)\n        staged = dest"),
}

# The fake compiler logs each call, writes half an image, waits for the gate and
# writes the rest. The image is a script that can install and link itself.
FAKE_ODIN = r'''#!{python}
import os, sys, time
from pathlib import Path
if sys.argv[1] == "version":
    print("fake 1")
    sys.exit(0)
state = Path(os.environ["FAKE_STATE"])
out = next(a[5:] for a in sys.argv if a.startswith("-out:"))
package = sys.argv[2]
with open(state / "calls", "a") as log:
    log.write(package + "\n")
source = Path(package, "main.odin").read_text().strip()
image = """#!/bin/sh
case "$1" in
  builds) echo "$2" >> "$FAKE_STATE/placement" && mkdir -p .raven ;;
  install) mkdir -p "$2" && cp "$0" "$2/raven.new.$$" && mv "$2/raven.new.$$" "$2/raven" && "$2/raven" self-link "$2" ;;
  self-link) for a in raven-ir raven-lean raven-quint; do ln -sf raven "$2/$a"; done ;;
  wait) touch "$2.ready"; while [ ! -e "$2" ]; do sleep 0.02; done; echo "waited VERSION" ;;
  *) echo VERSION ;;
esac
""".replace("VERSION", source)
with open(out, "w") as stream:
    stream.write(image[:40])
    stream.flush()
    (state / "half").touch()
    deadline = time.time() + {timeout}
    while (state / "hold").exists():
        if time.time() > deadline:
            sys.exit("fake compiler: the hold was never released")
        time.sleep(0.02)
    if os.environ.get("FAKE_FAIL"):
        sys.exit(3)
    stream.write(image[40:])
os.chmod(out, 0o755)
'''

# Loaded by the Python of every build: it reports a lock that another process holds
# and then waits for it as the caller asked.
OBSERVE_LOCK = r'''
import fcntl, os
from pathlib import Path
_flock = fcntl.flock
def flock(file, operation):
    if operation == fcntl.LOCK_EX:
        try:
            return _flock(file, operation | fcntl.LOCK_NB)
        except BlockingIOError:
            (Path(os.environ["FAKE_STATE"]) / "contended").touch()
    return _flock(file, operation)
fcntl.flock = flock
'''


class BuildOnce(unittest.TestCase):
    damage = None

    def setUp(self):
        holder = tempfile.TemporaryDirectory(prefix="build once ")
        self.addCleanup(holder.cleanup)
        self.project = Path(holder.name).resolve()
        self.state = self.project / "state"
        for part in ("state", "tools", "scripts", "vendor/raven/cli", "vendor/raven/formal",
                     "vendor/raven/support", "vendor/raven/quint-odin", "vendor/raven/ir/args",
                     "vendor/raven/ir/cmd", "vendor/raven/ir/kernel", "vendor/raven/lean-odin",
                     "vendor/raven/tests/parity_native/spec"):
            (self.project / part).mkdir(parents=True, exist_ok=True)
        builder = (ROOT / "scripts/build_once.py").read_text()
        if self.damage:
            anchor, replacement = DAMAGE[self.damage]
            self.assertEqual(builder.count(anchor), 1, anchor)
            builder = builder.replace(anchor, replacement)
        (self.project / "scripts/build_once.py").write_text(builder)
        shutil.copyfile(ROOT / "scripts/odin_paths.py", self.project / "scripts/odin_paths.py")
        for name in ("cli/main.odin", "cli/raven-builds.md", "formal/formal.odin", "support/support.odin",
                     "quint-odin/replay.odin", "ir/ir.odin", "ir/args/args.odin", "ir/cmd/cmd.odin",
                     "ir/kernel/kernel.odin", "lean-odin/Audit.lean", "lean-odin/runtime.c",
                     "tests/parity_native/spec/spec.odin"):
            (self.project / "vendor/raven" / name).write_text("vendor-v1\n")
        tool = self.project / "tools/odin"
        tool.write_text(FAKE_ODIN.replace("{python}", sys.executable).replace("{timeout}", str(TIMEOUT)))
        tool.chmod(0o755)
        (self.project / "tools/sitecustomize.py").write_text(OBSERVE_LOCK)
        self.env = dict(os.environ, FAKE_STATE=str(self.state), PYTHONPATH=str(tool.parent),
                        ODIN_BUILD_ROOT=str(self.project / "scratch"),
                        PATH=f"{tool.parent}{os.pathsep}{os.environ['PATH']}")
        self.env.pop("FAKE_FAIL", None)
        self.env.pop("GEKKO_RAVEN_PLACEMENT", None)
        self.tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        self.started = []
        self.addCleanup(self.reap)

    def reap(self):
        """End what a failed case left running: the whole group, build and compiler too."""
        for process in self.started:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            process.communicate(timeout=TIMEOUT)

    def start(self, **env):
        run = self.tasks[TASK]["run"]
        script = "\n".join(["set -e", *([run] if isinstance(run, str) else run)])
        process = subprocess.Popen(["sh", "-c", script], cwd=self.project, env=dict(self.env, **env),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.started.append(process)
        return process

    def finish(self, process):
        output, _ = process.communicate(timeout=TIMEOUT)
        return process.returncode, output

    def build(self, **env):
        code, output = self.finish(self.start(**env))
        self.assertEqual(code, 0, output)

    def calls(self):
        log = self.state / "calls"
        return len(log.read_text().splitlines()) if log.exists() else 0

    def launch(self):
        return subprocess.check_output([str(self.project / DEST)], text=True, timeout=TIMEOUT).strip()

    def change(self, version):
        (self.project / "vendor/raven/cli/main.odin").write_text(version + "\n")

    def wait_for(self, path):
        deadline = time.time() + TIMEOUT
        while not path.exists():
            self.assertLess(time.time(), deadline, f"{path} never appeared")
            time.sleep(0.02)

    def wait_for_contention(self, second, before):
        """Until the second build finds the lock held. Passing it by or never reaching it fails."""
        deadline = time.time() + TIMEOUT
        while not (self.state / "contended").exists():
            self.assertEqual(self.calls() - before, 1, "the second build reached the compiler beside the first")
            self.assertIsNone(second.poll(), "the second build ended without meeting the held lock")
            self.assertLess(time.time(), deadline, "the second build never met the held lock")
            time.sleep(0.02)

    def test_overlapping_first_builds_compile_once(self):
        (self.state / "hold").touch()
        first = self.start()
        self.wait_for(self.state / "half")
        # The image is half written: nothing may be published yet.
        self.assertFalse((self.project / DEST).exists(), "a partial image was published")
        second = self.start()
        self.wait_for_contention(second, 0)
        self.assertFalse((self.project / DEST).exists(), "a partial image was published")
        (self.state / "hold").unlink()
        for process in (first, second):
            code, output = self.finish(process)
            self.assertEqual(code, 0, output)
        self.assertEqual(self.calls(), 1)
        self.assertTrue(self.launch().endswith("v1"))

    def test_replacement_keeps_the_running_image_and_reruns_compile_nothing(self):
        self.build()
        path = self.project / DEST
        old_bytes, old_inode = path.read_bytes(), path.stat().st_ino
        gate = self.state / "release"
        running = subprocess.Popen([str(path), "wait", str(gate)], stdout=subprocess.PIPE, text=True,
                                   start_new_session=True)
        self.started.append(running)
        self.wait_for(Path(f"{gate}.ready"))  # the old image is open and running
        with open(path, "rb") as held:
            self.change("next-v2")
            (self.state / "half").unlink(missing_ok=True)
            (self.state / "hold").touch()
            update = self.start()
            self.wait_for(self.state / "half")
            self.assertEqual((path.read_bytes(), path.stat().st_ino), (old_bytes, old_inode),
                             "the published image changed under the compiler")
            (self.state / "hold").unlink()
            code, output = self.finish(update)
            self.assertEqual(code, 0, output)
            self.assertEqual((os.fstat(held.fileno()).st_ino, held.read()), (old_inode, old_bytes))
        gate.touch()
        self.assertTrue(running.communicate(timeout=TIMEOUT)[0].strip().endswith("v1"))
        self.assertEqual(running.returncode, 0)
        self.assertEqual(self.launch(), "next-v2")
        before, inode = self.calls(), path.stat().st_ino
        self.build()
        self.build()
        self.assertEqual((self.calls(), path.stat().st_ino), (before, inode))

    def test_failed_build_preserves_the_old_image_and_the_next_one_retries(self):
        self.build()
        path = self.project / DEST
        old = path.read_bytes(), path.stat().st_ino
        self.change("next-v2")
        code, output = self.finish(self.start(FAKE_FAIL="1"))
        self.assertNotEqual(code, 0, output)
        self.assertEqual((path.read_bytes(), path.stat().st_ino), old, "a failed build replaced the image")
        self.build()
        self.assertEqual(self.launch(), "next-v2")
        self.assertEqual(self.calls(), 3)

    def test_input_changed_under_the_compiler_is_built_again(self):
        (self.state / "hold").touch()
        first = self.start()
        self.wait_for(self.state / "half")
        self.change("late-v2")
        (self.state / "hold").unlink()
        code, output = self.finish(first)
        self.assertEqual(code, 0, output)
        self.build()
        self.assertEqual((self.calls(), self.launch()), (2, "late-v2"))
        self.build()
        self.assertEqual(self.calls(), 2)

    def test_migrate_bootstraps_before_publishing_the_cli(self):
        self.build(GEKKO_RAVEN_PLACEMENT="migrate")
        self.assertEqual((self.state / "placement").read_text().splitlines(), ["migrate"])
        self.assertEqual(self.launch(), "vendor-v1")

    def test_clean_bootstrap_links_aliases_and_restores_a_missing_one(self):
        self.assertFalse((self.project / ".raven").exists())
        self.build()
        for name in ALIASES:
            self.assertTrue(os.path.samefile(self.project / ".raven" / name, self.project / DEST), name)
        for name in ALIASES:
            (self.project / ".raven" / name).unlink()
            self.build()
            self.assertTrue(os.path.samefile(self.project / ".raven" / name, self.project / DEST), name)
        self.assertEqual(self.calls(), 1)


class DamagedBuilder(unittest.TestCase):
    """The cases above must fail, for the named reason, against each damaged copy."""

    def caught(self, damage, case, reason):
        damaged = type("Damaged", (BuildOnce,), {"damage": damage})(case)
        result = unittest.TextTestRunner(stream=io.StringIO()).run(damaged)
        self.assertEqual((result.testsRun, len(result.failures), len(result.errors)), (1, 1, 0), result.errors)
        self.assertRegex(result.failures[0][1], reason)
        for process in damaged.started:
            self.assertIsNotNone(process.poll(), "a child survived its case")

    def test_missing_lock_is_caught(self):
        self.caught("no-lock", "test_overlapping_first_builds_compile_once",
                    "reached the compiler beside the first|without meeting the held lock")

    def test_publishing_in_place_is_caught(self):
        self.caught("in-place", "test_overlapping_first_builds_compile_once", "a partial image was published")
        self.caught("in-place", "test_replacement_keeps_the_running_image_and_reruns_compile_nothing",
                    "changed under the compiler")
        self.caught("in-place", "test_failed_build_preserves_the_old_image_and_the_next_one_retries",
                    "a failed build replaced the image")


if __name__ == "__main__":
    unittest.main()
