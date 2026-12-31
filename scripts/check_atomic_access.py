"""Type check packages that use Odin atomic operations."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

import fault_controls

ROOT = Path(__file__).resolve().parents[1]
ANCHOR = fault_controls.Anchor(
    "capture-phase-plain-read", "window/fake.odin", "Capture_Phase(sync.atomic_load(&w.capture.phase))"
)


def files(*patterns):
    output = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *patterns],
        cwd=ROOT,
    )
    return sorted({Path(name) for name in output.decode().split("\0")
                   if name and not name.startswith("vendor/") and (ROOT / name).is_file()})


def check(root, package, atomic=True):
    command = ["odin", "check", str(package), "-no-entry-point"]
    # The external replay imports the test-only observation API. Exercise
    # the hook bodies here as well as the ordinary surface package above.
    if package == Path("surface/replay"):
        command.append("-define:SURFACE_TEST_HOOKS=true")
    if atomic:
        command.append("-vet-atomic-access")
    return subprocess.run(command, cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def control():
    with tempfile.TemporaryDirectory(prefix="atomic-access-") as scratch:
        root = Path(scratch)
        for path in files():
            target = root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, target, follow_symlinks=False)
        (root / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        target = root / ANCHOR.path
        target.write_text(target.read_text().replace(ANCHOR.text, "Capture_Phase(w.capture.phase)"))
        result = check(root, "window")
        print(result.stdout, end="")
        if result.returncode != 1 or "'w.capture.phase' is read plainly" not in result.stdout:
            raise SystemExit("capture-phase-plain-read: expected the atomic access diagnostic and exit 1")
        print("capture-phase-plain-read: odin check exited 1")


def main():
    start = time.monotonic()
    packages = sorted({source.parent for source in files("*.odin") if
                       re.search(r"\batomic_[a-z0-9_]+\s*\(", (ROOT / source).read_text())})
    passed = skipped = 0
    failed = False
    for package in packages:
        result = check(ROOT, package)
        if result.returncode == 0:
            passed += 1
        elif (plain := check(ROOT, package, atomic=False)).returncode:
            skipped += 1
            print(f"SKIP {package}: plain odin check exited {plain.returncode}")
            print(plain.stdout, end="")
        else:
            failed = True
            print(f"FAIL {package}: atomic check exited {result.returncode}")
            print(result.stdout, end="")
    print(f"Atomic access: {passed} passed, {skipped} skipped, {time.monotonic() - start:.2f}s")
    if failed:
        return 1
    fault_controls.gate("verify:safety", passed, [ANCHOR], control)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
