"""Controlled paired timing + accounting benchmark verifier for Copy staging optimization."""
import json
import re

from check_common import LOCAL_VET_PACKAGES, host_define, require, run

COPY_IDLE_MAX_BYTES = 64 * 1024 * 1024

GROUPS = (
    ("direct_1080p", (1920, 1080), None, 1, 2, (
        "direct_baseline_1080p",
        "direct_candidate_1080p",
    )),
    ("forced_copy_1080p", (1920, 1080), None, 1, 2, (
        "forced_copy_baseline_1080p",
        "forced_copy_tiled_reuse_1080p",
        "forced_copy_candidate_1080p",
    )),
    ("nonsurface_tight_1080p", (1920, 1080), 7680, 1, 2, (
        "nonsurface_tight_baseline_1080p",
        "nonsurface_tight_candidate_1080p",
    )),
    ("nonsurface_padded_1080p", (1920, 1080), 7744, 1, 2, (
        "nonsurface_padded_baseline_1080p",
        "nonsurface_padded_candidate_1080p",
    )),
    ("nonsurface_tight_1024", (1024, 1024), 4096, 1, 2, (
        "nonsurface_tight_baseline_1024",
        "nonsurface_tight_candidate_1024",
    )),
    ("depth3_1080p", (1920, 1080), 7680, 3, 4, (
        "depth3_baseline_1080p",
        "depth3_candidate_1080p",
    )),
    ("load_1080p", (1920, 1080), 7680, 1, 2, (
        "load_baseline_1080p",
        "load_candidate_1080p",
    )),
)

ARM_META = {}
for _grp, (_w, _h), _pitch, _depth, _cap, _arms in GROUPS:
    for _arm in _arms:
        ARM_META[_arm] = {
            "group": _grp,
            "width": _w,
            "height": _h,
            "pitch": _pitch,
            "depth": _depth,
            "capacity": _cap,
            "is_direct": _grp == "direct_1080p",
            "is_baseline": "_baseline_" in _arm,
            "is_tiled_reuse": _arm == "forced_copy_tiled_reuse_1080p",
            "is_candidate_copy": (_grp != "direct_1080p") and ("_baseline_" not in _arm),
        }

HARDWARE_RE = re.compile(
    r"^OPT_HARDWARE device=(.+?) unified=(true|false) os=(\S+) arch=(\S+) odin=(\S+) "
    r"counters=(true|false) rounds=(\d+) frames=(\d+) warmup=(\d+) load_threads=(\d+) "
    r"host_model=(\S+) os_version=(\S+) sdk=(\S+) flags=(\S+) validation=(\S+)$"
)


def _kv(line):
    return dict(re.findall(r"(\w+)=([^\s]+)", line))


def _odin_percentile(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    idx = min(len(s) - 1, int(len(s) * p))
    return s[idx]


def _odin_iqr(vals):
    if not vals:
        return 0
    return _odin_percentile(vals, 0.75) - _odin_percentile(vals, 0.25)


def _parse_loadavg_1m(loadavg_text):
    m = re.search(r"([0-9]+(?:\.[0-9]+)?)", loadavg_text or "")
    return float(m.group(1)) if m else 0.0


def parse_and_verify_run(output, accounting, expected_rounds=5, expected_frames=120,
                         expected_warmup=12, require_host_metadata=True,
                         loadavg_text="", log=None):
    """Parse and strictly validate one benchmark run (timing or accounting)."""
    require(
        len(re.findall(r"Finished 1 test\b.*?(?:The test was successful|All tests were successful)", output, re.S)) == 1,
        "expected exactly 1 benchmark test to run and succeed",
    )
    require(
        not re.search(r"leaked|bad free|incorrect free|\bFAILED\b|Metal API Validation Enabled", output, re.I),
        "unexpected leak, failure, or Metal validation diagnostic in benchmark output",
    )

    lines = output.splitlines()
    hw_lines = [line for line in lines if line.startswith("OPT_HARDWARE ")]
    require(len(hw_lines) == 1, f"expected exactly 1 OPT_HARDWARE line, got {len(hw_lines)}")
    hm = HARDWARE_RE.fullmatch(hw_lines[0])
    require(hm is not None, f"malformed OPT_HARDWARE line: {hw_lines[0]}")
    hw = {
        "device": hm.group(1),
        "unified": hm.group(2) == "true",
        "os": hm.group(3),
        "arch": hm.group(4),
        "odin": hm.group(5),
        "counters": hm.group(6) == "true",
        "rounds": int(hm.group(7)),
        "frames": int(hm.group(8)),
        "warmup": int(hm.group(9)),
        "load_threads": int(hm.group(10)),
        "host_model": hm.group(11),
        "os_version": hm.group(12),
        "sdk": hm.group(13),
        "flags": hm.group(14),
        "validation": hm.group(15),
    }
    require(hw["counters"] == accounting, f"OPT_HARDWARE counters={hw['counters']} != {accounting}")
    require(hw["rounds"] == expected_rounds, f"OPT_HARDWARE rounds={hw['rounds']} != {expected_rounds}")
    require(hw["frames"] == expected_frames, f"OPT_HARDWARE frames={hw['frames']} != {expected_frames}")
    require(hw["warmup"] == expected_warmup, f"OPT_HARDWARE warmup={hw['warmup']} != {expected_warmup}")
    require(hw["load_threads"] >= 2, f"OPT_HARDWARE load_threads={hw['load_threads']} < 2")
    require("dev-2026-12" in hw["odin"], f"unexpected odin version {hw['odin']}")
    if require_host_metadata:
        for k in ("host_model", "os_version", "sdk", "flags", "validation"):
            require(hw[k] != "unknown", f"OPT_HARDWARE {k} is unknown")
        require(hw["validation"] == "metal_validation_off", f"unexpected validation={hw['validation']}")

    # Parse structured records.
    parity = {}
    cold = {}
    rounds = {}          # (arm, round) -> dict
    round_order = {}     # (group, round) -> [arm, ...]
    audits = {}          # (arm, round) -> dict
    summaries = {}       # arm -> dict
    highwater = {}       # arm -> dict
    teardown = {}        # arm -> dict
    cold_frames = {}     # arm -> [dict, ...]
    steady_frames = {}   # (arm, round) -> [dict, ...]

    for line in lines:
        if line.startswith("OPT_PARITY "):
            d = _kv(line)
            arm = d.get("arm")
            require(arm in ARM_META and arm not in parity, f"unexpected or duplicate OPT_PARITY {line}")
            meta = ARM_META[arm]
            want_size = f"{meta['width']}x{meta['height']}"
            require(d.get("size") == want_size and d.get("ok") == "true"
                    and int(d["pixels"]) == meta["width"] * meta["height"],
                    f"bad OPT_PARITY {line}")
            if meta["pitch"] is not None:
                require(int(d["pitch"]) == meta["pitch"], f"pitch mismatch in OPT_PARITY {line}")
            parity[arm] = d

        elif line.startswith("OPT_FRAME "):
            d = _kv(line)
            arm = d.get("arm")
            phase = d.get("phase")
            require(arm in ARM_META and phase in ("cold", "steady"), f"bad OPT_FRAME {line}")
            require(d.get("group") == ARM_META[arm]["group"], f"OPT_FRAME group mismatch: {line}")
            rec = {
                "frame": int(d["frame"]),
                "acquire_ns": int(d["acquire_ns"]),
                "alloc_ns": int(d["alloc_ns"]),
                "upload_ns": int(d["upload_ns"]),
                "encode_ns": int(d["encode_ns"]),
                "gpu_ns": int(d["gpu_ns"]),
                "gpu_valid": d["gpu_valid"] == "true",
                "total_ns": int(d["total_ns"]),
            }
            require(rec["acquire_ns"] > 0 and rec["encode_ns"] > 0 and rec["total_ns"] > 0,
                    f"non-positive timing in OPT_FRAME: {line}")
            require(rec["alloc_ns"] >= 0 and rec["upload_ns"] >= 0, f"negative sub-phase timing: {line}")
            if phase == "cold":
                cold_frames.setdefault(arm, []).append(rec)
            else:
                r = int(d["round"])
                steady_frames.setdefault((arm, r), []).append(rec)

        elif line.startswith("OPT_COLD "):
            d = _kv(line)
            arm = d.get("arm")
            require(arm in ARM_META and arm not in cold, f"bad or duplicate OPT_COLD {line}")
            require(int(d["frames"]) == ARM_META[arm]["depth"], f"OPT_COLD frame count mismatch: {line}")
            cold[arm] = {k: int(v) for k, v in d.items() if k not in ("group", "arm")}

        elif line.startswith("OPT_ROUND "):
            d = _kv(line)
            arm = d.get("arm")
            r = int(d["round"])
            require(arm in ARM_META and (arm, r) not in rounds, f"bad or duplicate OPT_ROUND {line}")
            require(d.get("group") == ARM_META[arm]["group"], f"OPT_ROUND group mismatch: {line}")
            require(int(d["frames"]) == expected_frames, f"OPT_ROUND frames mismatch: {line}")
            rounds[(arm, r)] = {k: int(v) for k, v in d.items() if k not in ("group", "arm")}
            round_order.setdefault((d["group"], r), []).append(arm)

        elif line.startswith("OPT_AUDIT "):
            require(accounting, f"unexpected OPT_AUDIT in non-accounting build: {line}")
            d = _kv(line)
            arm = d.get("arm")
            r = int(d["round"])
            require(arm in ARM_META and (arm, r) not in audits, f"bad or duplicate OPT_AUDIT {line}")
            audits[(arm, r)] = {k: int(v) for k, v in d.items() if k not in ("group", "arm")}

        elif line.startswith("OPT_SUMMARY "):
            d = _kv(line)
            arm = d.get("arm")
            require(arm in ARM_META and arm not in summaries, f"bad or duplicate OPT_SUMMARY {line}")
            require(int(d["frames"]) == expected_rounds * expected_frames, f"OPT_SUMMARY frame count mismatch: {line}")
            summaries[arm] = {k: int(v) for k, v in d.items() if k not in ("group", "arm", "size")}

        elif line.startswith("OPT_HIGHWATER "):
            d = _kv(line)
            arm = d.get("arm")
            require(arm in ARM_META and arm not in highwater, f"bad or duplicate OPT_HIGHWATER {line}")
            highwater[arm] = {k: int(v) for k, v in d.items() if k not in ("group", "arm")}

        elif line.startswith("OPT_TEARDOWN "):
            d = _kv(line)
            arm = d.get("arm")
            require(arm in ARM_META and arm not in teardown, f"bad or duplicate OPT_TEARDOWN {line}")
            teardown[arm] = {k: int(v) for k, v in d.items() if k not in ("group", "arm")}

    # Verify completeness of all 15 arms and alternating execution order.
    all_arms = set(ARM_META)
    require(set(parity) == all_arms, f"missing OPT_PARITY arms: {all_arms - set(parity)}")
    require(set(cold) == all_arms, f"missing OPT_COLD arms: {all_arms - set(cold)}")
    require(set(summaries) == all_arms, f"missing OPT_SUMMARY arms: {all_arms - set(summaries)}")
    require(set(highwater) == all_arms, f"missing OPT_HIGHWATER arms: {all_arms - set(highwater)}")
    require(set(teardown) == all_arms, f"missing OPT_TEARDOWN arms: {all_arms - set(teardown)}")

    for grp, _, _, _, _, grp_arms in GROUPS:
        for r in range(expected_rounds):
            want_order = list(grp_arms) if (r % 2 == 0) else list(reversed(grp_arms))
            require(round_order.get((grp, r)) == want_order,
                    f"group {grp} round {r} order {round_order.get((grp, r))} != expected alternating {want_order}")

    # Cross-check raw OPT_FRAME samples against OPT_ROUND and OPT_SUMMARY percentiles.
    for arm, meta in ARM_META.items():
        cframes = cold_frames.get(arm, [])
        require(len(cframes) == meta["depth"], f"{arm}: cold frame count {len(cframes)} != {meta['depth']}")
        require([f["frame"] for f in cframes] == list(range(meta["depth"])), f"{arm}: non-sequential cold frames")

        pooled_imp, pooled_tot = [], []
        for r in range(expected_rounds):
            sframes = steady_frames.get((arm, r), [])
            require(len(sframes) == expected_frames, f"{arm} r{r}: steady frame count {len(sframes)} != {expected_frames}")
            require([f["frame"] for f in sframes] == list(range(expected_frames)), f"{arm} r{r}: non-sequential steady frames")
            imps = [f["acquire_ns"] for f in sframes]
            alcs = [f["alloc_ns"] for f in sframes]
            upls = [f["upload_ns"] for f in sframes]
            encs = [f["encode_ns"] for f in sframes]
            tots = [f["total_ns"] for f in sframes]
            rd = rounds[(arm, r)]
            require(rd["import_ns_median"] == _odin_percentile(imps, 0.5), f"{arm} r{r}: import median mismatch")
            require(rd["import_ns_p95"] == _odin_percentile(imps, 0.95), f"{arm} r{r}: import p95 mismatch")
            require(rd["import_ns_iqr"] == _odin_iqr(imps), f"{arm} r{r}: import iqr mismatch")
            require(rd["alloc_ns_median"] == _odin_percentile(alcs, 0.5), f"{arm} r{r}: alloc median mismatch")
            require(rd["upload_ns_median"] == _odin_percentile(upls, 0.5), f"{arm} r{r}: upload median mismatch")
            require(rd["encode_ns_median"] == _odin_percentile(encs, 0.5), f"{arm} r{r}: encode median mismatch")
            require(rd["total_ns_median"] == _odin_percentile(tots, 0.5), f"{arm} r{r}: total median mismatch")
            require(rd["total_ns_p95"] == _odin_percentile(tots, 0.95), f"{arm} r{r}: total p95 mismatch")
            require(rd["total_ns_iqr"] == _odin_iqr(tots), f"{arm} r{r}: total iqr mismatch")
            pooled_imp.extend(imps)
            pooled_tot.extend(tots)

        sm = summaries[arm]
        require(sm["import_ns_median"] == _odin_percentile(pooled_imp, 0.5), f"{arm}: pooled import median mismatch")
        require(sm["import_ns_p95"] == _odin_percentile(pooled_imp, 0.95), f"{arm}: pooled import p95 mismatch")
        require(sm["import_ns_iqr"] == _odin_iqr(pooled_imp), f"{arm}: pooled import iqr mismatch")
        require(sm["total_ns_median"] == _odin_percentile(pooled_tot, 0.5), f"{arm}: pooled total median mismatch")
        require(sm["total_ns_p95"] == _odin_percentile(pooled_tot, 0.95), f"{arm}: pooled total p95 mismatch")
        require(sm["total_ns_iqr"] == _odin_iqr(pooled_tot), f"{arm}: pooled total iqr mismatch")

        # High-water cap always holds (even when COUNTERS=false because nat.staging is always maintained).
        hw_rec = highwater[arm]
        require(hw_rec["capacity"] == meta["capacity"], f"{arm}: highwater capacity mismatch")
        require(hw_rec["staging_hw_entries"] <= meta["capacity"], f"{arm}: staging_hw_entries exceeds capacity")
        require(hw_rec["idle_bytes"] <= COPY_IDLE_MAX_BYTES, f"{arm}: idle_bytes exceeds 64 MiB cap")
        if meta["is_candidate_copy"]:
            require(hw_rec["staging_hw_entries"] == meta["depth"],
                    f"{arm}: expected staging_hw_entries=={meta['depth']}, got {hw_rec['staging_hw_entries']}")
        else:
            require(hw_rec["staging_hw_entries"] == 0 and hw_rec["idle_bytes"] == 0,
                    f"{arm}: non-staging arm reported staging residency {hw_rec}")

    # Accounting-mode strict checks.
    if accounting:
        require(len(audits) == len(ARM_META) * expected_rounds, "incomplete OPT_AUDIT records")
        for arm, meta in ARM_META.items():
            cd = cold[arm]
            td = teardown[arm]
            if meta["is_candidate_copy"]:
                require(cd["staging_alloc"] == meta["depth"] and cd["staging_reuse"] == 0,
                        f"{arm}: bad cold staging counters {cd}")
                require(td["staging_alloc"] == meta["depth"] and td["staging_release"] == meta["depth"],
                        f"{arm}: bad teardown staging alloc/release {td}")
                require(td["staging_bytes_alloc"] > 0 and td["staging_bytes_alloc"] == td["staging_bytes_rel"],
                        f"{arm}: unbalanced staging bytes {td}")
            else:
                require(cd["staging_alloc"] == 0 and cd["staging_reuse"] == 0,
                        f"{arm}: unexpected staging activity on cold {cd}")
                require(td["staging_alloc"] == 0 and td["staging_release"] == 0
                        and td["staging_bytes_alloc"] == 0 and td["staging_bytes_rel"] == 0,
                        f"{arm}: unexpected staging activity on teardown {td}")
            require(
                td["upload_made"] == td["upload_rel"]
                and td["input_ret"] == td["input_rel"]
                and td["cmd_ret"] == td["cmd_rel"],
                f"{arm}: unbalanced teardown counters {td}",
            )
            logical_bytes = expected_frames * meta["width"] * meta["height"] * 4
            for r in range(expected_rounds):
                au = audits[(arm, r)]
                require(au["heap"] == 0 and au["temp"] == 0 and au["resizes"] == 0,
                        f"{arm} r{r}: transient Odin allocations in steady loop {au}")
                if meta["is_direct"]:
                    for k in ("locks", "uploads", "upload_bytes", "staging_alloc", "staging_release",
                              "staging_reuse", "staging_evict", "staging_linear", "staging_tiled"):
                        require(au[k] == 0, f"{arm} r{r}: Direct arm had {k}={au[k]}")
                elif meta["is_candidate_copy"]:
                    require(
                        au["staging_alloc"] == 0 and au["staging_release"] == 0
                        and au["staging_reuse"] == expected_frames and au["staging_evict"] == 0
                        and au["locks"] == expected_frames and au["uploads"] == expected_frames
                        and au["upload_bytes"] == logical_bytes,
                        f"{arm} r{r}: bad steady candidate Copy accounting {au}",
                    )
                    if meta["is_tiled_reuse"]:
                        require(au["staging_tiled"] == expected_frames and au["staging_linear"] == 0,
                                f"{arm} r{r}: tiled reuse arm wrong upload kind {au}")
                    elif hw["unified"]:
                        require(au["staging_linear"] == expected_frames and au["staging_tiled"] == 0,
                                f"{arm} r{r}: unified linear arm wrong upload kind {au}")
                else:
                    require(
                        au["staging_alloc"] == 0 and au["staging_release"] == 0
                        and au["staging_reuse"] == 0 and au["staging_evict"] == 0
                        and au["locks"] == expected_frames and au["uploads"] == expected_frames
                        and au["upload_bytes"] == logical_bytes,
                        f"{arm} r{r}: bad baseline Copy accounting {au}",
                    )
        return {"hardware": hw, "summaries": summaries, "rounds": rounds, "highwater": highwater, "teardown": teardown}

    # Timing-mode quantitative performance gates & noisy/inconclusive diagnostics (design.md Section 6.3).
    dispersion = {}
    for arm, sm in summaries.items():
        imp_disp = sm["import_ns_iqr"] / sm["import_ns_median"] if sm["import_ns_median"] > 0 else 0.0
        tot_disp = sm["total_ns_iqr"] / sm["total_ns_median"] if sm["total_ns_median"] > 0 else 0.0
        round_max_imp = max(
            (rounds[(arm, r)]["import_ns_iqr"] / rounds[(arm, r)]["import_ns_median"])
            for r in range(expected_rounds)
        )
        round_max_tot = max(
            (rounds[(arm, r)]["total_ns_iqr"] / rounds[(arm, r)]["total_ns_median"])
            for r in range(expected_rounds)
        )
        dispersion[arm] = {
            "pooled_import_iqr_ratio": round(imp_disp, 4),
            "pooled_total_iqr_ratio": round(tot_disp, 4),
            "max_round_import_iqr_ratio": round(round_max_imp, 4),
            "max_round_total_iqr_ratio": round(round_max_tot, 4),
        }

    gate_failures = []
    noisy_arms = []
    ratios = {}

    def check_pair(name, base_arm, cand_arm, imp_ratio_max=None, tot_ratio_max=None, check_tot_rounds=False):
        b_sm, c_sm = summaries[base_arm], summaries[cand_arm]
        imp_ratio = c_sm["import_ns_median"] / b_sm["import_ns_median"]
        tot_ratio = c_sm["total_ns_median"] / b_sm["total_ns_median"]
        imp_wins = sum(
            1 for r in range(expected_rounds)
            if rounds[(cand_arm, r)]["import_ns_median"] < rounds[(base_arm, r)]["import_ns_median"]
        )
        tot_wins = sum(
            1 for r in range(expected_rounds)
            if rounds[(cand_arm, r)]["total_ns_median"] < rounds[(base_arm, r)]["total_ns_median"]
        )
        ratios[name] = {
            "import_ratio": round(imp_ratio, 4),
            "total_ratio": round(tot_ratio, 4),
            "import_round_wins": f"{imp_wins}/{expected_rounds}",
            "total_round_wins": f"{tot_wins}/{expected_rounds}",
            "baseline_import_ns": b_sm["import_ns_median"],
            "candidate_import_ns": c_sm["import_ns_median"],
            "baseline_total_ns": b_sm["total_ns_median"],
            "candidate_total_ns": c_sm["total_ns_median"],
        }
        failed_here = False
        if imp_wins < expected_rounds:
            gate_failures.append(f"{name}: import_ns wins {imp_wins}/{expected_rounds}")
            failed_here = True
        if imp_ratio_max is not None and imp_ratio > imp_ratio_max:
            gate_failures.append(f"{name}: import_ns ratio {imp_ratio:.4f} > {imp_ratio_max:.2f}")
            failed_here = True
        if check_tot_rounds and tot_wins < expected_rounds:
            gate_failures.append(f"{name}: total_ns wins {tot_wins}/{expected_rounds}")
            failed_here = True
        if tot_ratio_max is not None and tot_ratio > tot_ratio_max:
            gate_failures.append(f"{name}: total_ns ratio {tot_ratio:.4f} > {tot_ratio_max:.2f}")
            failed_here = True
        if failed_here:
            for a in (base_arm, cand_arm):
                d = dispersion[a]
                if max(d["pooled_import_iqr_ratio"], d["pooled_total_iqr_ratio"],
                       d["max_round_import_iqr_ratio"], d["max_round_total_iqr_ratio"]) > 0.50:
                    noisy_arms.append((a, d))

    check_pair("forced_copy_1080p", "forced_copy_baseline_1080p", "forced_copy_candidate_1080p",
               imp_ratio_max=0.50, tot_ratio_max=0.70, check_tot_rounds=True)
    check_pair("nonsurface_tight_1080p", "nonsurface_tight_baseline_1080p", "nonsurface_tight_candidate_1080p",
               imp_ratio_max=0.50, tot_ratio_max=0.70, check_tot_rounds=True)
    check_pair("nonsurface_padded_1080p", "nonsurface_padded_baseline_1080p", "nonsurface_padded_candidate_1080p",
               imp_ratio_max=0.50, tot_ratio_max=0.70, check_tot_rounds=True)
    check_pair("nonsurface_tight_1024", "nonsurface_tight_baseline_1024", "nonsurface_tight_candidate_1024",
               imp_ratio_max=None, tot_ratio_max=None, check_tot_rounds=False)
    check_pair("depth3_1080p", "depth3_baseline_1080p", "depth3_candidate_1080p",
               imp_ratio_max=None, tot_ratio_max=None, check_tot_rounds=True)
    check_pair("load_1080p", "load_baseline_1080p", "load_candidate_1080p",
               imp_ratio_max=None, tot_ratio_max=None, check_tot_rounds=False)

    # Direct non-regression checks.
    db, dc = summaries["direct_baseline_1080p"], summaries["direct_candidate_1080p"]
    imp_limit = max(db["import_ns_median"] * 1.15, db["import_ns_median"] + 10_000)
    tot_limit = max(db["total_ns_median"] * 1.10, db["total_ns_median"] + 100_000)
    direct_vs_copy_wins = sum(
        1 for r in range(expected_rounds)
        if rounds[("direct_candidate_1080p", r)]["import_ns_median"]
        < rounds[("forced_copy_candidate_1080p", r)]["import_ns_median"]
    )
    ratios["direct_1080p"] = {
        "baseline_import_ns": db["import_ns_median"],
        "candidate_import_ns": dc["import_ns_median"],
        "import_limit_ns": round(imp_limit, 1),
        "baseline_total_ns": db["total_ns_median"],
        "candidate_total_ns": dc["total_ns_median"],
        "total_limit_ns": round(tot_limit, 1),
        "direct_faster_than_copy_rounds": f"{direct_vs_copy_wins}/{expected_rounds}",
    }
    direct_failed = False
    if dc["import_ns_median"] > imp_limit:
        gate_failures.append(f"direct_1080p: candidate import_ns {dc['import_ns_median']} > limit {imp_limit:.0f}")
        direct_failed = True
    if dc["total_ns_median"] > tot_limit:
        gate_failures.append(f"direct_1080p: candidate total_ns {dc['total_ns_median']} > limit {tot_limit:.0f}")
        direct_failed = True
    if direct_vs_copy_wins < expected_rounds:
        gate_failures.append(f"direct_1080p: direct not faster than forced_copy in {direct_vs_copy_wins}/{expected_rounds}")
        direct_failed = True
    if direct_failed:
        for a in ("direct_baseline_1080p", "direct_candidate_1080p"):
            d = dispersion[a]
            if max(d["pooled_import_iqr_ratio"], d["pooled_total_iqr_ratio"],
                   d["max_round_import_iqr_ratio"], d["max_round_total_iqr_ratio"]) > 0.50:
                noisy_arms.append((a, d))

    summary_payload = {
        "ratios": ratios,
        "dispersion": dispersion,
        "loadavg": loadavg_text.strip(),
    }
    if log is not None:
        print("BENCH_SUMMARY", json.dumps(summary_payload, sort_keys=True), file=log, flush=True)

    if gate_failures:
        load1 = _parse_loadavg_1m(loadavg_text)
        verdict_tag = "VERDICT=INCONCLUSIVE_NOISY" if (noisy_arms or load1 > 8.0) else "VERDICT=FAIL_REGRESSION"
        msg = (
            f"{verdict_tag} failures={gate_failures} "
            f"noisy_arms={noisy_arms} loadavg={loadavg_text.strip()!r}"
        )
        if log is not None:
            print(msg, file=log, flush=True)
        raise ValueError(msg)

    if log is not None:
        print("VERDICT=PASS", file=log, flush=True)
    return {"hardware": hw, "summaries": summaries, "ratios": ratios, "dispersion": dispersion}


def check_benchmark(evidence):
    """Run full 5-round x 120-frame paired timing and accounting benchmarks under MTL_DEBUG_LAYER=0."""
    work = evidence / "benchmark"
    work.mkdir()
    log_rel = "benchmark/benchmark.log"
    with (evidence / log_rel).open("x") as log:
        os_ver = run(log, ["sw_vers", "-productVersion"], timeout=30).strip()
        sdk = run(log, ["xcrun", "--sdk", "macosx", "--show-sdk-version"], timeout=30).strip()
        host_model = run(log, ["sysctl", "-n", "hw.model"], timeout=30).strip()
        loadavg_before = run(log, ["sysctl", "-n", "vm.loadavg"], timeout=30).strip()
        ctx_defines = [
            f"-define:PIXEL_BUFFER_HOST_MODEL=model_{host_define(host_model)}",
            f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{host_define(os_ver)}",
            f"-define:PIXEL_BUFFER_SDK=SDK_{host_define(sdk)}",
            "-define:PIXEL_BUFFER_VALIDATION=metal_validation_off",
        ]

        results = {}
        for accounting in (False, True):
            mode = str(accounting).lower()
            flags_label = f"speed_counters_{mode}_track_{mode}"
            cmd = [
                "mise", "exec", "--", "odin", "test", "pixel_buffer",
                "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors", "-o:speed",
                "-define:PIXEL_BUFFER_OPT_BENCH=true",
                "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_FANCY=false",
                "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_optimization",
                f"-define:PIXEL_BUFFER_COUNTERS={mode}",
                f"-define:ODIN_TEST_TRACK_MEMORY={mode}",
                f"-define:PIXEL_BUFFER_FLAGS={host_define(flags_label)}",
                *ctx_defines,
                f"-out:{work / ('optbench-' + mode)}",
            ]
            if not accounting:
                cmd.append("-vet-packages:" + LOCAL_VET_PACKAGES)
            text = run(log, cmd, env={"MTL_DEBUG_LAYER": "0"}, timeout=1800)
            (work / f"{mode}.txt").write_text(text)
            loadavg_after = run(log, ["sysctl", "-n", "vm.loadavg"], timeout=30).strip()
            results[accounting] = parse_and_verify_run(
                text,
                accounting=accounting,
                expected_rounds=5,
                expected_frames=120,
                expected_warmup=12,
                require_host_metadata=True,
                loadavg_text=f"{loadavg_before} -> {loadavg_after}",
                log=log,
            )

        hw_t = results[False]["hardware"]
        hw_a = results[True]["hardware"]
        require(
            (hw_t["device"], hw_t["unified"], hw_t["load_threads"])
            == (hw_a["device"], hw_a["unified"], hw_a["load_threads"]),
            f"hardware context changed between timing and accounting: {hw_t} vs {hw_a}",
        )
    return {"benchmark": log_rel}
