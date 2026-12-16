#!/usr/bin/env python3
"""Fail-closed foreground verification runner for the Copy staging optimization."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

# Ensure sibling check_*.py modules are importable regardless of cwd.
OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

from check_common import PKG, ROOT, STAGES, record_versions, require
from check_vectors import check_vectors
from check_traces import check_traces
from check_native import check_deps, check_native, check_packages
from check_mutations import check_mutations
from check_benchmark import check_benchmark


def validate_evidence(value):
    """Require an existing, empty, non-symlink absolute directory under <ROOT>/.raven."""
    if not value:
        raise ValueError("RIELA_VIDEO_EVIDENCE must name an existing empty absolute directory")
    path = Path(value)
    if not path.is_absolute() or path.is_symlink() or not path.is_dir() or any(path.iterdir()):
        raise ValueError("RIELA_VIDEO_EVIDENCE must name an existing empty absolute directory")
    resolved = path.resolve()
    raven_root = (ROOT / ".raven").resolve()
    require(resolved.is_relative_to(raven_root) and resolved != raven_root,
            "RIELA_VIDEO_EVIDENCE must be a fresh directory strictly under .raven")
    return resolved


def publish(evidence, stages):
    """Validate all 10 distinct nonempty relative logs and atomically publish manifest.json."""
    require(isinstance(stages, dict) and set(stages.keys()) == set(STAGES),
            f"missing or extra stages: {sorted(stages.keys()) if isinstance(stages, dict) else stages!r}")
    resolved_ev = evidence.resolve()
    seen_inodes = set()
    for stage_name in STAGES:
        rel_name = stages[stage_name]
        require(isinstance(rel_name, str) and bool(rel_name) and not Path(rel_name).is_absolute(),
                f"invalid relative stage path for {stage_name}: {rel_name!r}")
        path = evidence / rel_name
        require(path.is_file() and not path.is_symlink(),
                f"stage {stage_name} log missing or symlink: {path}")
        require(path.resolve().is_relative_to(resolved_ev),
                f"stage {stage_name} log escapes evidence directory: {path}")
        info = path.stat()
        require(info.st_size > 0, f"stage {stage_name} log is empty: {path}")
        require(info.st_ino not in seen_inodes, f"duplicate stage log inode for {stage_name}: {path}")
        seen_inodes.add(info.st_ino)

    payload = {
        "complete": True,
        "failures": [],
        "skipped": [],
        "stages": {k: stages[k] for k in STAGES},
    }
    tmp = evidence / "manifest.partial"
    with tmp.open("x") as out:
        json.dump(payload, out, indent=2)
        out.write("\n")
        out.flush()
        os.fsync(out.fileno())
    tmp.replace(evidence / "manifest.json")


def sources():
    """Return deterministic SHA-256 map of all source files under pixel_buffer/."""
    return {
        str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in sorted(PKG.rglob("*"))
        if p.is_file() and p.suffix in {".odin", ".lean", ".qnt", ".metal", ".py"}
    }


def verify(evidence):
    before = sources()
    with (evidence / "versions.log").open("x") as vlog:
        versions = record_versions(vlog)
    (evidence / "versions.json").write_text(json.dumps(versions, indent=2, sort_keys=True) + "\n")

    stages = {}
    pipeline = (
        check_vectors,
        check_traces,
        check_packages,
        check_native,
        check_deps,
        check_mutations,
        check_benchmark,
    )
    for step in pipeline:
        print(f"optimization {step.__name__}", flush=True)
        stages.update(step(evidence))

    after = sources()
    require(after == before, "sources changed during verification")
    (evidence / "sources.json").write_text(json.dumps(before, indent=2, sort_keys=True) + "\n")
    publish(evidence, stages)


def main():
    try:
        evidence = validate_evidence(os.environ.get("RIELA_VIDEO_EVIDENCE"))
        root = subprocess.check_output(
            [sys.executable, "-B", "scripts/odin_paths.py"],
            cwd=ROOT,
            text=True,
            timeout=30,
        ).strip()
        require(bool(root), "scripts/odin_paths.py returned empty build root")
        Path(root).mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            os.environ.update(
                TMPDIR=scratch,
                TMP=scratch,
                TEMP=scratch,
                MISE_JOBS="1",
                MISE_OFFLINE="1",
            )
            verify(evidence)
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"optimization verification: FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
