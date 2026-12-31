"""Small repositories, a stub mise and a stub odin for the check runner tests."""
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = Path(__file__).resolve().parent / "fixture"
# A mutation control points this at its edited copy.
RUNNER = Path(os.environ.get("CHECK_RUNNER_UNDER_TEST") or ROOT / "scripts" / "check_runner.py")
PYTHON = sys.executable

MISE = f"""#!{PYTHON}
import json, os, sys
from pathlib import Path
here = Path(__file__).resolve().parent
if sys.argv[1:2] == ["ls"]:
    version = (here / "version").read_text().strip()
    config = os.path.join(os.getcwd(), "mise.toml")
    print(json.dumps({{"tool": [{{"version": version, "install_path": str(here / "tool"),
                                 "source": {{"path": config}}}}], "python-executable": [
                          {{"version": sys.version.split()[0], "install_path": sys.executable,
                            "source": {{"path": config}}}}], "python": [
                          {{"version": sys.version.split()[0], "install_path": sys.base_prefix,
                            "source": {{"path": config}}}}]}}))
elif sys.argv[1:2] == ["bin-paths"]:
    print(here / "tool" / "bin")
    print(Path(sys.base_prefix) / "bin")
elif sys.argv[1:] == ["where", "extra@1"]:
    print(here / "extra")
else:
    sys.exit(2)
"""

ODIN = f"""#!{PYTHON}
import json, sys, time
from pathlib import Path
here = Path(__file__).resolve().parent
options = dict(a[1:].split(":", 1) for a in sys.argv if a.startswith("-out:") or a.startswith("-export-dependencies-file:"))
with open(here / "compiles", "a") as f:
    f.write("compile\\n")
out = Path(options["out"])
out.write_bytes(b"half")
delay = here / "delay"
if delay.exists():
    time.sleep(float(delay.read_text()))
out.write_bytes(("#!/bin/sh\\n# " + " ".join(sys.argv[2:-3]) + "\\n").encode())
out.chmod(0o755)
Path(options["export-dependencies-file"]).write_text(json.dumps({{"source_files": [], "load_files": []}}))
"""


def script(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def alive(pid):
    done = subprocess.run(["ps", "-o", "state=", "-p", str(pid)], capture_output=True, text=True)
    return bool(done.stdout.strip()) and not done.stdout.strip().startswith("Z")


def wait_for(condition, seconds=60, what="condition"):
    end = time.time() + seconds
    while time.time() < end:
        if condition():
            return
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {what}")


class Case(unittest.TestCase):
    """One private build root, tool directory and outside directory per test."""

    controls = None
    release = None  # the ODIN_CHECK_RELEASE of the runner under test; None leaves it unset

    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix="check-test.")).resolve()
        self.addCleanup(self.remove)
        self.out, self.tools, self.build = self.base / "out", self.base / "tools", self.base / "build"
        for path in (self.out, self.tools / "tool" / "bin", self.build):
            path.mkdir(parents=True)
        script(self.tools / "mise", MISE)
        (self.tools / "version").write_text("1.0\n")
        self.slots(2)
        self.processes = []

    def remove(self):
        for proc in getattr(self, "processes", []):
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            for stream in (proc.stdout, proc.stderr):
                if stream:
                    stream.close()
        for current, _, _ in os.walk(self.base):
            os.chmod(current, 0o700)
        shutil.rmtree(self.base, ignore_errors=True)

    def slots(self, count):
        (self.build / "check-runner").mkdir(exist_ok=True)
        (self.build / "check-runner" / "slots").write_text(f"{count}\n")

    def env(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("CHECK_") and k not in ("ODIN_CHECK_RELEASE", "ODIN_CHECK_CONTROLS")}
        if self.release is not None:
            env["ODIN_CHECK_RELEASE"] = self.release
        if self.controls is not None:
            env["ODIN_CHECK_CONTROLS"] = self.controls
        env.update(PATH=f"{self.tools}{os.pathsep}/usr/bin:/bin:/usr/sbin:/sbin",
                   ODIN_BUILD_ROOT=str(self.build), PYTHONDONTWRITEBYTECODE="1")
        return env

    def mark(self, name):
        """A shell entry that records one execution outside the repository."""
        return f"echo {name} >> '{self.out}/runs'"

    def runs(self):
        path = self.out / "runs"
        return path.read_text().split() if path.exists() else []

    def clear(self):
        (self.out / "runs").unlink(missing_ok=True)

    def repo(self, tasks, config="", files=None, suite=None, name="repo"):
        """tasks: {name: (run entries, depends)} or a raw toml string."""
        repo = self.base / name
        (repo / "scripts").mkdir(parents=True)
        shutil.copy(RUNNER, repo / "scripts" / "check_runner.py")
        for path, text in (files or {}).items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        if isinstance(tasks, str):
            body = tasks
        else:
            body = ""
            for task, (run, depends) in tasks.items():
                body += f'[tasks."{task}"]\nrun = [{", ".join(toml(r) for r in run)}]\n'
                body += f'depends = [{", ".join(toml(d) for d in depends)}]\n'
        members = suite if suite is not None else [t for t in tasks] if isinstance(tasks, dict) else []
        body += f'[tasks.test]\ndepends = [{", ".join(toml(m) for m in members)}]\n'
        (repo / "mise.toml").write_text(body)
        (repo / "check-runner.toml").write_text(f'project = "{name}"\n' + config)
        self.git(repo, "init", "-q")
        self.commit(repo)
        return repo

    def git(self, repo, *args):
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@localhost",
                        "-c", "protocol.file.allow=always", *args], check=True, capture_output=True)

    def commit(self, repo):
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "fixture")

    def command(self, repo, *args):
        return [PYTHON, "-B", str(repo / "scripts" / "check_runner.py"), "run", *args]

    def run_check(self, repo, *args, code=0):
        done = subprocess.run(self.command(repo, *args), cwd=repo, env=self.env(), capture_output=True, text=True,
                              timeout=1800)
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def start(self, repo, *args):
        proc = subprocess.Popen(self.command(repo, *args), cwd=repo, env=self.env(), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)
        self.processes.append(proc)
        return proc

    def records(self, project="repo"):
        return sorted((self.build / "check-runner" / "passes" / project).glob("*/*.json"))


def toml(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def kill(pid, sig=signal.SIGKILL):
    os.kill(pid, sig)
