"""Select the pinned Lean tools without exposing Lean's native compiler tools."""

import os
import subprocess
import tomllib
from pathlib import Path

LEAN_TOOL = "github:leanprover/lean4"


def use_pinned_lean(repo, env):
    version = tomllib.loads((repo / "mise.toml").read_text())["tools"][LEAN_TOOL]["version"]
    tool = f"{LEAN_TOOL}@{version}"

    def mise_path(command):
        output = subprocess.check_output(["mise", command, tool], cwd=repo, env=env, text=True)
        path = Path(output.strip())
        if not path.is_absolute() or not path.is_dir():
            raise RuntimeError(f"mise {command} did not locate a directory for {tool}: {output.strip()!r}")
        return path

    lean_bin = mise_path("where") / "bin"
    filtered_bin = mise_path("bin-paths")
    # mise.toml's filter_bins publishes direct links to the installed executables.
    if {path.name for path in filtered_bin.iterdir()} != {"lean", "lake"}:
        raise RuntimeError(f"expected only lean and lake in {filtered_bin}")
    for name in ("lean", "lake"):
        executable = lean_bin / name
        if not executable.is_file() or not os.access(executable, os.X_OK):
            raise RuntimeError(f"missing executable: {executable}")
        if (filtered_bin / name).resolve() != executable.resolve():
            raise RuntimeError(f"mise does not expose the pinned {executable}")

    lean = lean_bin / "lean"
    actual = subprocess.check_output([lean, "--version"], cwd=repo, env=env, text=True).strip()
    if not actual.startswith(f"Lean (version {version},"):
        raise RuntimeError(f"expected Lean {version}, got {actual!r}")

    # A caller may already have the unfiltered bin on PATH, including through a symlink.
    excluded = {lean_bin.resolve(), filtered_bin.resolve()}
    inherited = [entry for entry in env.get("PATH", os.defpath).split(os.pathsep)
                 if (repo / entry).resolve() not in excluded]
    env["PATH"] = os.pathsep.join([str(filtered_bin), *inherited])
    env["RAVEN_TOOL_LEAN"] = str(lean)
