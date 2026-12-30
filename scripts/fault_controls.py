"""Validate mutation sites and run deliberate fault controls when requested."""

from pathlib import Path
from typing import NamedTuple

import check_modes

ROOT = Path(__file__).resolve().parents[1]


class Anchor(NamedTuple):
    control: str
    path: str
    text: str
    count: int = 1


class AnchorError(Exception):
    pass


def check_anchors(anchors, root=ROOT):
    anchors = list(anchors)
    if not anchors:
        raise AnchorError("no fault control anchors")
    root = Path(root).resolve()
    files, errors = {}, []
    for anchor in anchors:
        label = f"{anchor.control}: {anchor.path}"
        try:
            relative = Path(anchor.path)
            path = (root / relative).resolve()
            if relative.is_absolute() or not path.is_relative_to(root):
                raise ValueError("path outside checkout")
            if not anchor.text or anchor.count < 1:
                raise ValueError("text and positive count required")
            if path not in files:
                try:
                    files[path] = path.read_text()
                except (OSError, UnicodeError) as error:
                    files[path] = error
            source = files[path]
            if isinstance(source, Exception):
                raise source
            found = source.count(anchor.text)
            if found != anchor.count:
                errors.append(f"{label} has the text {found} times, expected {anchor.count}")
        except (OSError, UnicodeError, ValueError, RuntimeError) as error:
            errors.append(f"{label}: {error}")
    if errors:
        raise AnchorError("\n".join(errors))
    return len(anchors)


def gate(task, real, anchors, body, *, root=ROOT, env=None):
    if real < 1:
        raise ValueError(f"{task}: finished no real tests")
    count = check_anchors(anchors, root)
    if check_modes.controls(env):
        return body()
    print(f"{task}: fault controls left out ({count} source anchors checked); "
          f"run {check_modes.CONTROLS_VARIABLE}=1 mise run {task}", flush=True)
    return None
