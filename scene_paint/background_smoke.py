"""Run the unmodified smoke binary in the GUI session without activating it.

Some terminal sessions cannot read NSWorkspace.frontmostApplication. LaunchServices
can supply the GUI context, but open(1) does not report the test's exit status.
A background launcher supervises the real process and publishes that status last.
"""
from pathlib import Path
import os
import plistlib
import shlex
import subprocess
import sys
import tempfile
import time


def supervise(root, exe):
    with (root / "stdout").open("wb") as out, (root / "stderr").open("wb") as err:
        try:
            result = subprocess.run([exe], cwd=exe.parent, stdout=out, stderr=err,
                                    env=dict(os.environ, MTL_DEBUG_LAYER="1"), timeout=45)
            code = result.returncode
        except subprocess.TimeoutExpired:
            code = 124
    pending = root / "pending"
    pending.write_text(str(code))
    pending.replace(root / "exit")


def launch(exe):
    root = Path(tempfile.mkdtemp(prefix="background.", dir=exe.parent))
    contents = root / "SceneCheck.app" / "Contents"
    launcher = contents / "MacOS" / "SceneCheck"
    launcher.parent.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleName": "SceneCheck", "CFBundleExecutable": "SceneCheck",
        "CFBundleIdentifier": "org.gekko.SceneCheck", "CFBundleVersion": "1",
        "CFBundlePackageType": "APPL",
    }))
    argv = ["/usr/bin/python3", "-I", "-B", str(Path(__file__).resolve()), "--child", str(root), str(exe)]
    launcher.write_text("#!/bin/sh\n" + shlex.join(argv) + "\n")
    launcher.chmod(0o700)
    cmd = ["/usr/bin/open", "-g", "-n", "--stdout", root / "launch.out",
           "--stderr", root / "launch.log"]
    for name in ("TMPDIR", "TEMP", "TMP"):
        if os.environ.get(name):
            cmd.extend(["--env", f"{name}={os.environ[name]}"])
    subprocess.run([*cmd, contents.parent], check=True, timeout=15)
    deadline = time.monotonic() + 60
    status = root / "exit"
    while not status.exists():
        if time.monotonic() >= deadline:
            sys.exit("LaunchServices did not return a child status")
        time.sleep(0.05)
    sys.stdout.buffer.write((root / "stdout").read_bytes())
    sys.stderr.buffer.write((root / "stderr").read_bytes())
    code = int(status.read_text())
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--child":
        supervise(Path(sys.argv[2]), Path(sys.argv[3]))
    else:
        sys.exit(launch(Path(sys.argv[1]).resolve(strict=True)))
