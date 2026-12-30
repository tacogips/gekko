"""Shared fail-closed utilities, constants, and process runner for optimization checks."""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "pixel_buffer"
OPT = PKG / "optimization"
REGION = PKG / "region"
RAVEN = raven_output.RAVEN

sys.path.insert(0, str(PKG))
try:
    from raven_paths import evidence_path, project_tool
finally:
    sys.path.pop(0)


STAGES = (
    "lean", "vectors", "quint", "replay", "debug",
    "speed", "deps", "native", "mutations", "benchmark",
)
MODES = {"debug": ["-debug"], "speed": ["-o:speed"]}
NATIVE_ENV = {"MTL_DEBUG_LAYER": "1"}

ALLOWED_FRAMEWORKS = (
    "Metal", "Foundation", "CoreGraphics", "CoreFoundation", "CoreVideo", "IOSurface",
)
ALLOWED_SYSTEM_LIBS = ("/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib")
FRAMEWORK_RE = re.compile(r"^/System/Library/Frameworks/(\w+)\.framework/Versions/[A-Z]/\1$")
REQUIRED_NATIVE_FRAMEWORKS = {"Metal", "CoreVideo", "IOSurface", "CoreFoundation"}

VALIDATION_DIAG = re.compile(
    r"failed assertion|validation (?:error|failure|warning)|\[MTLDebug\w+ [A-Za-z:]+\]|"
    r"MTLDebug\w*[ :].*(?:error|invalid|violat)",
    re.I,
)

# Odin dev-2026-12 core:testing leaves sync unused with memory tracking disabled.
# Vet every local package in that build, and the full closure in the accounting build.
LOCAL_VET_PACKAGES = (
    "gekko_pixel_buffer,gekko_pixel_buffer_decisions,gekko_gpu,gekko_metal,gputest,gputest_lifecycle"
)

OPT_PRIVATE_NAMES = [
    "Staging_Res",
    "check_copy_texture",
    "copy_rows",
    "release_staging_res",
    "release_staging_mask",
    "apply_staging_counters",
    "bump_max",
    "OPT_BENCH",
    "Opt_Bench_Timing",
    "opt_bench",
    "opt_bench_mark",
    "opt_bench_record",
]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def host_define(text):
    return re.sub(r"[^A-Za-z0-9_.:+-]", "_", text.strip())


def run_ex(log, argv, cwd=ROOT, expected=(0,), timeout=1800, env=None):
    """Run a foreground command in its own process group, logging argv, cwd, output, duration, and exit."""
    args = [str(a) for a in argv]
    ok_codes = (expected,) if isinstance(expected, int) else tuple(expected)
    merged_env = os.environ.copy()
    if env:
        merged_env.update({k: str(v) for k, v in env.items()})
    header = {
        "argv": args,
        "cwd": str(cwd),
        "log": getattr(log, "name", ""),
        "expected": list(ok_codes),
        "env": {k: merged_env.get(k) for k in ("MTL_DEBUG_LAYER", "MISE_JOBS", "MISE_OFFLINE", "TMPDIR", "RIELA_VIDEO_EVIDENCE")},
    }
    print(json.dumps(header), file=log, flush=True)
    start = time.monotonic()
    with subprocess.Popen(
        args,
        cwd=cwd,
        env=merged_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    ) as proc:
        try:
            data = proc.communicate(timeout=timeout)[0]
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            data = proc.communicate()[0]
            print(
                data.decode(errors="replace"),
                "TIMEOUT",
                proc.returncode,
                round(time.monotonic() - start, 3),
                file=log,
                flush=True,
            )
            raise
    output = data.decode(errors="replace")
    elapsed = round(time.monotonic() - start, 3)
    print(output, f"exit {proc.returncode} seconds {elapsed}", file=log, flush=True)
    if proc.returncode not in ok_codes:
        tail = "\n".join(output.splitlines()[-25:])
        raise RuntimeError(
            f"exit {proc.returncode}, expected {list(ok_codes)}: {' '.join(args[:4])} ({getattr(log, 'name', '')})\n{tail}"
        )
    return proc.returncode, output


def run(log, argv, cwd=ROOT, expected=0, timeout=1800, env=None):
    _, output = run_ex(log, argv, cwd=cwd, expected=expected, timeout=timeout, env=env)
    return output


def check_validation_output(text, label, require_debug=True, require_cmd=True):
    """Reject Metal validation diagnostics and require MTLDebug* class evidence."""
    hits = [line for line in text.splitlines() if VALIDATION_DIAG.search(line)]
    require(not hits, f"{label}: Metal validation diagnostics: {hits[:5]}")
    lines = re.findall(r"^VALIDATION device_class=(\S+) command_class=(\S+)$", text, re.M)
    if require_debug:
        require(bool(lines), f"{label}: missing VALIDATION class evidence line")
        if require_cmd:
            require(
                any("MTLDebug" in dev and "MTLDebug" in cmd for dev, cmd in lines),
                f"{label}: Metal validation not active (device+cmd): {lines}",
            )
        else:
            require(
                any("MTLDebug" in dev for dev, _ in lines),
                f"{label}: Metal validation not active (device): {lines}",
            )
    return lines


def record_versions(log):
    """Capture tool and host versions in the provided log and return them as a dict."""
    versions = {}
    probes = (
        ("odin", ["odin", "version"]),
        ("lean", ["mise", "exec", "--", "lean", "--version"]),
        ("quint", ["mise", "exec", "--", "quint", "--version"]),
        ("sdk", ["xcrun", "--sdk", "macosx", "--show-sdk-version"]),
        ("os", ["sw_vers", "-productVersion"]),
        ("host_model", ["sysctl", "-n", "hw.model"]),
        ("loadavg", ["sysctl", "-n", "vm.loadavg"]),
        ("submodules", ["git", "submodule", "status"]),
    )
    for key, argv in probes:
        out = run(log, argv, timeout=60).strip()
        versions[key] = out
    require("dev-2026-12" in versions["odin"], f"expected Odin dev-2026-12, got {versions['odin']}")
    require("version 4.36.0," in versions["lean"], f"expected Lean 4.36.0, got {versions['lean']}")
    require("0.35.0" in versions["quint"], f"expected Quint 0.35.0, got {versions['quint']}")
    print("VERSIONS", json.dumps(versions, sort_keys=True), file=log, flush=True)
    return versions
