"""Allow the checkout's Raven alias, never aliases inside an evidence run."""
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def active_home(project):
    """Read Raven's output location without preparing or moving it."""
    try:
        result = subprocess.run([ROOT / ".raven/raven", "home", "--project", project],
                                cwd=ROOT, text=True, capture_output=True, timeout=30)
    except subprocess.TimeoutExpired as error:
        raise ValueError("Raven home lookup timed out") from error
    lines = result.stdout.splitlines()
    if result.returncode or len(lines) != 1 or not Path(lines[0]).is_absolute():
        raise ValueError(result.stderr.strip() or "invalid Raven home")
    return Path(lines[0])


def project_tool(name):
    """Resolve the pinned binary before entering a trace or mutation directory."""
    selected = subprocess.check_output(["mise", "which", name], cwd=ROOT, text=True, timeout=30)
    tool = Path(selected.rstrip("\r\n"))
    if not tool.is_absolute() or not tool.is_file() or not os.access(tool, os.X_OK):
        raise ValueError(f"invalid mise executable for {name}: {tool}")
    return tool


def evidence_path(project, value):
    path = Path(value)
    if not path.is_absolute() or any(p in ("", ".", "..") for p in value.split("/")[1:]):
        raise ValueError("evidence path must be absolute without dot components")
    project = project.resolve(strict=True)
    local = project / ".raven"
    home = active_home(project)
    # Reject a checkout alias retargeted since active_home selected the run.
    bases = (home,)
    if local.is_symlink() or local.exists():
        if not local.is_dir() or not local.samefile(home):
            raise ValueError("Raven home mismatch")
        bases = (local, home)
    for base in bases:
        if path.is_relative_to(base) and path != base:
            current = home
            for part in path.relative_to(base).parts:
                current = current / part
                if current.is_symlink():
                    raise ValueError("symlink component in evidence path")
            return current
    raise ValueError("evidence must be strictly under checkout .raven")

def benchmark_path(project, value):
    path = evidence_path(project, value)
    if (path.name != "benchmark-artifacts" or path.parent == active_home(project)
            or not path.parent.is_dir() or path.exists()):
        raise ValueError("expected a fresh benchmark-artifacts directory under Raven home")
    return path


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    if len(sys.argv) == 1:
        print(active_home(root))
    elif len(sys.argv) == 2:
        print(benchmark_path(root, sys.argv[1]))
    else:
        raise SystemExit(2)
