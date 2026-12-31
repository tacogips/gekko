"""Require a formal part to be planned at full strength.

A standalone driver checks the plan. The verdict comes from verify:formal in test.
"""

from functools import lru_cache
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import tomllib

ROOT = Path(__file__).resolve().parents[1]
MODEL = re.compile(r"model\s+(\S+) \((?:simulate (\d+)x(\d+)(?:, (\d+) runs?)?|typecheck only)\)")
REPLAY = re.compile(r"replay\s+(\S+) \((\S+\.qnt|\d+ checked-in traces?)\)")
PROOF = re.compile(r"proof\s+(\S+)")
IGNORED = {"bindings", "build", "check", "codegen", "definitions", "engine",
           "extraction", "refute", "skip", "skipped", "unresolved", "vectors", "would", "note:", "not", "raven"}


class Missing(ValueError):
    """The suite cannot be relied on for this formal part."""


@lru_cache(maxsize=1)
def _read():
    plan = subprocess.run([ROOT / "bin/raven", "verify", "--list"], cwd=ROOT,
                          check=True, capture_output=True, text=True, timeout=1800)
    return (plan.stdout, json.loads((ROOT / "raven.json").read_text()),
            tomllib.loads((ROOT / "mise.toml").read_text()), ROOT)


def _check(plan, config, mise, root, kind, path, *, replay=None, profile=None, flags=(), runs=0):
    def fail(reason):
        raise Missing(f"{path}: {reason}")

    for name in (path, replay):
        if name is None:
            continue
        relative = PurePosixPath(name)
        source = root / name
        if relative.is_absolute() or ".." in relative.parts or not source.exists():
            fail(f"{name} is missing from the checkout")
        tracked = subprocess.run(["git", "ls-files", "-z", "--", name], cwd=root,
                                 check=True, capture_output=True, timeout=1800)
        if not tracked.stdout:
            fail(f"{name} is untracked")
        if any(relative.is_relative_to(skip) for skip in config.get("skip", {})):
            fail(f"{name} is skipped in raven.json")

    planned = {}
    for line in plan.splitlines():
        # Raven indents its advice below an entry; an entry itself starts the line.
        if not line.strip() or line[0].isspace():
            continue
        tag = line.split()[0]
        pattern = {"model": MODEL, "replay": REPLAY, "proof": PROOF}.get(tag)
        if pattern is None and tag in IGNORED:
            continue
        match = pattern.fullmatch(line) if pattern else None
        if match is None:
            fail(f"unrecognized Raven plan line {line!r}")
        key = (tag, match[1], match[2]) if tag == "replay" else (tag, match[1])
        if key in planned:
            fail(f"duplicate Raven plan entry {line!r}")
        planned[key] = match.groups()[1:]

    entry = planned.get((kind, path))
    if entry is None:
        fail(f"missing {kind} in Raven plan")
    if replay is not None and ("replay", replay, path) not in planned:
        linked = [key[2] for key in planned if key[:2] == ("replay", replay)]
        fail(f"expected replay {replay} of {path}, found {linked}")
    if profile is not None:
        options = config.get("models", {}).get(path, {})
        actual = tuple(options.get(name, 0) or default for name, default in
                       zip(("samples", "steps", "traces", "seed"), (1000, 60, 100, 12345)))
        if not all(type(value) is int and value > 0 for value in actual):
            fail(f"invalid Raven profile {actual}")
        if entry[:2] != tuple(map(str, actual[:2])):
            fail(f"Raven plan {entry[:2]} disagrees with configured samples and steps {actual[:2]}")
        if any(got < need for got, need in zip(actual[:3], profile[:3])) or actual[3] != profile[3]:
            fail(f"requires samples, steps, traces, seed {profile}; found {actual}")
        # A full default-size trace set retains the terminal trace of the legacy run.
        if profile[0] == profile[2] and profile[2] >= 1000 and actual[0] != actual[2]:
            fail(f"requires one replay trace per sample; found {actual[2]} traces for {actual[0]} samples")
        for name, default in (("init", "init"), ("step", "step"), ("invariant", "safe")):
            if options.get(name, default) != default:
                fail(f"requires {name}={default} for the replaced run")
    if runs:
        planned_runs = int(entry[2] or 0)
        if planned_runs < runs:
            fail(f"requires at least {runs} directed runs; found {planned_runs}")
        if config.get("models", {}).get(path, {}).get("runs"):
            fail("requires all declared runs; raven.json sets a runs pattern")
    if replay is not None:
        actual_flags = config.get("replays", {}).get(replay, {}).get("flags", [])
        if any(flag not in actual_flags for flag in flags):
            fail(f"replay {replay} requires flags {flags}; found {actual_flags}")

    tasks = mise.get("tasks", {})
    dependencies = tasks.get("test", {}).get("depends", [])
    if isinstance(dependencies, str):
        dependencies = [dependencies]
    if ("verify:formal" not in dependencies
            or tasks.get("verify:formal", {}).get("run") != "bin/raven verify"):
        fail("test must depend on verify:formal running bin/raven verify")


def _require(kind, path, **options):
    try:
        _check(*_read(), kind, path, **options)
    except Missing:
        raise
    except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError) as error:
        raise Missing(f"{path}: cannot read formal plan: {error}") from error


def proved(path: str) -> None:
    _require("proof", path)


def modelled(path: str, *, samples=1000, steps=60, traces=100, seed=12345, runs=0) -> None:
    _require("model", path, profile=(samples, steps, traces, seed), runs=runs)


def replayed(model: str, replay: str, *, samples=100, steps=60, traces=100,
             seed=12345, flags=()) -> None:
    _require("model", model, replay=replay, profile=(samples, steps, traces, seed), flags=flags)
