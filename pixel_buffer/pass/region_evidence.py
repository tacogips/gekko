"""Independent checks on the unchanged region verifier's ten archived logs."""
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "pixel_buffer"))
import inventory  # noqa: E402


# Ordered exits include deliberately failing trace, lifetime and pixel controls.
EXITS = {
    "lean": [0] * 9, "vectors": [0] * 8, "quint": [0] * 7,
    "replay": ([0, 0, 1, 1, 0] + [1] * 5) * 2,
    "native": [0] * 4, "benchmark": [0] * 5,
    "mutations": [int(i in (10, 12, 16, 20)) for i in range(21)],
}
MODES = ("debug", "speed")


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate region record field")
    return result


def record(line):
    obj = json.loads(line, object_pairs_hook=unique)
    if not isinstance(obj, dict):
        raise ValueError("invalid region record")
    return obj


def audit(stage, text, root=ROOT):
    """`root` is the tree whose sources name the tests the parent had to run."""
    def require(ok, label):
        if not ok:
            raise ValueError(f"parent {stage}: {label}")

    def matches(pattern):
        return re.findall(pattern, text, re.M)

    lines = text.splitlines()
    require(lines, "empty output")
    if stage in EXITS:
        commands = [record(line) for line in lines if line.startswith('{"argv":')]
        declared = [item.get("expected") for item in commands]
        actual = [int(code) for code in matches(r"^ exit (-?\d+) seconds [0-9.e+-]+$")]
        require(actual == declared == EXITS[stage], "unexpected command exits")
        require(all(type(x) is int for x in declared) and "TIMEOUT" not in text, "command failure")
    elif stage in (*MODES, "deps"):
        commands = [record(line) for line in lines if line.startswith('{"label":')]
        require(all(type(c.get("exit")) is int and c["exit"] == 0 for c in commands), "bad exit")
        labels = [c["label"] for c in commands]
        summary = record(lines[-1])
        if stage == "deps":
            base = {"parent-" + key for key in ("decisions", "pixel_buffer", "probe", "consumer", "vectors", "replay")}
            programs = {"vectors", "replay", "consumer"}
            linked = {f"{name}-{mode}" for name in programs for mode in MODES}
            require(set(summary["closures"]) == base | programs and set(summary["otool"]) == linked,
                    "dependency inventory")
            require(Counter(labels) == Counter(base | programs | {"otool-" + name for name in linked}),
                    "dependency commands")
        else:
            expected = [f"test-pixel_buffer-decisions-{stage}", f"test-pixel_buffer-{stage}"]
            declared = [inventory.functional_tests(root, pkg) for pkg in ("pixel_buffer/decisions", "pixel_buffer")]
            counts = [len(names) for _, names in declared]
            require(labels == expected and [summary["test_counts"][k] for k in labels] == counts,
                    "package inventory")
            require([c.get("argv", [])[-2:] for c in commands] ==
                    [["--", inventory.selection(*item)] for item in declared], "test selection")
            require(inventory.COMPLETION.findall(text)
                    == [str(n) for n in counts], "test completions")
            require(not inventory.BENCHMARK_OUTPUT.search(text), "benchmark in ordinary output")
            require(summary["validation"][labels[-1]] == [["MTLDebugDevice", "MTLDebugCommandBuffer"]]
                    and text.count("Metal API Validation Enabled") == 1, "GPU validation")
        return
    else:
        raise ValueError(f"unknown parent stage {stage}")

    if stage == "lean":
        require(matches(r"^axiom audit ok: pixel_buffer/region/(\w+)\.lean .*only propext/Classical\.choice/Quot\.sound\)$")
                == ["Geometry", "Region", "Draw"] and lines[-1] == "audited 29 named theorems", "proof audit")
    elif stage == "vectors":
        rows = [line for line in lines if " | " in line]
        oracle = rows[:7942]
        digest = hashlib.sha256(("\n".join(oracle) + "\n").encode()).hexdigest()
        require(len({line.split(" | ")[0] for line in oracle}) == 7942 and rows == oracle * 3,
                "oracle and two Odin builds disagree")
        require(matches(r"^(oracle|debug|speed) 7942 ([a-f0-9]{64})$") ==
                [(mode, digest) for mode in ("oracle", *MODES)], "vector digests")
        require(matches(r"^vectors-(\w+) rejected 15 malformed tables$") == list(MODES), "malformed inputs")
    elif stage == "quint":
        require(matches(r"^    ok (\w+) passed 1 test\(s\)$") ==
                ["retryTest", "discardTest", "submitTest", "rollbackTest"], "directed inventory")
        require(lines.count("Checked invariants: safe") == 2 and text.count("[ok] No violation found") == 2,
                "random invariants")
        traces = matches(r"^(.+\.itf\.json) (\d+) [a-f0-9]{64}$")
        require(len(traces) == len(set(p for p, _ in traces)) == 204 and
                sum(int(n) for _, n in traces) == 10055, "trace inventory")
        counts = record(lines[-1])
        required = {"skip", "shared-discard", "pending-repeat", "acquire/10", "draw/16", "draw/18",
                    "draw/14", "draw/20", "poll/22", "poll/0", "cancel/17", "destroy/3", "acquire/13",
                    "open/13", "draw/8", "draw/6", "draw/4"} | {f"orientation/{i}" for i in range(8)}
        require(required <= counts.keys() and all(type(n) is int and n > 0 for n in counts.values()),
                "missing transition coverage")
    elif stage == "replay":
        require(matches(r"^Replayed (\d+) traces \(pixel-buffer-region\) leaks=0 bad_frees=0$") == ["204", "1"] * 2
                and lines.count("COVERAGE traces=204 steps=10055") == 2, "incomplete replay")
    elif stage == "native":
        require(lines.count("VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer") == 2
                and text.count("Metal API Validation Enabled") == 2, "GPU validation")
        cases = matches(r"^CASE (\w+) PASS ")
        expected = dict(clip=64, whole=64, edge=28, mirror=2, scissor=2,
                        **dict.fromkeys("blend discard disjoint empty huge identity legacy opaque overlap touch".split(), 4))
        expected["huge"] = 8
        require(Counter(cases[:204]) == Counter(cases[204:]) == expected, "case inventory")
        require(lines.count("REGION cases=204 draws=416 direct=312 copy=108 leaks=0 bad_frees=0") == 2,
                "resource accounting")
    elif stage == "mutations":
        require(matches(r"^  field (.*)$") == ["fx.ca: expected 0 actual 1", "fx.ca: expected 1 actual 0",
                "tot.ca: expected 1 actual 0", "balanced: expected true actual false"], "retain controls")
        require(matches(r"^MISMATCH case=(\w+) path=Direct size=\[.*?\] x=0 y=0 channel=2 actual=(\d+) expected=(\d+) tolerance=0 ")
                == [("mirror", "10", "210"), ("scissor", "200", "7")], "pixel controls")
    elif stage == "benchmark":
        arms = dict.fromkeys(("legacy", "full_region", "clipped_direct", "clipped_copy"), 4)
        require(Counter(matches(r"^BENCH path=(\w+) size=1920x1080 pitch=7680 frames=120 ")) == arms,
                "timing inventory")
        samples = matches(r"^SAMPLES path=(\w+) size=1920x1080 total_ns=([0-9,]+)")
        require(Counter(a for a, _ in samples) == arms and
                all(len(s.split(",")) == 120 and all(int(t) > 0 for t in s.split(",")) for _, s in samples),
                "missing timing samples")
        require(len(matches(r"^AUDIT index=")) == 8 and lines.count("PASS benchmark and 21 negative controls") == 1,
                "missing benchmark controls")
