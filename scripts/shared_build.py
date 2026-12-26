"""Load limits and compile reuse shared by the check drivers.

A compile is reused only when the flags and every source file it can read are byte equal, so a
mutated copy always gets its own binary and an unchanged copy gets the one already built.
"""

import hashlib
import os
import re
import threading
from pathlib import Path

WIDTH = 2  # live children of one driver, across all of its nested pools
CHILD_SECONDS = 1800  # process limit; application and scenario deadlines stay separate
SLOTS = threading.BoundedSemaphore(WIDTH)

SOURCES = (".odin", ".metal", ".h", ".m", ".c")
IMPORT = re.compile(r'(?m)^[ \t]*(?:foreign[ \t]+)?import[ \t]+(?:\w+[ \t]+)?"([^"]+)"')
LOAD = re.compile(r'#load(?:_hash|_directory)?\(\s*"([^"]+)"')


def closure_digest(root, package, collections=None):
    """Digest of the files of `package` under `root` and of everything it imports or loads.

    Paths enter relative to `root`, so two equal trees agree. Symlinks are not resolved: a
    copy that links an unchanged directory reads the same bytes through it."""
    root = os.path.abspath(root)
    roots = {"gekko": root, **{k: os.path.abspath(v) for k, v in (collections or {}).items()}}
    files, folders = set(), set()
    pending = [os.path.normpath(os.path.join(root, package))]
    while pending:
        folder = pending.pop()
        if folder in folders:
            continue
        folders.add(folder)
        sources = sorted(p for p in Path(folder).iterdir() if p.is_file() and p.suffix in SOURCES)
        if not sources:
            raise ValueError(f"no sources in {folder}")
        for path in sources:
            files.add(str(path))
            if path.suffix != ".odin":
                continue
            text = path.read_text()
            for target in LOAD.findall(text):
                loaded = Path(os.path.normpath(os.path.join(folder, target)))
                files.update(str(p) for p in (loaded.iterdir() if loaded.is_dir() else [loaded]) if p.is_file())
            for target in IMPORT.findall(text):
                name, colon, rest = target.partition(":")
                if colon:
                    if name in ("core", "base", "vendor", "system"):
                        continue
                    if name not in roots:
                        raise ValueError(f"{path}: unknown collection in {target!r}")
                    next_path = os.path.normpath(os.path.join(roots[name], rest))
                else:
                    next_path = os.path.normpath(os.path.join(folder, target))
                if os.path.isdir(next_path):
                    pending.append(next_path)
                elif os.path.isfile(next_path):
                    files.add(next_path)
                elif os.path.sep in target:  # a system library has no path
                    raise ValueError(f"{path}: missing import {target!r}")
    digest = hashlib.sha256()
    for path in sorted(files, key=lambda p: os.path.relpath(p, root)):
        data = Path(path).read_bytes()
        digest.update(f"{os.path.relpath(path, root)}\0{len(data)}\0".encode() + data)
    return digest.hexdigest()


class Builds:
    """One build per (source closure, flags). A failed build is not retried."""

    def __init__(self):
        self.lock = threading.Lock()
        self.made = {}

    def get(self, root, package, flags, build, collections=None):
        """Returns what `build()` returned for these sources and flags, calling it once."""
        digest = closure_digest(root, package, collections)
        key = (str(package), digest, tuple(str(f) for f in flags))
        with self.lock:
            slot = self.made.setdefault(key, {"lock": threading.Lock()})
        with slot["lock"]:
            if "error" in slot:
                raise slot["error"]
            if "value" not in slot:
                try:
                    value = build()
                    if closure_digest(root, package, collections) != digest:
                        raise ValueError(f"sources of {package} changed while they were compiled")
                except Exception as error:
                    slot["error"] = error
                    raise
                slot["value"] = value
            return slot["value"]
