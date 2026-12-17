"""Generate and replay Quint traces for ordered multi-layer video batching."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BATCH = ROOT / "pixel_buffer/batch"
SPEC = BATCH / "batch.qnt"
RAVEN = ROOT / ".raven/raven"

DIRECTED = {
    "batchHappyAndReverseRetireTest": 15,
    "batchMixedHiddenAndCoalesceTest": 12,
    "batchPrecommitDiscardTest": 14,
    "batchRejectionsAndEncoderRollbackTest": 26,
    "batchCompletionErrorAndStaleReuseTest": 16,
}
SEEDS = (41, 73)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(log, argv, cwd=ROOT, expected=0, timeout=1800, env=None):
    args = list(map(str, argv))
    run_env = {**os.environ, **(env or {})}
    print(json.dumps(dict(
        argv=args,
        cwd=str(cwd),
        log=log.name,
        expected=expected,
        env={k: run_env.get(k) for k in ("MISE_JOBS", "TMPDIR", "TMP", "TEMP", "MTL_DEBUG_LAYER")},
    )), file=log, flush=True)
    start = time.monotonic()
    with subprocess.Popen(args, cwd=cwd, env=run_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          start_new_session=True) as proc:
        try:
            data = proc.communicate(timeout=timeout)[0]
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            data = proc.communicate()[0]
            print(data.decode(errors="replace"), "TIMEOUT", proc.returncode,
                  round(time.monotonic() - start, 3), file=log, flush=True)
            raise
    output = data.decode(errors="replace")
    print(output, "exit", proc.returncode, "seconds", round(time.monotonic() - start, 3), file=log, flush=True)
    if proc.returncode != expected:
        raise RuntimeError(f"exit {proc.returncode}, expected {expected}: {args[0]} ({log.name})")
    return output


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def _invalid_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def parse_bigint(value, path=""):
    require(isinstance(value, dict) and set(value) == {"#bigint"}, f"malformed bigint in {path}")
    text = value["#bigint"]
    require(isinstance(text, str) and re.fullmatch(r"0|-?[1-9][0-9]*", text) is not None,
            f"noncanonical bigint {text!r} in {path}")
    return int(text)


def inspect_trace(path, steps, counts, random_counts=None):
    require(isinstance(steps, int) and not isinstance(steps, bool) and steps > 0,
            f"invalid expected step count {steps!r} for {path}")
    raw = path.read_bytes()
    itf = json.loads(raw, object_pairs_hook=_unique_object, parse_constant=_invalid_constant)
    require(isinstance(itf, dict) and isinstance(itf.get("#meta"), dict) and itf["#meta"].get("status") == "ok",
            f"failed trace {path}")
    states = itf.get("states")
    require(isinstance(states, list) and len(states) == steps + 1,
            f"wrong trace length {path}: got {len(states) if isinstance(states, list) else type(states).__name__} want {steps + 1}")
    require(isinstance(states[0], dict) and isinstance(states[0].get("act"), dict)
            and states[0]["act"].get("op") == "init", f"missing initialization {path}")
    require(states[0].get("legal") is True, f"illegal initialization {path}")

    def bump(key):
        counts[key] += 1
        if random_counts is not None:
            random_counts[key] += 1

    for prev, state in zip(states, states[1:]):
        require(isinstance(state, dict) and isinstance(state.get("act"), dict),
                f"malformed state entry {path}")
        require(state.get("legal") is True, f"illegal transition {path}")
        act = state["act"]
        op = act.get("op")
        require(isinstance(op, str) and op != "init", f"repeated or invalid initialization {path}")
        st = parse_bigint(state.get("status"), path)
        enc = parse_bigint(state.get("batch_encoded"), path)
        binds = parse_bigint(state.get("batch_binds"), path)
        raw_prev_disp = prev.get("disp")
        raw_cur_disp = state.get("disp")
        require(isinstance(raw_prev_disp, list) and isinstance(raw_cur_disp, list)
                and len(raw_prev_disp) == 2 and len(raw_cur_disp) == 2,
                f"malformed disp array in {path}")
        prev_disp = [parse_bigint(v, path) for v in raw_prev_disp]
        cur_disp = [parse_bigint(v, path) for v in raw_cur_disp]
        prev_st = prev.get("st")
        cur_st = state.get("st")
        require(isinstance(prev_st, dict) and isinstance(prev_st.get("sl"), list)
                and isinstance(cur_st, dict) and isinstance(cur_st.get("sl"), list)
                and len(prev_st["sl"]) == 4 and len(cur_st["sl"]) == 4,
                f"malformed slot state in {path}")
        prev_slots = prev_st["sl"]
        cur_slots = cur_st["sl"]

        bump(f"{op}/{st}")

        if op == "draw_batch" and st == 0:
            layers = act.get("layers")
            require(isinstance(layers, list), f"malformed layers list in {path}")
            n_layers = len(layers)
            if enc >= 2:
                bump("multi_layer_visible")
            if 0 < enc < n_layers:
                bump("mixed_visible_hidden")
            if enc == 0:
                bump("all_hidden")
            if enc >= 2 and binds < enc:
                bump("pipeline_elide")

        if op == "cancel" and st == 0:
            if 4 in cur_disp and 4 not in prev_disp:
                bump("precommit_discard")
            reg_idx = parse_bigint(act.get("reg"), path)
            prev_regs = prev.get("regs")
            require(isinstance(prev_regs, list) and 0 <= reg_idx < len(prev_regs)
                    and isinstance(prev_regs[reg_idx], dict),
                    f"malformed regs or reg index in {path}")
            tk = prev_regs[reg_idx]
            slot = parse_bigint(tk.get("s"), path)
            if 0 <= slot < 4:
                prev_binding = prev.get("binding")
                require(isinstance(prev_binding, list) and slot < len(prev_binding),
                        f"malformed binding array in {path}")
                bcmd = parse_bigint(prev_binding[slot], path)
                if bcmd > 0:
                    require(bcmd <= len(prev_disp), f"binding command index out of range in {path}")
                    if prev_disp[bcmd - 1] == 4:
                        bump("sibling_cancel_disp4")

        if op in ("draw_batch", "draw_single") and st == 18:
            cslot = parse_bigint(act.get("cmd_slot"), path)
            require(0 <= cslot < len(prev_disp), f"cmd_slot out of range in {path}")
            if prev_disp[cslot] == 4:
                bump("redraw_phase_disp4")

        if op == "acquire" and st == 0:
            require(len(prev_slots) == len(cur_slots), f"mismatched slot array lengths in {path}")
            for psl, csl in zip(prev_slots, cur_slots):
                require(isinstance(psl, dict) and isinstance(csl, dict), f"malformed slot entry in {path}")
                if parse_bigint(psl.get("ph"), path) == 0 and parse_bigint(csl.get("ph"), path) == 1:
                    if parse_bigint(csl.get("gen"), path) >= 2:
                        bump("slot_reuse")

    return hashlib.sha256(raw).hexdigest()


def audit_quint_output(output, directed=None):
    lines = [line.strip() for line in output.splitlines()]
    if directed is not None:
        tests = [line for line in lines if re.match(r"(?:ok|fail)(?:\s|$)", line)]
        summaries = [line for line in lines if re.match(r"\d+\s+(?:passing|failing)\b", line)]
        require(tests == [f"ok {directed} passed 1 test(s)"] and len(summaries) == 1
                and re.fullmatch(r"1 passing \(\d+ms\)", summaries[0]) is not None,
                f"invalid directed Quint output {directed}")
    else:
        invariants = [line for line in lines if line.startswith("Checked invariants")]
        verdicts = [line for line in lines if re.match(r"\[(?:ok|error|fail)\b", line)]
        require(invariants == ["Checked invariants: safe"] and len(verdicts) == 1
                and re.fullmatch(r"\[ok\] No violation found \(\d+ms at \d+ traces/second\)\.",
                                 verdicts[0]) is not None,
                "invalid Quint invariant output")


def generate(work, log):
    names = re.findall(r"^\s*run\s+(\w+)\s*=", SPEC.read_text(), re.M)
    require(sorted(names) == sorted(DIRECTED), f"directed trace inventory drift: {names}")
    print(f"spec={SPEC} sha256={hashlib.sha256(SPEC.read_bytes()).hexdigest()}", file=log)
    quint = ["mise", "exec", "--", "quint"]
    run(log, [*quint, "--version"])
    run(log, [RAVEN, "quint", "check", SPEC])
    directed_files = {}
    for name, length in DIRECTED.items():
        pattern = name + ".{}.itf.json"
        output = run(log, [*quint, "test", SPEC, "--backend", "rust", "--seed", 41,
                           "--match", f"^{name}$", "--max-samples", 1, "--out-itf", pattern], cwd=work)
        paths = list(work.glob(name + ".*.itf.json"))
        require(len(paths) == 1, f"missing directed test {name}")
        audit_quint_output(output, name)
        directed_files[paths[0]] = length

    random_files = {}
    for seed in SEEDS:
        folder = work / f"seed-{seed}"
        folder.mkdir()
        output = run(log, [*quint, "run", SPEC, "--backend", "rust", "--init", "init",
                           "--step", "step", "--invariant", "safe", "--seed", seed,
                           "--max-samples", 100, "--n-traces", 100, "--max-steps", 50,
                           "--out-itf", "random.{}.itf.json"], cwd=folder)
        paths = sorted(folder.glob("*.itf.json"))
        require(len(paths) == 100, f"seed {seed} produced {len(paths)} traces")
        audit_quint_output(output)
        random_files.update(dict.fromkeys(paths, 50))
    return directed_files, random_files


REQUIRED_RANDOM_COVERAGE = {
    "multi_layer_visible",
    "mixed_visible_hidden",
    "all_hidden",
    "pipeline_elide",
    "precommit_discard",
    "sibling_cancel_disp4",
    "redraw_phase_disp4",
    "slot_reuse",
    "draw_batch/1",
    "draw_batch/2",
    "draw_batch/4",
    "draw_batch/6",
    "draw_batch/8",
    "draw_batch/14",
    "draw_batch/16",
    "draw_batch/17",
    "draw_batch/18",
    "draw_batch/19",
    "draw_batch/20",
    "poll/0",
    "poll/21",
    "poll/22",
    "destroy/0",
    "destroy/3",
}


def audit(directed_files, random_files, log):
    all_counts = Counter()
    random_counts = Counter()
    for path, steps in directed_files.items():
        digest = inspect_trace(path, steps, all_counts, None)
        print("DIRECTED", path.name, steps, digest, file=log)
    for path, steps in random_files.items():
        digest = inspect_trace(path, steps, all_counts, random_counts)
        print("RANDOM", path.relative_to(path.parents[1]), steps, digest, file=log)
    print("ALL_COUNTS", json.dumps(all_counts, sort_keys=True), file=log)
    print("RANDOM_COUNTS", json.dumps(random_counts, sort_keys=True), file=log, flush=True)
    missing = REQUIRED_RANDOM_COVERAGE - random_counts.keys()
    require(not missing, f"missing random transition coverage: {sorted(missing)}")


def audit_replay_output(output, trace_count, step_count, mode):
    lines = output.splitlines()
    require(lines == [
        f"Replayed {trace_count} traces (pixel-buffer-batch) leaks=0 bad_frees=0",
        f"COVERAGE traces={trace_count} steps={step_count}",
    ], f"incomplete or leaky {mode} replay: {lines!r}")


def audit_control_mismatch(output, step, action, expected_fields):
    lines = output.splitlines()
    require(len(lines) == len(expected_fields) + 5
            and bool(re.fullmatch(rf".+ step {step} action {action} kind STATE_MISMATCH", lines[0]))
            and bool(re.fullmatch(rf"  trace: source=.+ state_index={step}", lines[1]))
            and lines[2].startswith(f'  action: Action{{op = "{action}", ')
            and lines[2].endswith("}")
            and lines[3] == "  detail: implementation state differs from the model"
            and lines[4:-1] == ["  " + f for f in expected_fields]
            and bool(re.fullmatch(r"  replay: .+", lines[-1])),
            f"unexpected replay discrepancy output:\n{output}")


def run_negative_controls(work, exe, happy_trace, log):
    # Executed ONLY after every unmodified trace passes on this exact executable.
    base = json.loads(happy_trace.read_bytes())
    require(base["states"][6]["act"]["op"] == "draw_batch"
            and base["states"][6]["batch_binds"] == {"#bigint": "2"},
            "unexpected draw_batch step in batchHappyAndReverseRetireTest")

    # 1. Falsified pipeline_binds (`batch_binds`) field -> STATE_MISMATCH + quint shrink
    bad_binds = json.loads(happy_trace.read_bytes())
    bad_binds["states"][6]["batch_binds"]["#bigint"] = "9"
    p_binds = work / f"{exe.name}-falsified-binds.invalid.json"
    p_binds.write_text(json.dumps(bad_binds))
    out = run(log, [exe, p_binds], expected=1)
    audit_control_mismatch(out, 6, "draw_batch", ["field batch_binds: expected 9 actual 2"])

    # Run .raven/raven quint shrink on the deterministic failing trace.
    shrunk = work / f"{exe.name}-falsified-binds.min.json"
    run(log, [RAVEN, "quint", "shrink", p_binds, shrunk, "--runner", exe])
    shrunk_data = json.loads(shrunk.read_bytes(), object_pairs_hook=_unique_object, parse_constant=_invalid_constant)
    require(isinstance(shrunk_data, dict) and isinstance(shrunk_data.get("states"), list)
            and len(shrunk_data["states"]) == 7,
            f"wrong shrunk prefix length: {len(shrunk_data['states']) if isinstance(shrunk_data, dict) and isinstance(shrunk_data.get('states'), list) else type(shrunk_data).__name__}")
    out_min = run(log, [exe, shrunk], expected=1)
    audit_control_mismatch(out_min, 6, "draw_batch", ["field batch_binds: expected 9 actual 2"])

    # 2. Extra JSON field in `act` -> DECODE Unexpected_Field
    bad_extra = json.loads(happy_trace.read_bytes())
    bad_extra["states"][6]["act"]["extra"] = True
    p_extra = work / f"{exe.name}-extra.invalid.json"
    p_extra.write_text(json.dumps(bad_extra))
    out_extra = run(log, [exe, p_extra], expected=1)
    require("kind DECODE" in out_extra and "Unexpected_Field: act/extra" in out_extra,
            f"extra field rejected for wrong reason:\n{out_extra}")

    # 3. Empty trace (`states: []`) -> BAD_TRACE
    bad_empty = json.loads(happy_trace.read_bytes())
    bad_empty["states"] = []
    p_empty = work / f"{exe.name}-empty.invalid.json"
    p_empty.write_text(json.dumps(bad_empty))
    out_empty = run(log, [exe, p_empty], expected=1)
    require("kind BAD_TRACE" in out_empty, f"empty trace rejected for wrong reason:\n{out_empty}")

    # 4. Init-only trace (`states: [states[0]]`) -> no transitions
    bad_init = json.loads(happy_trace.read_bytes())
    bad_init["states"] = bad_init["states"][:1]
    p_init = work / f"{exe.name}-init-only.invalid.json"
    p_init.write_text(json.dumps(bad_init))
    out_init = run(log, [exe, p_init], expected=1)
    require("batch: no transitions" in out_init, f"init-only trace rejected for wrong reason:\n{out_init}")


def replay(work, all_files, happy_trace, log):
    ordered = list(all_files.keys())
    total_steps = sum(all_files.values())
    for mode in ("debug", "speed"):
        exe = work / f"replay-{mode}"
        run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/batch/replay",
                  "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                  "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"])
        output = run(log, [exe, *ordered])
        audit_replay_output(output, len(ordered), total_steps, mode)
        run_negative_controls(work, exe, happy_trace, log)


def check_traces(evidence):
    work = evidence / "traces"
    work.mkdir()
    with (evidence / "quint.log").open("x") as log:
        directed_files, random_files = generate(work, log)
        audit(directed_files, random_files, log)
    all_files = {**directed_files, **random_files}
    happy_trace = next(p for p in directed_files if p.name.startswith("batchHappyAndReverseRetireTest"))
    with (evidence / "replay.log").open("x") as log:
        replay(work, all_files, happy_trace, log)
    return {"quint": "quint.log", "replay": "replay.log"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    out = parser.parse_args().evidence.resolve(strict=True)
    require(out.is_relative_to(ROOT / ".raven"), "use a fresh directory under .raven")
    base = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip()
    with tempfile.TemporaryDirectory(dir=base, prefix="run.") as scratch:
        os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS="1")
        print(json.dumps(check_traces(out)))
