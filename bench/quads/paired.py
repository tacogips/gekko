"""Compare against the batched renderer using the same GPU and readback target."""
import csv
import math
import os
from pathlib import Path
import subprocess
import tempfile

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

BASE = "ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068"
CASES = {"solid": (0, 1, 32, 126, 127, 128, 1024, 4096, 16384),
         "clipped": (128, 1024, 4096, 16384), "culled": (16384,)}


def validate(text):
    expected = {(scene, n, mode) for scene, sizes in CASES.items() for n in sizes for mode in (0, 1)}
    for row in csv.DictReader(text.splitlines()):
        scene, n, mode = row["scene"], int(row["inputs"]), int(row["mode"])
        key = (scene, n, mode)
        if key not in expected:
            raise ValueError(f"unexpected or duplicate measurement {key}")
        expected.remove(key)
        v = int(row["visible"])
        if not {"solid": v == n, "clipped": 0 < v < n, "culled": v == 0}[scene]:
            raise ValueError(f"unexpected visible count {row}")
        if int(row["draws"]) != (v + 126) // 127:
            raise ValueError(f"unexpected draw count {row}")
        for name in ("cpu_median_us", "cpu_p95_us", "gpu_median_us", "gpu_p95_us"):
            value = float(row[name])
            if not math.isfinite(value) or value <= 0:
                raise ValueError(f"invalid timing {row}")
    if expected:
        raise ValueError(f"missing measurements {expected}")


def main():
    out = raven_output.fresh("quad-pair.")
    print(f"baseline {BASE} artifacts {out}", flush=True)
    (out / "metal").mkdir()
    for name in ("renderer.odin", "geometry.odin", "shaders.metal"):
        src = subprocess.check_output(["git", "show", f"{BASE}:metal/{name}"])
        (out / "metal" / name).write_bytes(src.replace(b"package gekko_metal", b"package gekko_baseline", 1))
    exe = out / "compare"
    subprocess.run(["odin", "build", "bench/quads", "-o:speed", "-vet", "-define:GEKKO_PAIRED_QUADS=true",
                    f"-collection:baseline={out}", f"-out:{exe}"], check=True)
    for i in range(3):
        data = subprocess.check_output([exe], env=dict(os.environ, MTL_DEBUG_LAYER="0"), text=True)
        (out / f"pair-{i}.csv").write_text(data)
        validate(data)
        print(data, flush=True)


if __name__ == "__main__":
    main()
