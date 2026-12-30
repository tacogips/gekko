"""Validate paths inside the checkout's Raven output directory."""
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from raven_output import _home as active_home


def project_tool(name):
    """Resolve the pinned binary before entering a trace or mutation directory."""
    selected = subprocess.check_output(["mise", "which", name], cwd=Path(__file__).resolve().parents[1], text=True, timeout=30)
    tool = Path(selected.rstrip("\r\n"))
    if not tool.is_absolute() or not tool.is_file() or not os.access(tool, os.X_OK):
        raise ValueError(f"invalid mise executable for {name}: {tool}")
    return tool


def evidence_path(project, value):
    path = Path(value)
    if not path.is_absolute() or any(p in ("", ".", "..") for p in value.split("/")[1:]):
        raise ValueError("evidence path must be absolute without dot components")
    project = project.resolve(strict=True)
    home = active_home(project)
    if not path.is_relative_to(home) or path == home:
        raise ValueError("evidence must be strictly under Raven home")
    current = home
    for part in path.relative_to(home).parts:
        current /= part
        if current.is_symlink():
            raise ValueError("symlink component in evidence path")
    return current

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
