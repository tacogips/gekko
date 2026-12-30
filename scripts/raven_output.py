"""Resolve the output owned by this checkout's pinned Raven CLI."""
from functools import cache
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RAVEN = ROOT / "bin/raven"


@cache
def _home(project: Path) -> Path:
    project = project.resolve(strict=True)
    env = os.environ.copy()
    env.pop("RAVEN_OUTPUT_DIR", None)
    env.pop("RAVEN_RUN_DIR", None)
    try:
        result = subprocess.run(
            [RAVEN, "home", "--create", "--project", project], cwd=project,
            env=env, capture_output=True, text=True, timeout=30,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("run `mise run build:raven` first") from exc
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"Raven home failed: {exc}") from exc
    lines = result.stdout.splitlines()
    if result.returncode or len(lines) != 1:
        raise RuntimeError(result.stderr.strip() or "invalid Raven home")
    path = Path(lines[0])
    if not path.is_absolute() or not path.is_dir():
        raise RuntimeError(f"invalid Raven home: {path}")
    return path.resolve()


def home() -> Path:
    return _home(ROOT)


def fresh(prefix: str) -> Path:
    return Path(tempfile.mkdtemp(prefix=prefix, dir=home()))


def within(path) -> Path:
    path = Path(path)
    path = (Path.cwd() / path).absolute()
    # Keep the name of symlinked sources in staged checkouts.
    if path.is_relative_to(ROOT) and ".." not in path.parts:
        return path.relative_to(ROOT)
    path = path.resolve()
    if path.is_relative_to(home()):
        return path
    raise ValueError(f"path is outside the checkout and Raven home: {path}")


@cache
def _lean_bin() -> Path:
    tools = {}
    for name in ("lean", "lake"):
        selected = subprocess.check_output(
            ["mise", "which", name], cwd=ROOT, text=True, timeout=30,
        )
        tool = Path(selected.rstrip("\r\n"))
        if not tool.is_absolute() or not tool.is_file() or not os.access(tool, os.X_OK):
            raise RuntimeError(f"invalid mise executable for {name}: {tool}")
        tools[name] = tool
    directory = fresh("lean-bin.")
    for name, tool in tools.items():
        (directory / name).symlink_to(tool)
    return directory


def lean_path(env=None) -> dict:
    env = dict(os.environ if env is None else env)
    env["PATH"] = os.pathsep.join((str(_lean_bin()), env.get("PATH", os.defpath)))
    return env


if __name__ == "__main__":
    if len(sys.argv) != 1:
        print("usage: python3 -B scripts/raven_output.py", file=sys.stderr)
        sys.exit(2)
    try:
        print(home())
    except RuntimeError as exc:
        sys.exit(str(exc))
