"""Build one shared tool executable safely when several tasks want it at once.

Usage: build_once.py --out DEST [--install [--placement prepare|migrate]] --input PATTERN... -- COMMAND... {out}

The command compiles into a private directory. Only a successful build is
published by atomic rename, so a running old image keeps its bytes and a
failed build leaves the previous executable in place. Competing calls take
one lock and recheck freshness inside it. Unchanged inputs compile nothing.

With --install, stage the Raven CLI in the checkout's Odin scratch directory.
The CLI prepares or migrates the output directory before installing itself
and its aliases there.
"""
import argparse
import fcntl
import glob
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from odin_paths import build_dir

ALIASES = ("raven-ir", "raven-lean", "raven-quint")


def file_digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def fingerprint(patterns, command):
    """The compiler, the command and the bytes of every input."""
    digest = hashlib.sha256()
    version = subprocess.run([command[0], "version"], check=True, capture_output=True).stdout
    for item in [version, *(arg.encode() for arg in command)]:
        digest.update(len(item).to_bytes(8, "big") + item)
    for pattern in patterns:
        names = sorted(glob.glob(pattern))
        if not names:
            raise SystemExit(f"build_once: no input matches {pattern}")
        for name in names:
            digest.update(f"{name}\0{file_digest(name)}\0".encode())
    return digest.hexdigest()


def fresh(dest, stamp, wanted):
    """True when DEST is exactly what a build of these inputs published."""
    if not (dest.is_file() and stamp.is_file()):
        return False
    return stamp.read_text().split() == [wanted, file_digest(dest)]


def aliases_linked(dest):
    return all((dest.parent / name).exists() and os.path.samefile(dest.parent / name, dest)
               for name in ALIASES)


def build(dest, stamp, patterns, command, placement, wanted, scratch):
    with tempfile.TemporaryDirectory(dir=scratch, prefix="run.") as private:
        staged = Path(private) / dest.name
        code = subprocess.run([arg.replace("{out}", str(staged)) for arg in command]).returncode
        if code:
            return code
        if not staged.is_file():
            print(f"build_once: {command[0]} succeeded without writing {dest}", file=sys.stderr)
            return 1
        if placement:
            code = subprocess.run([str(staged), "builds", placement]).returncode
            if code:
                return code
            code = subprocess.run([str(staged), "install", str(dest.parent)]).returncode
            if code:
                return code
        else:
            os.replace(staged, dest)
    # An input that changed under the compiler leaves no stamp: build again next time.
    if fingerprint(patterns, command) == wanted:
        with tempfile.NamedTemporaryFile("w", dir=dest.parent, prefix=".stamp-", delete=False) as out:
            out.write(f"{wanted} {file_digest(dest)}\n")
        os.replace(out.name, stamp)
    else:
        stamp.unlink(missing_ok=True)
    return 0


def main(argv):
    if "--" not in argv:
        raise SystemExit("build_once: the build command follows --")
    separator = argv.index("--")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--input", required=True, action="append", dest="inputs")
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--placement", choices=("prepare", "migrate"))
    args = parser.parse_args(argv[:separator])
    if args.placement and not args.install:
        parser.error("--placement requires --install")
    placement = (args.placement or "prepare") if args.install else None
    command = argv[separator + 1:]
    if not any("{out}" in arg for arg in command):
        raise SystemExit("build_once: the command must name {out}")

    dest = args.out
    # Raven prepares .raven itself. Keep the lock and the unpublished bootstrap
    # image in the same checkout-specific scratch root even before .raven exists.
    scratch = build_dir(Path.cwd()) if args.install else dest.parent
    scratch.mkdir(parents=True, exist_ok=True)
    stamp = dest.with_name(dest.name + ".fingerprint")
    with open(scratch / (dest.name + ".lock"), "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        wanted = fingerprint(args.inputs, command)
        if not fresh(dest, stamp, wanted):
            return build(dest, stamp, args.inputs, command, placement, wanted, scratch)
        if placement:
            code = subprocess.run([str(dest), "builds", placement]).returncode
            if code:
                return code
            if not aliases_linked(dest):
                return subprocess.run([str(dest), "self-link", str(dest.parent)]).returncode
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
