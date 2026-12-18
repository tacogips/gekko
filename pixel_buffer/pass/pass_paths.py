"""Allow the checkout's Raven alias, never aliases inside an evidence run."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "vendor/raven/cli"))
from build_paths import active_home


def evidence_path(project, value):
    path = Path(value)
    if not path.is_absolute() or any(p in ("", ".", "..") for p in value.split("/")[1:]):
        raise ValueError("evidence path must be absolute without dot components")
    local = project / ".raven"
    home = active_home(project)
    for base in (local, home):
        if path.is_relative_to(base) and path != base:
            current = home
            for part in path.relative_to(base).parts:
                current = current / part
                if current.is_symlink():
                    raise ValueError("symlink component in evidence path")
            return current
    raise ValueError("evidence must be strictly under checkout .raven")
