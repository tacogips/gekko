"""Real Metal readbacks for clipped pixel buffers, including two GPU negative controls."""
from collections import Counter
import hashlib
from pathlib import Path
import re
import shutil

from check_traces import ROOT, project_tool, require, run

DIAGNOSTIC = re.compile(
    r"failed assertion|validation (?:error|failure|warning)|\[MTLDebug\w+ [A-Za-z:]+\]|"
    r"MTLDebug\w*[ :].*(?:error|invalid|violat)", re.I)
CLASS = "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer"
SUMMARY = "REGION cases=204 draws=416 direct=312 copy=108 leaks=0 bad_frees=0"
CASES = dict(mirror=1, scissor=1, clip=32, whole=32, legacy=2, identity=2, blend=2,
             opaque=2, edge=14, touch=2, empty=2, huge=4, disjoint=2, overlap=2, discard=2)
EXPECTED_CASES = Counter()
for case, count in CASES.items():
    if case in ("clip", "whole"):
        for size in ("19, 13", "38, 26"):
            EXPECTED_CASES[(case, size, "2")] = count // 2
    else:
        size = {"mirror": "3, 1", "scissor": "4, 2"}.get(case, "7, 5")
        EXPECTED_CASES[(case, size, "3" if case in ("disjoint", "overlap") else "2")] = count

MUTATIONS = {
    "mirror": ("decisions/region.odin", "case 4: p.u, p.v = xr, yf",
               "case 4: p.u, p.v = xf, yf", 210, 10),
    "scissor": ("pool.odin", "NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)",
                "NS.UInteger(plan.x - min(plan.x, 1)), NS.UInteger(plan.y), "
                "NS.UInteger(plan.width + min(plan.x, 1))", 7, 200),
}


def build(log, cwd, exe, mode):
    run(log, [project_tool("odin"), "build", "pixel_buffer/region/consumer",
              "-vet", "-strict-style", "-warnings-as-errors",
              "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"], cwd=cwd)


def validated(text):
    validation = [line for line in text.splitlines() if line.startswith("VALIDATION")]
    require(validation == [CLASS] and not DIAGNOSTIC.search(text),
            "missing or failed Metal validation")
    devices = [line for line in text.splitlines() if line.startswith("DEVICE")]
    require(len(devices) == 1 and re.fullmatch(r"DEVICE \S.*", devices[0]),
            "missing, malformed or duplicate device")


def native_verdict(text, mode):
    validated(text)
    lines = text.splitlines()
    case_lines = [line for line in lines if line.startswith("CASE")]
    rows = [re.fullmatch(r"CASE (\w+) PASS path=(Direct|Copy) size=\[(\d+, \d+)\] draws=(\d+)", line)
            for line in case_lines]
    require(all(rows), f"malformed {mode} case")
    for path in ("Direct", "Copy"):
        require(Counter((row.group(1), row.group(3), row.group(4))
                        for row in rows if row.group(2) == path) == EXPECTED_CASES,
                f"missing {mode} {path} cases")
    require([line for line in lines if line.startswith("REGION")] == [SUMMARY]
            and "MISMATCH" not in text and "FAIL" not in text,
            f"incorrect {mode} native results")


def check_native(evidence):
    work = evidence / "native"
    work.mkdir()
    with (work / "native.log").open("x") as log:
        for mode in ("debug", "speed"):
            exe = work / mode
            build(log, ROOT, exe, mode)
            text = run(log, ["env", "MTL_DEBUG_LAYER=1", exe])
            native_verdict(text, mode)
    return {"native": "native/native.log"}


def verdict(case, code, text, mutant):
    validated(text)
    _, _, _, expected, wrong = MUTATIONS[case]
    sample = wrong if mutant else expected
    line = f"READBACK {case} completed path=Direct x=0 y=0 channel=2 actual={sample}"
    readbacks = [row for row in text.splitlines() if row.startswith("READBACK")]
    require(readbacks == [line], f"missing or ambiguous {case} readback")
    if not mutant:
        lines = text.splitlines()
        passes = [line for line in lines if line.startswith("CASE")]
        summaries = [line for line in lines if line.startswith("REGION")]
        size = "[3, 1]" if case == "mirror" else "[4, 2]"
        require(code == 0 and "FAIL" not in text and "MISMATCH" not in text
                and passes == [f"CASE {case} PASS path=Direct size={size} draws=2"]
                and summaries == ["REGION cases=1 draws=2 direct=2 copy=0 leaks=0 bad_frees=0"],
                f"broken {case} control")
        return
    size = "[3, 1]" if case == "mirror" else "[4, 2]"
    mismatch = (f"MISMATCH case={case} path=Direct size={size} x=0 y=0 channel=2 "
                f"actual={wrong} expected={expected} tolerance=0 layers=")
    lines = text.splitlines()
    require(code == 1 and text.count("MISMATCH") == 1
            and any(row.startswith(mismatch) for row in lines)
            and text.count("FAIL") == 1
            and any(row.startswith(f"FAIL case={case} path=Direct size={size} action=pixels ") for row in lines)
            and not any(row.startswith(("CASE", "REGION")) for row in lines),
            f"unexpected {case} failure")


def check_gpu_mutations(evidence):
    """Two of the four required mutations. The outer gate also checks vectors and effects."""
    work = evidence / "gpu-controls"
    work.mkdir()
    with (work / "gpu.log").open("x") as log:
        for case, (file, old, new, _, _) in MUTATIONS.items():
            tree = work / case
            tree.mkdir()
            for directory in ("gpu", "metal", "gputest", "pixel_buffer"):
                shutil.copytree(ROOT / directory, tree / directory)
            source = tree / "pixel_buffer" / file
            clean = source.read_text()
            require(clean.count(old) == 1, f"ambiguous {case} anchor")
            for mutant in (False, True):
                if mutant:
                    source.write_text(clean.replace(old, new))
                print(case, source, "mutant" if mutant else "control",
                      hashlib.sha256(source.read_bytes()).hexdigest(), file=log, flush=True)
                exe = tree / ("mutant" if mutant else "control")
                build(log, tree, exe, "debug")
                text = run(log, ["env", "MTL_DEBUG_LAYER=1", exe, case], cwd=tree, expected=int(mutant))
                verdict(case, int(mutant), text, mutant)
    return work / "gpu.log"
