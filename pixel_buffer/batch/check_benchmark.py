"""Benchmark runner, statistical analysis, and fail-closed adoption gate (design.md §7)."""
import json
import os
import re
import sys

from check_traces import ROOT, BATCH, require, run
from check_native import DIAGNOSTIC, VALIDATION_LINE

PATHS = ("Direct", "Copy")
LAYER_COUNTS = (1, 2, 4, 8)
ROUNDS = 6
PAIRS_PER_ROUND = 60
MEMORY_STAGES = ("init", "round_0", "round_1", "round_2", "round_3", "round_4", "round_5", "post_destroy")
MIN_ENCODE_IMPROVEMENT = {2: 0.05, 4: 0.15, 8: 0.25}
MIB = 1024 * 1024

# Odin dev-2026-12 core:testing leaves sync unused with ODIN_TEST_TRACK_MEMORY=false.
# Vet every local package in bench-speed, and the full closure in bench-counts.
LOCAL_PACKAGES = "gekko_pixel_buffer,gekko_pixel_buffer_decisions,gekko_gpu,gekko_metal,gputest,gputest_lifecycle"


def percentile(values, p):
    require(len(values) > 0, "empty sample set")
    s = sorted(values)
    if len(s) == 1:
        return float(s[0])
    pos = (len(s) - 1) * p
    lo = int(pos)
    hi = min(lo + 1, len(s) - 1)
    frac = pos - lo
    return s[lo] + (s[hi] - s[lo]) * frac


HARDWARE_RE = re.compile(
    r"^BATCH_HARDWARE device=(.+?) unified=(true|false) os=(\S+) arch=(\S+) odin=(\S+) "
    r"os_version=(\S+) sdk=(\S+) flags=(\S+) validation=(\S+) counters=(true|false) "
    r"pitch=(\d+) warmup=(\d+) rounds=(\d+) pairs_per_round=(\d+)$"
)


def _parse_hardware(line):
    m = HARDWARE_RE.fullmatch(line)
    require(m is not None, f"malformed BATCH_HARDWARE line: {line!r}")
    keys = ("device", "unified", "os", "arch", "odin", "os_version", "sdk",
            "flags", "validation", "counters", "pitch", "warmup", "rounds", "pairs_per_round")
    hw = dict(zip(keys, m.groups()))
    for field in ("device", "os", "arch", "odin", "os_version", "sdk", "flags", "validation"):
        require(bool(hw[field].strip()) and hw[field] != "unknown",
                f"missing or unknown hardware field {field!r} in {line!r}")
    return hw


PARITY_KEYS = frozenset(("path", "layers", "bytes", "mismatches"))
AUDIT_KEYS = frozenset((
    "path", "layers", "round", "arm", "frames", "encoders", "pipeline_binds",
    "draw_requests", "draws", "commands", "submits_observed", "gpu_commits",
    "upload_calls", "upload_bytes", "heap", "temp", "resizes",
))
BALANCE_KEYS = frozenset(("path", "layers", "balanced", "outstanding", "bad_frees"))
MEMORY_KEYS = frozenset((
    "path", "layers", "stage", "device_valid", "device_allocated",
    "resident_valid", "resident", "resident_max_valid", "resident_max",
))
SAMPLE_KEYS = frozenset(("path", "layers", "round", "arm", "encode_ns", "commit_wait_ns", "total_ns", "gpu_ns", "gpu_valid"))


def _tagged_lines(lines, tag):
    prefix = tag + " "
    return [line for line in lines if line == tag or line.startswith(prefix)]


def _parse_kv(line, expected_keys=None):
    out = {}
    for tok in line.split()[1:]:
        k, sep, v = tok.partition("=")
        require(sep == "=" and bool(k) and bool(v), f"malformed kv token {tok!r} in {line!r}")
        require(k not in out, f"duplicate kv key {k!r} in {line!r}")
        out[k] = v
    if expected_keys is not None:
        require(set(out.keys()) == expected_keys, f"unexpected kv keys {sorted(out.keys())} in {line!r}")
    return out


def parse_counts_output(text):
    require(len(re.findall(r"Finished 1 test\b.*The test was successful", text)) == 1,
            "bench-counts: missing single passing test summary")
    require(not re.search(r"leaked|bad free|incorrect free|FAILED", text, re.I),
            "bench-counts: leak, bad free, or failure reported")
    val_lines = [line for line in text.splitlines() if line.startswith("VALIDATION")]
    require(val_lines == [VALIDATION_LINE] and not DIAGNOSTIC.search(text),
            f"bench-counts: missing or failed Metal validation: {val_lines}")

    lines = text.splitlines()
    hw_lines = _tagged_lines(lines, "BATCH_HARDWARE")
    require(len(hw_lines) == 1, f"bench-counts: expected 1 BATCH_HARDWARE line, got {len(hw_lines)}")
    hw = _parse_hardware(hw_lines[0])
    require(hw["counters"] == "true" and hw["validation"] == "metal_validation_on"
            and hw["flags"] == "speed_counters_true"
            and int(hw["pitch"]) >= 1280 * 4 and int(hw["pitch"]) % 4 == 0
            and hw["warmup"] == "12" and hw["rounds"] == str(ROUNDS)
            and hw["pairs_per_round"] == str(PAIRS_PER_ROUND),
            f"bench-counts: invalid hardware header {hw}")

    parity = {}
    for line in _tagged_lines(lines, "BATCH_PARITY"):
        kv = _parse_kv(line, PARITY_KEYS)
        key = (kv["path"], int(kv["layers"]))
        require(key not in parity, f"bench-counts: duplicate parity {key}")
        require(int(kv["bytes"]) == 1920 * 1080 * 4 and int(kv["mismatches"]) == 0,
                f"bench-counts: parity failed {kv}")
        parity[key] = kv
    expected_keys = {(p, n) for p in PATHS for n in LAYER_COUNTS}
    require(set(parity.keys()) == expected_keys, "bench-counts: missing parity configs")

    audits = {}
    for line in _tagged_lines(lines, "BATCH_AUDIT"):
        kv = _parse_kv(line, AUDIT_KEYS)
        key = (kv["path"], int(kv["layers"]), int(kv["round"]), kv["arm"])
        require(key not in audits, f"bench-counts: duplicate audit {key}")
        audits[key] = {k: int(v) for k, v in kv.items() if k not in ("path", "arm")}
    require(len(audits) == len(PATHS) * len(LAYER_COUNTS) * ROUNDS * 2,
            f"bench-counts: unexpected audit row count {len(audits)}")

    for path in PATHS:
        for n in LAYER_COUNTS:
            for r in range(ROUNDS):
                seq = audits.get((path, n, r, "seq"))
                bat = audits.get((path, n, r, "batch"))
                require(seq is not None and bat is not None, f"bench-counts: missing audit ({path}, {n}, r={r})")
                f = PAIRS_PER_ROUND
                fn = f * n
                copies = fn if path == "Copy" else 0
                cbytes = copies * 1280 * 720 * 4

                require(seq["frames"] == f and seq["encoders"] == fn and seq["pipeline_binds"] == fn
                        and seq["draw_requests"] == fn and seq["draws"] == fn and seq["commands"] == fn
                        and seq["submits_observed"] == fn and seq["gpu_commits"] == f
                        and seq["upload_calls"] == copies and seq["upload_bytes"] == cbytes
                        and seq["heap"] == 0 and seq["temp"] == 0 and seq["resizes"] == 0,
                        f"bench-counts: invalid seq audit ({path}, {n}, r={r}): {seq}")

                require(bat["frames"] == f and bat["encoders"] == f and bat["pipeline_binds"] == f
                        and bat["draw_requests"] == fn and bat["draws"] == fn and bat["commands"] == fn
                        and bat["submits_observed"] == fn and bat["gpu_commits"] == f
                        and bat["upload_calls"] == copies and bat["upload_bytes"] == cbytes
                        and bat["heap"] == 0 and bat["temp"] == 0 and bat["resizes"] == 0,
                        f"bench-counts: invalid batch audit ({path}, {n}, r={r}): {bat}")

                # Verify exact deltas
                require(bat["encoders"] - seq["encoders"] == -f * (n - 1), "delta encoders mismatch")
                require(bat["pipeline_binds"] - seq["pipeline_binds"] == -f * (n - 1), "delta pipeline_binds mismatch")
                require(bat["draw_requests"] - seq["draw_requests"] == 0, "delta draw_requests mismatch")
                require(bat["draws"] - seq["draws"] == 0, "delta draws mismatch")
                require(bat["commands"] - seq["commands"] == 0, "delta commands mismatch")
                require(bat["submits_observed"] - seq["submits_observed"] == 0, "delta submits_observed mismatch")
                require(bat["gpu_commits"] - seq["gpu_commits"] == 0, "delta gpu_commits mismatch")
                require(bat["upload_calls"] - seq["upload_calls"] == 0, "delta upload_calls mismatch")
                require(bat["upload_bytes"] - seq["upload_bytes"] == 0, "delta upload_bytes mismatch")

    alloc_lines = _tagged_lines(lines, "ALLOC")
    require(alloc_lines == ["ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0"] * 8,
            f"bench-counts: unexpected ALLOC lines: {alloc_lines}")

    balances = {}
    for line in _tagged_lines(lines, "BATCH_BALANCE"):
        kv = _parse_kv(line, BALANCE_KEYS)
        key = (kv["path"], int(kv["layers"]))
        require(key not in balances, f"bench-counts: duplicate balance {key}")
        require(kv["balanced"] == "true" and kv["outstanding"] == "0" and kv["bad_frees"] == "0",
                f"bench-counts: unbalanced counters {kv}")
        balances[key] = kv
    require(set(balances.keys()) == expected_keys, "bench-counts: missing BATCH_BALANCE configs")
    return hw


def parse_speed_output(text):
    require(len(re.findall(r"Finished 1 test\b.*The test was successful", text)) == 1,
            "bench-speed: missing single passing test summary")
    require(not re.search(r"leaked|bad free|incorrect free|FAILED|Metal API Validation Enabled", text, re.I)
            and not DIAGNOSTIC.search(text),
            "bench-speed: unexpected diagnostic or validation enabled in speed run")

    lines = text.splitlines()
    require(not any(line.startswith(("VALIDATION", "BATCH_AUDIT", "BATCH_BALANCE", "ALLOC")) for line in lines),
            "bench-speed: unexpected accounting or validation lines in uninstrumented speed run")
    hw_lines = _tagged_lines(lines, "BATCH_HARDWARE")
    require(len(hw_lines) == 1, f"bench-speed: expected 1 BATCH_HARDWARE line, got {len(hw_lines)}")
    hw = _parse_hardware(hw_lines[0])
    require(hw["counters"] == "false" and hw["validation"] == "metal_validation_off"
            and int(hw["pitch"]) >= 1280 * 4 and int(hw["pitch"]) % 4 == 0
            and hw["warmup"] == "12" and hw["rounds"] == str(ROUNDS)
            and hw["pairs_per_round"] == str(PAIRS_PER_ROUND),
            f"bench-speed: invalid hardware header {hw}")

    expected_keys = {(p, n) for p in PATHS for n in LAYER_COUNTS}
    parity = {}
    for line in _tagged_lines(lines, "BATCH_PARITY"):
        kv = _parse_kv(line, PARITY_KEYS)
        key = (kv["path"], int(kv["layers"]))
        require(key not in parity, f"bench-speed: duplicate parity {key}")
        require(int(kv["bytes"]) == 1920 * 1080 * 4 and int(kv["mismatches"]) == 0,
                f"bench-speed: parity failed {kv}")
        parity[key] = kv
    require(set(parity.keys()) == expected_keys, "bench-speed: missing parity configs")

    memory = {}
    for line in _tagged_lines(lines, "MEMORY"):
        kv = _parse_kv(line, MEMORY_KEYS)
        key = (kv["path"], int(kv["layers"]))
        stage = kv["stage"]
        require(stage in MEMORY_STAGES, f"bench-speed: unknown memory stage {stage}")
        cfg = memory.setdefault(key, {})
        require(stage not in cfg, f"bench-speed: duplicate memory stage {key} {stage}")
        require(kv["device_valid"] == "true" and kv["resident_valid"] == "true" and kv["resident_max_valid"] == "true",
                f"bench-speed: invalid memory sample {kv}")
        dev_alloc = int(kv["device_allocated"])
        res = int(kv["resident"])
        res_max = int(kv["resident_max"])
        require(dev_alloc >= 0 and res >= 0 and res_max >= res,
                f"bench-speed: invalid memory counters {kv}")
        cfg[stage] = {
            "device_allocated": dev_alloc,
            "resident": res,
            "resident_max": res_max,
        }
    require(set(memory.keys()) == expected_keys,
            f"bench-speed: unexpected memory config keys {sorted(memory.keys())}")
    for key in expected_keys:
        require(set(memory[key].keys()) == set(MEMORY_STAGES),
                f"bench-speed: incomplete memory stages for {key}")

    samples = {}
    for line in _tagged_lines(lines, "BATCH_SAMPLES"):
        kv = _parse_kv(line, SAMPLE_KEYS)
        key = (kv["path"], int(kv["layers"]), int(kv["round"]), kv["arm"])
        require(key not in samples, f"bench-speed: duplicate sample row {key}")
        enc = [int(x) for x in kv["encode_ns"].split(",")]
        cw = [int(x) for x in kv["commit_wait_ns"].split(",")]
        tot = [int(x) for x in kv["total_ns"].split(",")]
        gpu = [int(x) for x in kv["gpu_ns"].split(",")]
        gv = [int(x) for x in kv["gpu_valid"].split(",")]
        require(len(enc) == PAIRS_PER_ROUND and len(cw) == PAIRS_PER_ROUND
                and len(tot) == PAIRS_PER_ROUND and len(gpu) == PAIRS_PER_ROUND
                and len(gv) == PAIRS_PER_ROUND,
                f"bench-speed: wrong sample count for {key}")
        require(min(enc) > 0 and min(cw) > 0 and min(tot) > 0,
                f"bench-speed: non-positive timing in {key}")
        require(all(t >= e + c for e, c, t in zip(enc, cw, tot)),
                f"bench-speed: total_ns < encode_ns + commit_wait_ns in {key}")
        require(all(v in (0, 1) for v in gv) and all((g >= 0 if v == 1 else g == 0) for g, v in zip(gpu, gv)),
                f"bench-speed: invalid gpu timing fields in {key}")
        samples[key] = {
            "encode_ns": enc,
            "commit_wait_ns": cw,
            "total_ns": tot,
            "gpu_ns": gpu,
            "gpu_valid": gv,
        }
    require(len(samples) == len(PATHS) * len(LAYER_COUNTS) * ROUNDS * 2,
            f"bench-speed: unexpected sample row count {len(samples)}")
    for path in PATHS:
        for n in LAYER_COUNTS:
            for r in range(ROUNDS):
                for arm in ("seq", "batch"):
                    require((path, n, r, arm) in samples, f"bench-speed: missing samples {(path, n, r, arm)}")

    return hw, memory, samples


def summarize_interval(seq_rounds, bat_rounds):
    require(len(seq_rounds) == len(bat_rounds) and len(seq_rounds) > 0,
            "mismatched or empty paired round counts")
    for sr, br in zip(seq_rounds, bat_rounds):
        require(len(sr) == len(br) and len(sr) > 0, "mismatched or empty paired sample lengths")
    seq_all = [v for r in seq_rounds for v in r]
    bat_all = [v for r in bat_rounds for v in r]
    paired_deltas = [b - s for s, b in zip(seq_all, bat_all)]

    seq_med = percentile(seq_all, 0.50)
    seq_p25 = percentile(seq_all, 0.25)
    seq_p75 = percentile(seq_all, 0.75)
    seq_p95 = percentile(seq_all, 0.95)
    seq_iqr = seq_p75 - seq_p25

    bat_med = percentile(bat_all, 0.50)
    bat_p25 = percentile(bat_all, 0.25)
    bat_p75 = percentile(bat_all, 0.75)
    bat_p95 = percentile(bat_all, 0.95)
    bat_iqr = bat_p75 - bat_p25

    require(seq_med > 0 and bat_med > 0, "non-positive interval median")

    paired_med = percentile(paired_deltas, 0.50)
    paired_p95 = percentile(paired_deltas, 0.95)
    rev_paired_p95 = percentile([-d for d in paired_deltas], 0.95)
    rel_change = (bat_med - seq_med) / seq_med
    paired_rel = paired_med / seq_med

    round_seq_meds = [percentile(r, 0.50) for r in seq_rounds]
    round_bat_meds = [percentile(r, 0.50) for r in bat_rounds]
    rounds_improved = sum(1 for sm, bm in zip(round_seq_meds, round_bat_meds) if bm < sm)
    round_seq_p95s = [percentile(r, 0.95) for r in seq_rounds]
    round_bat_p95s = [percentile(r, 0.95) for r in bat_rounds]
    round_p95_deltas = [bp - sp for sp, bp in zip(round_seq_p95s, round_bat_p95s)]
    paired_round_p95_med = percentile(round_p95_deltas, 0.50)
    round_seq_p95_med = percentile(round_seq_p95s, 0.50)
    round_bat_p95_med = percentile(round_bat_p95s, 0.50)
    rounds_p95_regressed = sum(1 for sp, bp in zip(round_seq_p95s, round_bat_p95s) if bp > sp * 1.15)
    rounds_p95_worse = sum(1 for sp, bp in zip(round_seq_p95s, round_bat_p95s) if bp > sp)

    return {
        "seq_med": seq_med,
        "seq_p95": seq_p95,
        "seq_iqr": seq_iqr,
        "seq_var": seq_iqr / seq_med,
        "seq_tail_ratio": seq_p95 / seq_med,
        "bat_med": bat_med,
        "bat_p95": bat_p95,
        "bat_iqr": bat_iqr,
        "bat_var": bat_iqr / bat_med,
        "bat_tail_ratio": bat_p95 / bat_med,
        "paired_med": paired_med,
        "paired_p95": paired_p95,
        "rev_paired_p95": rev_paired_p95,
        "paired_round_p95_med": paired_round_p95_med,
        "round_seq_p95_med": round_seq_p95_med,
        "round_bat_p95_med": round_bat_p95_med,
        "rounds_p95_regressed": rounds_p95_regressed,
        "rounds_p95_worse": rounds_p95_worse,
        "rel_change": rel_change,
        "paired_rel": paired_rel,
        "round_seq_meds": round_seq_meds,
        "round_bat_meds": round_bat_meds,
        "round_seq_p95s": round_seq_p95s,
        "round_bat_p95s": round_bat_p95s,
        "rounds_improved": rounds_improved,
    }


def _is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def validate_hardware_pair(hw_speed, hw_counts):
    require(isinstance(hw_speed, dict) and isinstance(hw_counts, dict),
            "bench-speed/counts: hardware context must be dicts")
    require(hw_speed.get("flags") == "speed_counters_false",
            f"bench-speed: unexpected flags {hw_speed.get('flags')!r}")
    require(hw_counts.get("flags") == "speed_counters_true",
            f"bench-counts: unexpected flags {hw_counts.get('flags')!r}")
    for field in ("device", "unified", "os", "arch", "odin", "os_version", "sdk", "pitch"):
        require(field in hw_speed and field in hw_counts and hw_speed[field] == hw_counts[field],
                f"hardware field {field!r} changed between speed and counts runs: {hw_speed} vs {hw_counts}")


def evaluate_adoption(memory, samples):
    """Evaluate all fail-closed adoption criteria from design.md §7.3.
    Returns (verdict, report_dict) where verdict in {'ADOPT', 'INCONCLUSIVE', 'REGRESSION'}."""
    regressions = []
    noise_issues = []
    round_issues = []
    summary = {}

    require(isinstance(memory, dict) and isinstance(samples, dict),
            "bench-speed: memory and samples must be dicts")
    expected_cfgs = {(p, n) for p in PATHS for n in LAYER_COUNTS}
    require(set(memory.keys()) == expected_cfgs,
            f"bench-speed: unexpected memory config keys {sorted(memory.keys())}")
    for cfg in expected_cfgs:
        require(isinstance(memory[cfg], dict) and set(memory[cfg].keys()) == set(MEMORY_STAGES),
                f"bench-speed: incomplete memory stages for {cfg}")
        for stage in MEMORY_STAGES:
            ms = memory[cfg][stage]
            require(isinstance(ms, dict)
                    and {"device_allocated", "resident", "resident_max"} <= set(ms.keys()),
                    f"bench-speed: malformed memory stage {cfg} {stage}")
            dev_alloc = ms["device_allocated"]
            res = ms["resident"]
            res_max = ms["resident_max"]
            require(isinstance(dev_alloc, int) and not isinstance(dev_alloc, bool)
                    and isinstance(res, int) and not isinstance(res, bool)
                    and isinstance(res_max, int) and not isinstance(res_max, bool)
                    and dev_alloc >= 0 and res >= 0 and res_max >= res,
                    f"bench-speed: invalid memory counters in {cfg} {stage}")
    expected_sample_keys = {
        (p, n, r, arm) for p in PATHS for n in LAYER_COUNTS for r in range(ROUNDS) for arm in ("seq", "batch")
    }
    require(set(samples.keys()) == expected_sample_keys,
            f"bench-speed: unexpected sample keys (got {len(samples)} want {len(expected_sample_keys)})")
    for path in PATHS:
        for n in LAYER_COUNTS:
            cfg_key = f"{path}_{n}"
            cfg_report = {}

            for interval in ("encode_ns", "commit_wait_ns", "total_ns"):
                seq_r = []
                bat_r = []
                for r in range(ROUNDS):
                    for arm, dest in (("seq", seq_r), ("batch", bat_r)):
                        row = samples[(path, n, r, arm)]
                        vals = row.get(interval) if isinstance(row, dict) else None
                        require(isinstance(vals, list) and len(vals) == PAIRS_PER_ROUND
                                and all(_is_strict_int(v) and v > 0 for v in vals),
                                f"bench-speed: missing or invalid {interval} list in {(path, n, r, arm)}")
                        dest.append(vals)
                st = summarize_interval(seq_r, bat_r)
                cfg_report[interval] = st

                # Classify noise for every interval. Still collect all breaches
                # below so a noisy run never hides a failing tail constraint.
                for field, limit, label in (("var", 0.50, "IQR/med"), ("tail_ratio", 3.0, "p95/med")):
                    seq, bat = st["seq_" + field], st["bat_" + field]
                    if max(seq, bat) > limit:
                        noise_issues.append(f"{cfg_key} {interval} {label} noisy (seq={seq:.3f} bat={bat:.3f})")

                if interval == "encode_ns":
                    if n in MIN_ENCODE_IMPROVEMENT:
                        req_imp = MIN_ENCODE_IMPROVEMENT[n]
                        if st["rounds_improved"] < 5:
                            round_issues.append(f"{cfg_key} encode_ns rounds_improved={st['rounds_improved']}/6 < 5")
                        if -st["rel_change"] < req_imp:
                            regressions.append(f"{cfg_key} encode_ns pooled improvement {-st['rel_change']*100:.1f}% < {req_imp*100:.0f}%")
                        if -st["paired_rel"] < req_imp:
                            regressions.append(f"{cfg_key} encode_ns paired improvement {-st['paired_rel']*100:.1f}% < {req_imp*100:.0f}%")
                        if st["bat_p95"] > st["seq_p95"] * 1.10:
                            regressions.append(f"{cfg_key} encode_ns pooled p95 regressed ({st['bat_p95']:.0f} > {st['seq_p95']*1.10:.0f})")
                        if st["paired_p95"] > 0.10 * st["seq_p95"]:
                            regressions.append(f"{cfg_key} encode_ns paired p95 regressed ({st['paired_p95']:.0f} > {0.10*st['seq_p95']:.0f})")
                    else:
                        # Single-layer N=1 non-regression gate
                        med_lim = max(0.05 * st["seq_med"], 2000.0)
                        if (st["bat_med"] - st["seq_med"]) > med_lim:
                            regressions.append(f"{cfg_key} encode_ns N=1 pooled median regressed (+{st['bat_med']-st['seq_med']:.0f}ns > +{med_lim:.0f}ns)")
                        if st["paired_med"] > med_lim:
                            regressions.append(f"{cfg_key} encode_ns N=1 paired median regressed (+{st['paired_med']:.0f}ns > +{med_lim:.0f}ns)")
                        p95_lim = max(st["seq_p95"] * 1.15, st["seq_p95"] + 10000.0)
                        if st["bat_p95"] > p95_lim:
                            regressions.append(f"{cfg_key} encode_ns N=1 pooled p95 regressed ({st['bat_p95']:.0f} > {p95_lim:.0f})")
                        pp95_lim = max(0.15 * st["seq_p95"], 10000.0)
                        if st["paired_p95"] > pp95_lim:
                            regressions.append(f"{cfg_key} encode_ns N=1 paired p95 regressed ({st['paired_p95']:.0f} > {pp95_lim:.0f})")

                elif interval == "commit_wait_ns":
                    if st["rel_change"] > 0.05:
                        regressions.append(f"{cfg_key} commit_wait_ns pooled median regressed ({st['rel_change']*100:+.1f}% > +5%)")
                    if st["paired_rel"] > 0.05:
                        regressions.append(f"{cfg_key} commit_wait_ns paired median regressed ({st['paired_rel']*100:+.1f}% > +5%)")
                    if st["bat_p95"] > st["seq_p95"] * 1.15:
                        regressions.append(f"{cfg_key} commit_wait_ns pooled p95 regressed ({st['bat_p95']:.0f} > {st['seq_p95']*1.15:.0f})")
                    if st["paired_p95"] > 0.15 * st["seq_p95"]:
                        regressions.append(f"{cfg_key} commit_wait_ns paired p95 regressed ({st['paired_p95']:.0f} > {0.15*st['seq_p95']:.0f})")

                elif interval == "total_ns":
                    if st["rel_change"] > 0.05:
                        regressions.append(f"{cfg_key} total_ns pooled median regressed ({st['rel_change']*100:+.1f}% > +5%)")
                    if st["paired_rel"] > 0.05:
                        regressions.append(f"{cfg_key} total_ns paired median regressed ({st['paired_rel']*100:+.1f}% > +5%)")
                    if st["bat_p95"] > st["seq_p95"] * 1.15:
                        regressions.append(f"{cfg_key} total_ns pooled p95 regressed ({st['bat_p95']:.0f} > {st['seq_p95']*1.15:.0f})")
                    if st["paired_p95"] > 0.15 * st["seq_p95"]:
                        regressions.append(f"{cfg_key} total_ns paired p95 regressed ({st['paired_p95']:.0f} > {0.15*st['seq_p95']:.0f})")

            # Supplementary Metal GPU interval (never conflated with CPU commit_wait_ns)
            gpu_seq = []
            gpu_bat = []
            for r in range(ROUNDS):
                for arm, dest in (("seq", gpu_seq), ("batch", gpu_bat)):
                    row = samples[(path, n, r, arm)]
                    gs = row.get("gpu_ns")
                    gv = row.get("gpu_valid")
                    require(isinstance(gs, list) and isinstance(gv, list)
                            and len(gs) == PAIRS_PER_ROUND and len(gv) == PAIRS_PER_ROUND
                            and all(_is_strict_int(v) and v in (0, 1) for v in gv)
                            and all(_is_strict_int(g) and (g >= 0 if v == 1 else g == 0) for g, v in zip(gs, gv)),
                            f"bench-speed: invalid gpu timing fields in {(path, n, r, arm)}")
                    dest.extend(g for g, v in zip(gs, gv) if v == 1)
            gpu_seq_med = percentile(gpu_seq, 0.50) if gpu_seq else 0.0
            gpu_bat_med = percentile(gpu_bat, 0.50) if gpu_bat else 0.0
            cfg_report["gpu_ns_diagnostic"] = {
                "seq_samples": len(gpu_seq),
                "seq_med": gpu_seq_med,
                "bat_samples": len(gpu_bat),
                "bat_med": gpu_bat_med,
            }
            if len(gpu_seq) >= 300 and len(gpu_bat) >= 300 and gpu_seq_med > 0:
                if gpu_bat_med > gpu_seq_med * 1.05:
                    regressions.append(f"{cfg_key} gpu_ns median regressed ({gpu_bat_med:.0f} > {gpu_seq_med*1.05:.0f})")

            # Signed memory-after-drain deltas (design-review note #2)
            m = memory[(path, n)]
            round_growth = int(m["round_5"]["device_allocated"]) - int(m["round_0"]["device_allocated"])
            destroy_delta = int(m["post_destroy"]["device_allocated"]) - int(m["init"]["device_allocated"])
            cfg_report["memory"] = {
                "init_device_allocated": m["init"]["device_allocated"],
                "round_0_device_allocated": m["round_0"]["device_allocated"],
                "round_5_device_allocated": m["round_5"]["device_allocated"],
                "post_destroy_device_allocated": m["post_destroy"]["device_allocated"],
                "round_growth_bytes": round_growth,
                "destroy_delta_bytes": destroy_delta,
                "post_destroy_resident": m["post_destroy"]["resident"],
                "post_destroy_resident_max": m["post_destroy"]["resident_max"],
            }
            if round_growth > 4 * MIB:
                regressions.append(f"{cfg_key} device memory grew across rounds by {round_growth} bytes > 4 MiB")
            if destroy_delta > 8 * MIB:
                regressions.append(f"{cfg_key} post-destroy device memory delta {destroy_delta} bytes > 8 MiB")

            summary[cfg_key] = cfg_report

    if not regressions and not noise_issues and not round_issues:
        verdict = "ADOPT"
    elif noise_issues or (round_issues and not regressions):
        verdict = "INCONCLUSIVE"
    else:
        verdict = "REGRESSION"

    return verdict, {
        "verdict": verdict,
        "regressions": regressions,
        "noise_issues": noise_issues,
        "round_issues": round_issues,
        "configs": summary,
    }


def check_benchmark(evidence):
    work = evidence / "benchmark"
    work.mkdir()
    with (evidence / "benchmark.log").open("x") as log:
        os_version = run(log, ["sw_vers", "-productVersion"]).strip()
        sdk = run(log, ["xcrun", "--sdk", "macosx", "--show-sdk-version"]).strip()
        host_model = run(log, ["sysctl", "-n", "hw.model"]).strip()

        # 1. Separate uninstrumented speed run (authoritative timing & memory)
        print(f"HOST_LOAD phase=before_speed loadavg={os.getloadavg()}", file=log, flush=True)
        speed_cmd = [
            "env", "MTL_DEBUG_LAYER=0", "mise", "exec", "--", "odin", "test", "pixel_buffer",
            "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors", "-o:speed",
            "-define:PIXEL_BUFFER_BATCH_BENCH=true",
            "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_batch",
            "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FANCY=false",
            "-define:PIXEL_BUFFER_COUNTERS=false",
            "-define:ODIN_TEST_TRACK_MEMORY=false",
            f"-define:PIXEL_BUFFER_HOST_MODEL={host_model}",
            f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{os_version}",
            f"-define:PIXEL_BUFFER_SDK=SDK_{sdk}",
            "-define:PIXEL_BUFFER_FLAGS=speed_counters_false",
            "-define:PIXEL_BUFFER_VALIDATION=metal_validation_off",
            f"-vet-packages:{LOCAL_PACKAGES}",
            f"-out:{work}/batch-bench-speed",
        ]
        speed_text = run(log, speed_cmd)
        print(f"HOST_LOAD phase=after_speed loadavg={os.getloadavg()}", file=log, flush=True)
        (work / "speed.txt").write_text(speed_text)

        # 2. Separate validated accounting run (MTL_DEBUG_LAYER=1, counters + memory tracking)
        counts_cmd = [
            "env", "MTL_DEBUG_LAYER=1", "mise", "exec", "--", "odin", "test", "pixel_buffer",
            "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors", "-o:speed",
            "-define:PIXEL_BUFFER_BATCH_BENCH=true",
            "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_batch",
            "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FANCY=false",
            "-define:PIXEL_BUFFER_COUNTERS=true",
            "-define:ODIN_TEST_TRACK_MEMORY=true",
            f"-define:PIXEL_BUFFER_HOST_MODEL={host_model}",
            f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{os_version}",
            f"-define:PIXEL_BUFFER_SDK=SDK_{sdk}",
            "-define:PIXEL_BUFFER_FLAGS=speed_counters_true",
            "-define:PIXEL_BUFFER_VALIDATION=metal_validation_on",
            f"-out:{work}/batch-bench-counts",
        ]
        counts_text = run(log, counts_cmd)
        (work / "counts.txt").write_text(counts_text)

        hw_speed, memory, samples = parse_speed_output(speed_text)
        hw_counts = parse_counts_output(counts_text)
        validate_hardware_pair(hw_speed, hw_counts)

        verdict, report = evaluate_adoption(memory, samples)
        (work / "summary.json").write_text(json.dumps(report, indent=2, sort_keys=True))
        print("NOTE: encode_ns, commit_wait_ns, and total_ns are CPU wall-clock intervals (never GPU device time); gpu_ns is supplementary Metal GPU timestamp data.", file=log)
        for cfg_key, cfg in report["configs"].items():
            enc = cfg["encode_ns"]
            cw = cfg["commit_wait_ns"]
            tot = cfg["total_ns"]
            mem = cfg["memory"]
            print(
                f"SUMMARY {cfg_key}: "
                f"encode seq={enc['seq_med']:.0f}ns bat={enc['bat_med']:.0f}ns ({enc['rel_change']*100:+.1f}%, paired={enc['paired_rel']*100:+.1f}%, p95 {enc['seq_p95']:.0f}->{enc['bat_p95']:.0f}, round_p95_diff={enc['paired_round_p95_med']:+.0f}ns, frame_p95_diff={enc['paired_p95']:+.0f}ns, iqr/med={enc['seq_var']:.2f}/{enc['bat_var']:.2f}, p95/med={enc['seq_tail_ratio']:.2f}/{enc['bat_tail_ratio']:.2f}, rounds={enc['rounds_improved']}/6) | "
                f"commit_wait seq={cw['seq_med']:.0f}ns bat={cw['bat_med']:.0f}ns ({cw['rel_change']*100:+.1f}%, paired={cw['paired_rel']*100:+.1f}%, p95 {cw['seq_p95']:.0f}->{cw['bat_p95']:.0f}, round_p95_diff={cw['paired_round_p95_med']:+.0f}ns, frame_p95_diff={cw['paired_p95']:+.0f}ns, iqr/med={cw['seq_var']:.2f}/{cw['bat_var']:.2f}, p95/med={cw['seq_tail_ratio']:.2f}/{cw['bat_tail_ratio']:.2f}) | "
                f"total seq={tot['seq_med']:.0f}ns bat={tot['bat_med']:.0f}ns ({tot['rel_change']*100:+.1f}%, paired={tot['paired_rel']*100:+.1f}%, p95 {tot['seq_p95']:.0f}->{tot['bat_p95']:.0f}, round_p95_diff={tot['paired_round_p95_med']:+.0f}ns, frame_p95_diff={tot['paired_p95']:+.0f}ns, iqr/med={tot['seq_var']:.2f}/{tot['bat_var']:.2f}, p95/med={tot['seq_tail_ratio']:.2f}/{tot['bat_tail_ratio']:.2f}) | "
                f"gpu_diag seq={cfg['gpu_ns_diagnostic']['seq_med']:.0f}ns bat={cfg['gpu_ns_diagnostic']['bat_med']:.0f}ns | "
                f"mem round_delta={mem['round_growth_bytes']}B destroy_delta={mem['destroy_delta_bytes']}B",
                file=log,
            )
            if verdict != "ADOPT":
                for iv_name in ("encode_ns", "commit_wait_ns", "total_ns"):
                    iv = cfg[iv_name]
                    print(
                        f"ROUNDS {cfg_key} {iv_name} "
                        f"frame_p95_fwd={iv['paired_p95']:+.0f}ns "
                        f"frame_p95_rev={iv['rev_paired_p95']:+.0f}ns "
                        f"seq_med={[round(x) for x in iv['round_seq_meds']]} "
                        f"bat_med={[round(x) for x in iv['round_bat_meds']]} "
                        f"seq_p95={[round(x) for x in iv['round_seq_p95s']]} "
                        f"bat_p95={[round(x) for x in iv['round_bat_p95s']]}",
                        file=log,
                    )
        print(f"VERDICT={verdict}", file=log, flush=True)
        if report["regressions"]:
            print("REGRESSIONS:", json.dumps(report["regressions"]), file=log)
        if report["noise_issues"]:
            print("NOISE_ISSUES:", json.dumps(report["noise_issues"]), file=log)
        if report["round_issues"]:
            print("ROUND_ISSUES:", json.dumps(report["round_issues"]), file=log)
        require(verdict == "ADOPT",
                f"benchmark gate failed with VERDICT={verdict} "
                f"regressions={report['regressions']} noise={report['noise_issues']} rounds={report['round_issues']}")
    return {"benchmark": "benchmark.log"}
