"""Real Metal readbacks for clipped pixel buffers, including two GPU negative controls."""
from collections import Counter
import hashlib
from pathlib import Path
import re
import shutil

from check_traces import ROOT, require, run

DIAGNOSTIC = re.compile(
    r"failed assertion|validation (?:error|failure|warning)|\[MTLDebug\w+ [A-Za-z:]+\]|"
    r"MTLDebug\w*[ :].*(?:error|invalid|violat)", re.I)
CLASS = "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer"
SUMMARY = "REGION cases=204 draws=416 direct=312 copy=108 leaks=0 bad_frees=0"
CASES = dict(mirror=1, scissor=1, clip=32, whole=32, legacy=2, identity=2, blend=2,
             opaque=2, edge=14, touch=2, empty=2, huge=4, disjoint=2, overlap=2, discard=2)
MUTATIONS = {
    "mirror": ("decisions/region.odin", "case 4: p.u, p.v = xr, yf",
               "case 4: p.u, p.v = xf, yf", 210, 10),
    "scissor": ("pool.odin", "NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)",
                "NS.UInteger(plan.x - min(plan.x, 1)), NS.UInteger(plan.y), "
                "NS.UInteger(plan.width + min(plan.x, 1))", 7, 200),
}


def build(log, cwd, exe, mode):
    run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/region/consumer",
              "-vet", "-strict-style", "-warnings-as-errors",
              "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"], cwd=cwd)


def validated(text):
    require(text.splitlines().count(CLASS) == 1 and not DIAGNOSTIC.search(text),
            "missing or failed Metal validation")
    require(re.search(r"^DEVICE \S+", text, re.M), "missing device")


def check_native(evidence):
    work = evidence / "native"
    work.mkdir()
    with (work / "native.log").open("x") as log:
        for mode in ("debug", "speed"):
            exe = work / mode
            build(log, ROOT, exe, mode)
            text = run(log, ["env", "MTL_DEBUG_LAYER=1", exe])
            validated(text)
            rows = re.findall(r"^CASE (\w+) PASS path=(Direct|Copy) size=.+ draws=\d+$", text, re.M)
            for path in ("Direct", "Copy"):
                require(Counter(k for k, p in rows if p == path) == CASES, f"missing {mode} {path} cases")
            require(text.splitlines().count(SUMMARY) == 1 and "MISMATCH" not in text and "FAIL" not in text,
                    f"incorrect {mode} native results")
    return {"native": "native/native.log"}


def verdict(case, code, text, mutant):
    validated(text)
    _, _, _, expected, wrong = MUTATIONS[case]
    sample = wrong if mutant else expected
    line = f"READBACK {case} completed path=Direct x=0 y=0 channel=2 actual={sample}"
    require(text.splitlines().count(line) == 1, f"missing {case} readback")
    if not mutant:
        require(code == 0 and "FAIL" not in text and "MISMATCH" not in text
                and f"CASE {case} PASS path=Direct " in text and "REGION cases=1 " in text,
                f"broken {case} control")
        return
    size = "[3, 1]" if case == "mirror" else "[4, 2]"
    mismatch = (f"MISMATCH case={case} path=Direct size={size} x=0 y=0 channel=2 "
                f"actual={wrong} expected={expected} tolerance=0 layers=")
    require(code == 1 and text.count("MISMATCH") == 1 and mismatch in text
            and text.count("FAIL") == 1 and f"FAIL case={case} path=Direct size={size} action=pixels " in text,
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
