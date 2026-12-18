"""Quint model checking, strict ITF trace auditing, Odin replay, and shrink/decode negative controls."""
import hashlib
import json
import re

from check_common import OPT, RAVEN, project_tool, require, run, run_ex

SPEC = OPT / "staging.qnt"

DIRECTED = {
    "steadyReuseTest": 9,
    "multiInFlightReverseRetireTest": 17,
    "alternatingSizesEvictionTest": 11,
    "oversizeAndMultiVictimCapTest": 13,
    "discardAndReadyCancelTest": 11,
    "faultAndPostEvictRollbackTest": 11,
    "mixedDirectAndCopyTest": 9,
    "destroyReinitTest": 9,
}

RANDOM_SEEDS = (41, 73)
RANDOM_TRACES_PER_SEED = 100
RANDOM_MAX_STEPS = 60

REQUIRED_EDGES = (
    "linear_alloc",
    "tiled_alloc",
    "reuse_hit",
    "miss_evict",
    "post_evict_abort_fresh",
    "retire_park",
    "retire_exact_cap_64mib",
    "retire_multi_victim_evict",
    "retire_oversize_release",
    "retire_budget_evict",
    "abort_fresh",
    "abort_reuse_access",
    "abort_reuse_invalid",
    "direct_acquire",
    "reordered_complete",
    "bound_discard_cancel",
    "ready_cancel",
    "gpu_error",
    "destroy_drain",
    "reinit",
)

# Edges that must also appear in the 200 seeded random traces (high-probability core transitions).
RANDOM_REQUIRED_EDGES = (
    "linear_alloc",
    "tiled_alloc",
    "reuse_hit",
    "miss_evict",
    "retire_park",
    "retire_oversize_release",
    "retire_budget_evict",
    "abort_fresh",
    "abort_reuse_access",
    "abort_reuse_invalid",
    "direct_acquire",
    "reordered_complete",
    "bound_discard_cancel",
    "ready_cancel",
    "gpu_error",
    "destroy_drain",
    "reinit",
)

BIGINT_RE = re.compile(r"0|-?[1-9][0-9]*")


def audit_quint_output(output, directed=None):
    lines = [line.strip() for line in output.splitlines()]
    if directed is not None:
        tests = [line for line in lines if re.match(r"(?:ok|fail)(?:\s|$)", line)]
        summaries = [line for line in lines if re.match(r"\d+\s+(?:passing|failing)\b", line)]
        require(
            tests == [f"ok {directed} passed 1 test(s)"]
            and len(summaries) == 1
            and re.fullmatch(r"1 passing \(\d+ms\)", summaries[0]) is not None,
            f"invalid directed Quint output for {directed}",
        )
    else:
        invariants = [line for line in lines if line.startswith("Checked invariants")]
        verdicts = [line for line in lines if re.match(r"\[(?:ok|error|fail)\b", line)]
        require(
            invariants == ["Checked invariants: safe"]
            and len(verdicts) == 1
            and re.fullmatch(r"\[ok\] No violation found \(\d+ms at \d+ traces/second\)\.", verdicts[0]) is not None,
            "invalid random Quint invariant output",
        )


def _check_bigints(obj, path):
    if isinstance(obj, dict):
        if "#bigint" in obj:
            require(set(obj) == {"#bigint"}, f"malformed #bigint object in {path}")
            val = obj["#bigint"]
            require(
                isinstance(val, str) and BIGINT_RE.fullmatch(val) is not None,
                f"noncanonical #bigint {val!r} in {path}",
            )
            return
        for v in obj.values():
            _check_bigints(v, path)
    elif isinstance(obj, list):
        for item in obj:
            _check_bigints(item, path)


def inspect_itf_trace(path, expected_steps):
    """Strict JSON/ITF validator: rejects duplicate keys, NaN/Inf, noncanonical bigints, bad status, wrong steps."""
    raw = path.read_bytes()

    def unique_object(pairs):
        out = {}
        for k, v in pairs:
            require(k not in out, f"duplicate JSON key {k!r} in {path}")
            out[k] = v
        return out

    def reject_constant(val):
        raise ValueError(f"invalid JSON constant {val!r} in {path}")

    itf = json.loads(raw, object_pairs_hook=unique_object, parse_constant=reject_constant)
    require(isinstance(itf, dict), f"root JSON not an object in {path}")
    meta = itf.get("#meta")
    require(isinstance(meta, dict) and meta.get("status") == "ok", f"failed or missing #meta.status in {path}")
    states = itf.get("states")
    require(isinstance(states, list) and len(states) == expected_steps + 1,
            f"wrong trace length in {path}: got {len(states) if isinstance(states, list) else 'non-list'}, want {expected_steps + 1}")
    _check_bigints(states, path)
    require(states[0].get("act", {}).get("op") == "init", f"state 0 is not init in {path}")
    for idx, st in enumerate(states[1:], start=1):
        op = st.get("act", {}).get("op")
        require(op in ("open", "destroy", "acquire", "draw", "cancel", "poll"),
                f"unexpected op {op!r} at step {idx} in {path}")
    return hashlib.sha256(raw).hexdigest()


def parse_replay_output(output, expected_traces, expected_steps, required_edges):
    """Strictly parse replay stdout and verify trace/step counts, 0 leaks, and required edge coverage."""
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    require(len(lines) == 2, f"expected exactly 2 replay lines, got {len(lines)}: {lines}")
    want_head = f"Replayed {expected_traces} traces (pixel-buffer-staging) leaks=0 bad_frees=0"
    require(lines[0] == want_head, f"bad replay summary: {lines[0]!r} != {want_head!r}")
    require(lines[1].startswith("COVERAGE "), f"missing COVERAGE line: {lines[1]!r}")
    kv = dict(re.findall(r"(\w+)=(\d+)", lines[1]))
    parsed = {k: int(v) for k, v in kv.items()}
    require(parsed.get("traces") == expected_traces, f"traces mismatch: {parsed.get('traces')} != {expected_traces}")
    require(parsed.get("steps") == expected_steps, f"steps mismatch: {parsed.get('steps')} != {expected_steps}")
    missing = [e for e in required_edges if parsed.get(e, 0) < 1]
    require(not missing, f"zero coverage for required edges: {missing} (saw {parsed})")
    return parsed


def audit_falsified_state_mismatch(output, expected_step=5, expected_action="poll",
                                   expected_field="st.idle_bytes", expected_val="12345", actual_val="8294400"):
    """Verify falsified state replay fails at the exact step and names ONLY the single falsified field."""
    lines = output.splitlines()
    require(len(lines) >= 6, f"truncated STATE_MISMATCH output: {lines}")
    require(
        re.fullmatch(rf".+ step {expected_step} action {expected_action} kind STATE_MISMATCH", lines[0]) is not None,
        f"wrong STATE_MISMATCH header: {lines[0]!r}",
    )
    fields = [line.strip() for line in lines if line.strip().startswith("field ")]
    want_field = f"field {expected_field}: expected {expected_val} actual {actual_val}"
    require(fields == [want_field], f"unexpected field diffs: {fields!r} != {[want_field]!r}")


def replay_negative_controls(work, exe, steady_trace, log):
    """Run all 5 strict-decoder & falsification negative controls plus raven quint shrink."""
    base = json.loads(steady_trace.read_bytes())
    require(len(base["states"]) == 10, "steadyReuseTest must have 10 states")
    require(base["states"][5]["st"]["idle_bytes"]["#bigint"] == "8294400",
            "steadyReuseTest step 5 st.idle_bytes anchor drifted")

    # 1. Falsified state field + raven quint shrink
    bad_state = json.loads(steady_trace.read_bytes())
    bad_state["states"][5]["st"]["idle_bytes"]["#bigint"] = "12345"
    bad_path = work / f"{exe.name}-falsified-idle-bytes.itf.json"
    bad_path.write_text(json.dumps(bad_state))
    out1 = run(log, [exe, bad_path], expected=1)
    audit_falsified_state_mismatch(out1, 5, "poll", "st.idle_bytes", "12345", "8294400")

    shrunk_path = work / f"{exe.name}-falsified-idle-bytes.min.itf.json"
    run(log, [RAVEN, "quint", "shrink", bad_path, shrunk_path, "--runner", exe])
    shrunk_data = json.loads(shrunk_path.read_bytes())
    require(len(shrunk_data["states"]) == 6,
            f"shrink prefix length {len(shrunk_data['states'])} != expected 6")
    out1_min = run(log, [exe, shrunk_path], expected=1)
    audit_falsified_state_mismatch(out1_min, 5, "poll", "st.idle_bytes", "12345", "8294400")

    # 2. Unexpected extra field (act.extra = true)
    extra = json.loads(steady_trace.read_bytes())
    extra["states"][2]["act"]["extra"] = True
    extra_path = work / f"{exe.name}-extra-field.itf.json"
    extra_path.write_text(json.dumps(extra))
    out2 = run(log, [exe, extra_path], expected=1)
    require("kind DECODE" in out2 and "Unexpected_Field" in out2 and "extra" in out2,
            f"extra-field control rejected for wrong reason: {out2}")

    # 3. Empty trace (states: [])
    empty = json.loads(steady_trace.read_bytes())
    empty["states"] = []
    empty_path = work / f"{exe.name}-empty.itf.json"
    empty_path.write_text(json.dumps(empty))
    out3 = run(log, [exe, empty_path], expected=1)
    require("kind BAD_TRACE" in out3, f"empty-trace control rejected for wrong reason: {out3}")

    # 4. Init-only trace (states: [states[0]], zero transitions)
    init_only = json.loads(steady_trace.read_bytes())
    init_only["states"] = [init_only["states"][0]]
    init_only_path = work / f"{exe.name}-init-only.itf.json"
    init_only_path.write_text(json.dumps(init_only))
    out4 = run(log, [exe, init_only_path], expected=1)
    require("zero transitions" in out4, f"init-only control rejected for wrong reason: {out4}")

    # 5. Out-of-range unsigned integers (-1 and 2^64)
    for label, bad_val in (("neg1", "-1"), ("u64-overflow", str(1 << 64))):
        oor = json.loads(steady_trace.read_bytes())
        oor["states"][5]["st"]["idle_bytes"]["#bigint"] = bad_val
        oor_path = work / f"{exe.name}-oor-{label}.itf.json"
        oor_path.write_text(json.dumps(oor))
        out5 = run(log, [exe, oor_path], expected=1)
        require("kind DECODE" in out5 and "idle_bytes" in out5 and "Overflow" in out5 and bad_val in out5,
                f"out-of-range control {label} rejected for wrong reason: {out5}")


def generate_traces(work, log):
    """Typecheck staging.qnt and generate 8 directed + 200 seeded random ITF traces."""
    spec_text = SPEC.read_text()
    found_runs = re.findall(r"^\s*run\s+(\w+)\s*=", spec_text, re.M)
    require(sorted(found_runs) == sorted(DIRECTED),
            f"directed test inventory drift: found {sorted(found_runs)} != expected {sorted(DIRECTED)}")

    run(log, [RAVEN, "quint", "check", SPEC])
    quint = project_tool("quint")

    directed_files = {}
    dir_work = work / "directed"
    dir_work.mkdir()
    for name, steps in DIRECTED.items():
        # Quint 0.35.0 Rust backend splits --out-itf at dots: always run with cwd=dir_work and relative template.
        out = run(
            log,
            [
                quint, "test", SPEC, "--backend", "rust", "--seed", 41,
                "--match", f"^{name}$", "--max-samples", 1,
                "--out-itf", f"{name}.{{}}.itf.json",
            ],
            cwd=dir_work,
            timeout=900,
        )
        audit_quint_output(out, directed=name)
        paths = sorted(dir_work.glob(f"{name}*.itf.json"))
        require(len(paths) == 1, f"{name}: expected 1 trace, got {len(paths)}")
        digest = inspect_itf_trace(paths[0], steps)
        print(f"DIRECTED {name} steps={steps} sha256={digest} path={paths[0]}", file=log, flush=True)
        directed_files[paths[0]] = steps

    random_files = {}
    for seed in RANDOM_SEEDS:
        sdir = work / f"seed-{seed}"
        sdir.mkdir()
        out = run(
            log,
            [
                quint, "run", SPEC, "--backend", "rust",
                "--init", "init", "--step", "step", "--invariant", "safe",
                "--seed", seed, "--max-samples", RANDOM_TRACES_PER_SEED,
                "--n-traces", RANDOM_TRACES_PER_SEED, "--max-steps", RANDOM_MAX_STEPS,
                "--out-itf", "random.{}.itf.json",
            ],
            cwd=sdir,
            timeout=1800,
        )
        audit_quint_output(out, directed=None)
        paths = sorted(sdir.glob("*.itf.json"))
        require(len(paths) == RANDOM_TRACES_PER_SEED, f"seed {seed}: got {len(paths)} traces, want {RANDOM_TRACES_PER_SEED}")
        digests = []
        for p in paths:
            digests.append(inspect_itf_trace(p, RANDOM_MAX_STEPS))
            random_files[p] = RANDOM_MAX_STEPS
        print(f"RANDOM seed={seed} traces={len(paths)} steps_each={RANDOM_MAX_STEPS} first_sha={digests[0]}",
              file=log, flush=True)

    return directed_files, random_files


def run_replay(work, directed_files, random_files, log):
    """Build optimization/replay in debug & speed, replay all directed and random traces, and run controls."""
    dir_list = sorted(directed_files)
    dir_steps = sum(directed_files.values())
    rand_list = sorted(random_files)
    rand_steps = sum(random_files.values())
    steady = next(p for p in dir_list if p.name.startswith("steadyReuseTest"))

    outputs = {"directed": {}, "random": {}}
    for mode in ("debug", "speed"):
        exe = work / f"replay-{mode}"
        run(
            log,
            [
                "mise", "exec", "--", "odin", "build", OPT / "replay",
                "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
                "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}",
            ],
        )
        dir_out = run(log, [exe, *dir_list], timeout=1800)
        parse_replay_output(dir_out, len(dir_list), dir_steps, REQUIRED_EDGES)
        outputs["directed"][mode] = dir_out

        rand_out = run(log, [exe, *rand_list], timeout=1800)
        parse_replay_output(rand_out, len(rand_list), rand_steps, RANDOM_REQUIRED_EDGES)
        outputs["random"][mode] = rand_out

        replay_negative_controls(work, exe, steady, log)

    require(outputs["directed"]["debug"] == outputs["directed"]["speed"],
            "directed replay differs between debug and speed builds")
    require(outputs["random"]["debug"] == outputs["random"]["speed"],
            "random replay differs between debug and speed builds")


def check_traces(evidence):
    work = evidence / "traces"
    work.mkdir()
    with (work / "quint.log").open("x") as log:
        directed_files, random_files = generate_traces(work, log)
    with (work / "replay.log").open("x") as log:
        run_replay(work, directed_files, random_files, log)
    return {"quint": "traces/quint.log", "replay": "traces/replay.log"}
