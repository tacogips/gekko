"""Audit the production scoped pass interface from external Odin packages."""
import importlib.util
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
sys.path.append(str(HERE.parents[1] / "scripts"))
import check_modes  # noqa: E402
spec = importlib.util.spec_from_file_location("pixel_gate", HERE.parent / "check.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

PRIVATE = ("Scope", "scope", "pass_state", "pass_cell", "tls_in_pass", "tls_in_pool",
           "pass_enter", "pass_open", "pass_restore", "pass_draw", "emit_region",
           "PASS_DRAW_SEAMS", "pass_fail_before_issue", "Native", "Lease", "native_of",
           "pass_native_observations", "pass_open_nil_descriptor",
           "pass_open_attachment_mismatch", "pass_open_nil_encoder",
           "pass_open_foreign_encoder", "pass_paint_command_not_ready",
           "pass_obs_device", "pass_obs_phase", "pass_obs_target")
BASE = "pixel_buffer/pass/"
DEC = {"pixel_buffer/decisions"}
NATIVE = DEC | {"pixel_buffer", "gpu", "metal"}
FIXTURE = NATIVE | {"gputest", "gputest/lifecycle"}
PACKAGES = {
    "lifetime": DEC,
    "lifetime/clip_control": DEC,
    "lifetime/replay": DEC | {"vendor/raven/quint-odin"},
    "lifetime/pool_replay": DEC | {"vendor/raven/quint-odin"},
    "lifetime/two_pool_consumer": DEC,
    "lifetime/scoped_clip_vector": DEC,
    "lifetime/scoped_pool_consumer": DEC,
    "probe": NATIVE,
    "readback": FIXTURE,
    "benchmark": FIXTURE,
}


def visibility(ctx):
    for i, symbol in enumerate(("with_pass", *PRIVATE)):
        label = f"access-{i:02}-{symbol}"
        entry = ctx.art / label
        entry.mkdir()
        (entry / "main.odin").write_text(
            'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() { _ = pb.' + symbol + ' }\n')
        # Include the private injection seam so a missing declaration cannot pass.
        code, text, _ = gate.run_cmd(ctx, label, [
            "odin", "check", entry, "-collection:gekko=.", "-define:PIXEL_BUFFER_PASS_SEAMS=true"],
            ok=(0, 1))
        if symbol == "with_pass":
            if code or text.strip():
                raise ValueError("positive access probe failed")
        elif code != 1 or text.count("Error:") != 1 or not re.search(
                rf"main\.odin\(3:\d+\) Error: '{symbol}' is not exported by 'pb'\s*$", text, re.M):
            raise ValueError(f"unexpected visibility result for {symbol}: {text}")


def check_imports():
    for rel in ("probe", "benchmark", "readback"):
        for path in (HERE / rel).glob("*.odin"):
            if rel != "probe" and path.name == "source.odin":
                continue
            if re.search(r'(?mi)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc))', path.read_text()):
                raise ValueError(f"native import outside source fixture: {path}")


def verify():
    ctx = gate.Run()
    print("Scoped pass dependency evidence", ctx.art, flush=True)
    try:
        check_imports()
        gate.closure(ctx, "gpu", "gpu", {"gpu", "metal"}, [])
        for name, (entry, expected, forbidden) in gate.CLOSURES.items():
            gate.closure(ctx, "parent-" + name, entry, expected, forbidden)
        for rel, dependencies in PACKAGES.items():
            entry = BASE + rel
            label = rel.replace("/", "-")
            gate.closure(ctx, label, entry, {entry} | dependencies, [])
            for mode, flag in check_modes.select(("debug", "-debug"), ("speed", "-o:speed")):
                flags = []
                if rel in ("benchmark", "readback"):
                    counters = rel == "readback" or mode == "debug"
                    flags = ["-define:PIXEL_BUFFER_COUNTERS=" + str(counters).lower()]
                binary = ctx.art / (label + "-" + mode)
                gate.run_cmd(ctx, "build-" + binary.name, [
                    "odin", "build", entry, "-collection:gekko=.", "-vet", "-strict-style",
                    "-warnings-as-errors", flag, *flags, "-out:" + str(binary)])
                kind = "replay" if "gpu" not in dependencies else label
                gate.otool_check(ctx, kind, mode, binary)
                if kind != label:
                    links = ctx.manifest_extra["otool"]
                    links[binary.name] = links.pop(kind + "-" + mode)
                    log = Path(ctx.commands[-1]["log"])
                    destination = ctx.art / ("otool-" + binary.name + ".log")
                    log.rename(destination)
                    ctx.commands[-1]["log"] = str(destination)
                if rel == "probe":
                    gate.run_cmd(ctx, "run-" + binary.name, [binary])
        visibility(ctx)
        print("Scoped pass closures, linked libraries and private names verified")
    finally:
        (ctx.art / "boundaries.json").write_text(json.dumps(
            {"commands": ctx.commands, "reports": ctx.manifest_extra}, indent=2))
        ctx.close()


if __name__ == "__main__":
    verify()
