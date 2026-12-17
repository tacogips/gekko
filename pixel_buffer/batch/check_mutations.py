"""Seven mandatory pristine/failing/restored mutation controls (design.md §8.1)."""
import hashlib
import json
from pathlib import Path
import re
import shutil

from check_traces import ROOT, require, run, audit_control_mismatch, audit_replay_output
from check_vectors import make_slots, fmt_key, v_layer, h_layer, py_eval_line, parse_output, compare_outputs
from check_native import build_consumer, check_validation

VECTOR_MUTATIONS = {
    "batch-dup-hidden": (
        "decisions/batch.odin",
        "seen_mask |= bit",
        "if plan.visible {seen_mask |= bit}",
        "field=0 expected=17 actual=0",
    ),
    "batch-pipeline-elide": (
        "decisions/batch.odin",
        "if !has_last_alpha || last_alpha != layer.alpha {",
        "if !has_last_alpha || last_alpha != layer.alpha || true {",
        "field=3 expected=1 actual=2",
    ),
}

REPLAY_MUTATION = (
    "batch-commit-cmd-acq",
    "decisions/batch.odin",
    "res.fx.cmd_acq = u64(res.encoded)",
    "res.fx.cmd_acq = 0",
)

GPU_MUTATIONS = {
    "batch-reverse-order": (
        "pool.odin",
        "\tfor i in u32(0) ..< req.count {\n"
        "\t\tif !req.plans[i].visible {continue}\n"
        "\t\tencode_layer(n, enc, &n.leases[req.slots[i]], Alpha(req.alphas[i]), req.plans[i], &last_pipeline)\n"
        "\t}",
        "\tfor k in u32(0) ..< req.count {\n"
        "\t\ti := req.count - 1 - k\n"
        "\t\tif !req.plans[i].visible {continue}\n"
        "\t\tencode_layer(n, enc, &n.leases[req.slots[i]], Alpha(req.alphas[i]), req.plans[i], &last_pipeline)\n"
        "\t}",
        "overlap_order",
        "READBACK overlap_order completed x=2 y=2 channel=2 actual=125",
        "READBACK overlap_order completed x=2 y=2 channel=2 actual=220",
        "MISMATCH case=overlap_order oracle=seq size=[6, 6] x=2 y=2 channel=0 actual=20 expected=30 tolerance=0",
    ),
    "batch-skip-pipeline-switch": (
        "pool.odin",
        "if last_pipeline^ != pipeline {",
        "if last_pipeline^ == nil {",
        "alpha_switch",
        "READBACK alpha_switch completed x=2 y=0 channel=2 actual=140",
        "READBACK alpha_switch completed x=2 y=0 channel=2 actual=80",
        "MISMATCH case=alpha_switch oracle=seq size=[4, 4] x=2 y=0 channel=0 actual=110 expected=160 tolerance=0",
    ),
    "batch-redundant-bind": (
        "pool.odin",
        "last_pipeline^ = pipeline",
        "_ = last_pipeline",
        "coalesce_binds",
        "CASE coalesce_binds PASS size=[16, 8] layers=4 visible=4 encoders=1 binds=1 draws=4",
        None,
        "MISMATCH case=coalesce_binds pipeline_binds actual=4 expected=1",
    ),
}


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def verify_vector_mutation_verdict(name, phase, actual_text, expected_parsed, expected_diag):
    require(phase in ("pristine", "failing", "restored"), f"{name}: unknown phase {phase!r}")
    inputs_set = set(expected_parsed.keys())
    actual_parsed = parse_output(actual_text, inputs_set)
    if phase in ("pristine", "restored"):
        compare_outputs(expected_parsed, actual_parsed, f"{name}-{phase}")
        return
    try:
        compare_outputs(expected_parsed, actual_parsed, f"{name}-mutant")
    except ValueError as exc:
        msg = str(exc)
        require(expected_diag in msg, f"{name} mutant diverged for wrong reason: {msg}")
        return
    raise ValueError(f"{name} mutant survived vector comparison!")


def verify_gpu_mutation_verdict(name, phase, code, text, spec):
    require(phase in ("pristine", "failing", "restored"), f"{name}: unknown phase {phase!r}")
    _, _, _, case_name, pristine_marker, mutant_readback, mutant_mismatch = spec
    check_validation(text)
    if phase in ("pristine", "restored"):
        summary = [line for line in text.splitlines() if line == "BATCH_CONSUMER" or line.startswith("BATCH_CONSUMER ")]
        require(code == 0 and pristine_marker in text and "MISMATCH" not in text and "FAIL" not in text
                and not re.search(r"leaked|bad free|incorrect free", text, re.I)
                and len(summary) == 1
                and re.fullmatch(
                    r"BATCH_CONSUMER cases=[1-9]\d* draws=\d+ encoders=\d+ binds=\d+ leaks=0 bad_frees=0",
                    summary[0],
                ) is not None,
                f"{name} {phase} failed unexpectedly:\n{text}")
        return
    require(code == 1, f"{name} mutant survived with exit {code}")
    require(pristine_marker not in text, f"{name} mutant unexpectedly emitted pristine marker {pristine_marker!r}:\n{text}")
    if mutant_readback is not None:
        require(mutant_readback in text, f"{name} mutant missing predicted readback {mutant_readback!r}:\n{text}")
    require(mutant_mismatch in text, f"{name} mutant missing predicted mismatch {mutant_mismatch!r}:\n{text}")


def run_vector_mutations(work, log):
    # Targeted keys covering hidden duplicate and same-alpha coalescing.
    s4 = make_slots(4)
    k_dup = fmt_key(1, 4, 0, 8, 8, 0, s4, [h_layer(1, 0, alpha=0), v_layer(1, 0, alpha=1)])
    k_same = fmt_key(1, 4, 0, 8, 8, 0, s4, [v_layer(1, 0, alpha=0), v_layer(1, 1, alpha=0)])
    keys_file = work / "mut_keys.tsv"
    keys_file.write_text(k_dup + "\n" + k_same + "\n")
    exp_text = py_eval_line(k_dup) + "\n" + py_eval_line(k_same) + "\n"
    expected_parsed = parse_output(exp_text, {k_dup, k_same})

    for name, (rel_file, old, new, diag) in VECTOR_MUTATIONS.items():
        tree = work / name
        tree.mkdir()
        shutil.copytree(ROOT / "pixel_buffer/decisions", tree / "pixel_buffer/decisions")
        shutil.copytree(ROOT / "pixel_buffer/batch/vectors", tree / "pixel_buffer/batch/vectors")
        source = tree / "pixel_buffer" / rel_file
        clean = source.read_bytes()
        clean_text = clean.decode()
        require(clean_text.count(old) == 1, f"ambiguous mutation anchor for {name}")
        pristine_sha = sha(source)

        for phase in ("pristine", "failing", "restored"):
            if phase == "failing":
                source.write_text(clean_text.replace(old, new, 1))
                require(sha(source) != pristine_sha, f"{name}: mutant hash unchanged")
            elif phase == "restored":
                source.write_bytes(clean)
                require(sha(source) == pristine_sha, f"{name}: restored hash mismatch")
            print(f"MUTATION name={name} phase={phase} file={rel_file} sha256={sha(source)}", file=log, flush=True)
            exe = tree / f"vectors-{phase}"
            run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/batch/vectors",
                      "-debug", "-vet", "-strict-style", "-warnings-as-errors", f"-out:{exe}"], cwd=tree)
            out = run(log, [exe, keys_file], cwd=tree)
            verify_vector_mutation_verdict(name, phase, out, expected_parsed, diag)


def run_replay_mutation(evidence, work, log):
    happy_list = list((evidence / "traces").glob("batchHappyAndReverseRetireTest.*.itf.json"))
    require(len(happy_list) == 1, "missing batchHappyAndReverseRetireTest trace")
    happy_trace = happy_list[0]

    # Control #3: batch-commit-cmd-acq (pristine / failing / restored)
    name, rel_file, old, new = REPLAY_MUTATION
    tree = work / name
    tree.mkdir()
    shutil.copytree(ROOT / "pixel_buffer/decisions", tree / "pixel_buffer/decisions")
    shutil.copytree(ROOT / "pixel_buffer/batch/replay", tree / "pixel_buffer/batch/replay")
    shutil.copytree(ROOT / "vendor/raven/quint-odin", tree / "vendor/raven/quint-odin")
    source = tree / "pixel_buffer" / rel_file
    clean = source.read_bytes()
    clean_text = clean.decode()
    require(clean_text.count(old) == 1, f"ambiguous mutation anchor for {name}")
    pristine_sha = sha(source)

    for phase in ("pristine", "failing", "restored"):
        if phase == "failing":
            source.write_text(clean_text.replace(old, new, 1))
            require(sha(source) != pristine_sha, f"{name}: mutant hash unchanged")
        elif phase == "restored":
            source.write_bytes(clean)
            require(sha(source) == pristine_sha, f"{name}: restored hash mismatch")
        print(f"MUTATION name={name} phase={phase} file={rel_file} sha256={sha(source)}", file=log, flush=True)
        exe = tree / f"replay-{phase}"
        run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/batch/replay",
                  "-debug", "-vet", "-strict-style", "-warnings-as-errors",
                  "-collection:gekko=.", f"-out:{exe}"], cwd=tree)
        if phase in ("pristine", "restored"):
            out = run(log, [exe, happy_trace], cwd=tree, expected=0)
            audit_replay_output(out, 1, 15, f"{name}-{phase}")
        else:
            out = run(log, [exe, happy_trace], cwd=tree, expected=1)
            audit_control_mismatch(out, 6, "draw_batch", [
                "field fx.ca: expected 4 actual 0",
                "field tot.ca: expected 4 actual 0",
                "field balanced: expected true actual false",
            ])

    # Control #4: batch-itf-falsified (pristine / failing variants / restored trace copy)
    itf_dir = work / "batch-itf-falsified"
    itf_dir.mkdir()
    trace_copy = itf_dir / "happy.itf.json"
    clean_trace = happy_trace.read_bytes()
    trace_copy.write_bytes(clean_trace)
    pristine_trace_sha = sha(trace_copy)
    exe = tree / "replay-restored"

    # Pristine
    print(f"MUTATION name=batch-itf-falsified phase=pristine sha256={pristine_trace_sha}", file=log, flush=True)
    out = run(log, [exe, trace_copy], cwd=tree, expected=0)
    audit_replay_output(out, 1, 15, "batch-itf-falsified-pristine")

    # Failing variants
    for variant in ("falsified-binds", "extra-field", "empty-trace", "init-only"):
        data = json.loads(clean_trace)
        if variant == "falsified-binds":
            data["states"][6]["batch_binds"]["#bigint"] = "7"
        elif variant == "extra-field":
            data["states"][6]["act"]["bogus_key"] = 1
        elif variant == "empty-trace":
            data["states"] = []
        else:
            data["states"] = data["states"][:1]
        trace_copy.write_text(json.dumps(data))
        require(sha(trace_copy) != pristine_trace_sha, f"itf {variant} hash unchanged")
        print(f"MUTATION name=batch-itf-falsified phase=failing variant={variant} sha256={sha(trace_copy)}", file=log, flush=True)
        out = run(log, [exe, trace_copy], cwd=tree, expected=1)
        if variant == "falsified-binds":
            audit_control_mismatch(out, 6, "draw_batch", ["field batch_binds: expected 7 actual 2"])
        elif variant == "extra-field":
            require("kind DECODE" in out and "Unexpected_Field: act/bogus_key" in out, f"bad extra-field diag: {out}")
        elif variant == "empty-trace":
            require("kind BAD_TRACE" in out, f"bad empty-trace diag: {out}")
        else:
            require("batch: no transitions" in out, f"bad init-only diag: {out}")

    # Restored
    trace_copy.write_bytes(clean_trace)
    require(sha(trace_copy) == pristine_trace_sha, "batch-itf-falsified restored hash mismatch")
    print(f"MUTATION name=batch-itf-falsified phase=restored sha256={sha(trace_copy)}", file=log, flush=True)
    out = run(log, [exe, trace_copy], cwd=tree, expected=0)
    audit_replay_output(out, 1, 15, "batch-itf-falsified-restored")


def run_gpu_mutations(work, log):
    for name, spec in GPU_MUTATIONS.items():
        rel_file, old, new, case_name, _, _, _ = spec
        tree = work / name
        tree.mkdir()
        for d in ("gpu", "metal", "gputest", "pixel_buffer"):
            shutil.copytree(ROOT / d, tree / d)
        source = tree / "pixel_buffer" / rel_file
        clean = source.read_bytes()
        clean_text = clean.decode()
        require(clean_text.count(old) == 1, f"ambiguous mutation anchor for {name}")
        pristine_sha = sha(source)

        for phase in ("pristine", "failing", "restored"):
            if phase == "failing":
                source.write_text(clean_text.replace(old, new, 1))
                require(sha(source) != pristine_sha, f"{name}: mutant hash unchanged")
            elif phase == "restored":
                source.write_bytes(clean)
                require(sha(source) == pristine_sha, f"{name}: restored hash mismatch")
            print(f"MUTATION name={name} phase={phase} file={rel_file} sha256={sha(source)}", file=log, flush=True)
            exe = tree / f"consumer-{phase}"
            build_consumer(log, tree, exe, "debug")
            expected_code = 1 if phase == "failing" else 0
            out = run(log, ["env", "MTL_DEBUG_LAYER=1", exe, case_name], cwd=tree, expected=expected_code)
            verify_gpu_mutation_verdict(name, phase, expected_code, out, spec)


def check_mutations(evidence):
    work = evidence / "mutations-work"
    work.mkdir()
    with (evidence / "mutations.log").open("x") as log:
        run_vector_mutations(work, log)
        run_replay_mutation(evidence, work, log)
        run_gpu_mutations(work, log)
        print("MUTATIONS_OK controls=7", file=log, flush=True)
    return {"mutations": "mutations.log"}
