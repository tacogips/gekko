"""Negative controls for clipping, command ownership and native rendering."""
import hashlib
import json
import shutil

from check_traces import ROOT, project_tool, require, run
from check_native import check_gpu_mutations

# These rectangles share a boundary at x=2, with positive vertical overlap.
TOUCH = """package main
import "core:fmt"
import dec "../../decisions"

main :: proc() {
	p := dec.plan_region(4, 2, {0, 0, 2, 2}, {2, 0, 2, 2}, 0)
	fmt.printfln("status=%v visible=%v width=%d", p.status, p.visible, p.width)
}
"""

UV_CLIP = """package main
import "core:fmt"
import dec "../../decisions"

main :: proc() {
	p := dec.plan_region(4, 2, {-2, 0, 6, 2}, {0, 0, 4, 2}, 0)
	fmt.printfln("status=%v visible=%v x=%d width=%d u_axis=%d u_start=%d u_denominator=%d", p.status, p.visible, p.x, p.width, p.u.axis, p.u.start, p.u.denominator)
}
"""

ANCHORS = {
    "touch": ("if hx <= lx || hy <= ly", "if hx < lx || hy <= ly"),
    "uv_clip": ("xf := Region_Axis{1, lx-d.x, d.width}",
                "xf := Region_Axis{1, 0, d.width}"),
    "retain": ("return result, result.status == .Ok && result.fx.cmd_acq == 1",
               "encoded = result.status == .Ok && result.fx.cmd_acq == 1\n"
               "\tif encoded {result.fx.cmd_acq = 0}\n\treturn result, encoded"),
}


def expect_effect(text, expected, actual):
    lines = text.splitlines()
    require(lines and lines[0].endswith(" step 4 action draw kind STATE_MISMATCH"),
            "wrong failure step or type")
    fields = [line.strip() for line in lines if line.strip().startswith("field ")]
    signature = [f"field fx.ca: expected {expected} actual {actual}"]
    if (expected, actual) == (1, 0):
        signature += ["field tot.ca: expected 1 actual 0",
                      "field balanced: expected true actual false"]
    require(fields == signature,
            "wrong or additional differences")


def check_decision_controls(evidence, log):
    inputs = list((evidence / "traces").glob("submitTest*.itf.json"))
    require(len(inputs) == 1, "need the fresh submission trace")
    trace = inputs[0]
    data = json.loads(trace.read_bytes())
    require(data["states"][4]["result"]["fx"]["ca"] == {"#bigint": "1"}, "wrong draw step")
    print(trace, hashlib.sha256(trace.read_bytes()).hexdigest(), file=log)
    for case, (old, new) in ANCHORS.items():
        tree = evidence / case
        tree.mkdir()
        shutil.copytree(ROOT / "pixel_buffer/decisions", tree / "pixel_buffer/decisions")
        runner = "pixel_buffer/region/replay"
        if case in ("touch", "uv_clip"):
            (tree / runner).mkdir(parents=True)
            program = TOUCH if case == "touch" else UV_CLIP
            (tree / runner / "main.odin").write_text(program)
            print(program, file=log)
        else:
            shutil.copytree(ROOT / runner, tree / runner)
            shutil.copytree(ROOT / "vendor/raven/quint-odin", tree / "vendor/raven/quint-odin")
        source = tree / "pixel_buffer/decisions/region.odin"
        clean = source.read_text()
        require(clean.count(old) == 1, f"ambiguous {case} mutation")
        for mutant in (False, True):
            if mutant:
                source.write_text(clean.replace(old, new))
            exe = tree / ("mutant" if mutant else "control")
            print(case, source, exe.name, hashlib.sha256(source.read_bytes()).hexdigest(),
                  file=log, flush=True)
            run(log, [project_tool("odin"), "build", runner, "-debug", "-vet",
                      "-strict-style", "-warnings-as-errors", "-collection:gekko=.", f"-out:{exe}"], cwd=tree)
            if case == "touch":
                text = run(log, [exe], cwd=tree)
                visible = "true" if mutant else "false"
                require(text.strip() == f"status=Ok visible={visible} width=0", "touch mismatch")
            elif case == "uv_clip":
                text = run(log, [exe], cwd=tree)
                start = 0 if mutant else 2
                require(text.strip() == f"status=Ok visible=true x=0 width=4 u_axis=1 u_start={start} u_denominator=6",
                        "clipped UV mismatch")
            elif mutant:
                expect_effect(run(log, [exe, trace], cwd=tree, expected=1), 1, 0)
            else:
                text = run(log, [exe, trace], cwd=tree)
                require("COVERAGE traces=1 steps=15" in text.splitlines(), "truncated control")
                altered = tree / "wrong-effect.itf.json"
                data["states"][4]["result"]["fx"]["ca"]["#bigint"] = "0"
                altered.write_text(json.dumps(data))
                expect_effect(run(log, [exe, altered], cwd=tree, expected=1), 0, 1)


def check_mutations(evidence):
    with (evidence / "mutations.log").open("x") as log:
        check_decision_controls(evidence, log)
        gpu_log = check_gpu_mutations(evidence)
        log.write(gpu_log.read_text())
    return {"mutations": "mutations.log"}
