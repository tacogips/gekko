"""Prepare verification storage before any Riela command opens its first log."""
import hashlib
import os
import stat
from pathlib import Path
import subprocess

import raven_output


def prepare_raven(timeout=6500):
    env = dict(os.environ, MISE_JOBS="1")
    build = ["mise", "run", "build:raven"]
    result = subprocess.run(build, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=timeout)
    if result.returncode:
        raise ValueError(result.stdout or "Raven build failed")
    return active_home(), result.stdout or ""


def active_home():
    return raven_output.home()


def scratch_run():
    """Private mock data for route and evidence tests, without a Raven build."""
    from tempfile import TemporaryDirectory
    from odin_paths import build_dir
    return TemporaryDirectory(dir=build_dir(Path(__file__).resolve().parents[1]), prefix="run.")


def snapshot(root, paths):
    """Include uncommitted work and file replacements, even with identical bytes."""
    result = {}

    def visit(path):
        before = path.lstat()
        if stat.S_ISDIR(before.st_mode):
            for child in path.iterdir():
                if child.name not in {".git", ".raven", "__pycache__"}:
                    visit(child)
            return
        if stat.S_ISLNK(before.st_mode):
            data = os.fsencode(os.readlink(path))
        elif stat.S_ISREG(before.st_mode):
            data = path.read_bytes()
        else:
            raise ValueError(f"unexpected verification input {path}")
        if path.lstat().st_ctime_ns != before.st_ctime_ns:
            raise ValueError(f"input changed during snapshot {path}")
        result[str(path.relative_to(root))] = (before.st_ino, before.st_ctime_ns,
                                               hashlib.sha256(data).hexdigest())

    for name in paths:
        visit(root / name)
    return result


def unchanged(before, after):
    changed = sorted(key for key in before.keys() | after.keys()
                     if before.get(key) != after.get(key))
    if changed:
        raise ValueError("inputs changed during verification: " + ", ".join(changed[:10]))
