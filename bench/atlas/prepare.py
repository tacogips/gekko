"""Rebuild the pre-instancing reference without depending on a local Git index."""
from hashlib import sha256
from pathlib import Path
from shutil import copy2
import sys
from subprocess import run
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
DEST = Path(sys.argv[1])
EXPECTED = {'atlas.metal': 'd7bae31f7004e0f1614015b0fa60f1be343a81b115c5b483fefd3e7ab9456fbc', 'atlas.odin': '95507a95fc6ff3182fbc17e1f656985c01302aead46c1680740538dbfaa7d6b3'}


def verify(root):
    for name, digest in EXPECTED.items():
        if sha256((root / name).read_bytes()).hexdigest() != digest:
            raise ValueError(f"Unexpected reference file {root / name}")


if __name__ == "__main__":
    DEST.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=DEST.parent) as tmp:
        tree = Path(tmp) / "atlas"
        tree.mkdir()
        for source in (ROOT / "atlas").iterdir():
            if source.suffix in (".odin", ".metal") and not source.name.endswith("_test.odin"):
                copy2(source, tree)
        run(["patch", "-f", "-p1", "-i", HERE / "baseline.patch"], cwd=tree, check=True)
        verify(tree)
        if DEST.exists():
            verify(DEST)
            for file in tree.rglob("*"):
                if file.suffix in (".odin", ".metal") and file.read_bytes() != (DEST / file.relative_to(tree)).read_bytes():
                    raise ValueError(f"Stale reference under {DEST}. Move it aside before rebuilding.")
        else:
            tree.rename(DEST)
