#!/usr/bin/env python3
"""Independent verification suite for batched CoreText caret positions (text/positions/design.md).

Usage:
  mise exec -- python -B text/positions/check.py <private-output-dir>

Creates a fresh private evidence subdirectory inside <private-output-dir> and
never modifies any tracked repository file.

Gates:
  1. tools          Verify macOS Darwin toolchain, contract SHA-256 stamp, absence
                    of production benchmark counters, shaping-free caret_boundaries,
                    and default downstream imports (`tests/imports`).
  2. replay_ctrl    Run Quint named tests (reverseTest, duplicateTest, conflictTest),
                    replay a real valid ITF trace through `text/positions/replay`,
                    and verify targeted rejection on corrupted `calls`, `output`,
                    and `slots` traces with zero memory errors.
  3. consumer       Build and run `text/positions/consumer` in `-o:none` and
                    `-o:speed`; require `POSITIONS_EQUIVALENT cases=N leaks=0 bad_frees=0`
                    with `N >= 100`.
  4. bench_stats    Run test-only `positions_corpus_stats` for actual fallback call
                    counts and paired alternating `-o:speed` benchmarks at 32, 256,
                    1024, and 4096 UTF-16 units for ASCII, Japanese, and mixed_bidi;
                    cross-check checksums, assert 0 scratch allocations and repeatable
                    improvement on long plain rows, and save raw/summary JSON.
  5. mutations      On an isolated copy under the private evidence directory, verify
                    passing baseline, clean compilation + targeted assertion failure,
                    and passing restoration for `wrong_index`, `lost_secondary`, and
                    `premature_publication`.

Prints CARET_POSITIONS_OK once on stdout only after all gates pass.
"""

from __future__ import annotations

import copy
import hashlib
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PKG_DIR = REPO / "text" / "positions"
CONTRACT_FILES = ("design.md", "Positions.lean", "positions.qnt")
EXPECTED_CORPORA = ("ascii", "japanese", "mixed_bidi")
EXPECTED_SIZES = (32, 256, 1024, 4096)


class CheckError(Exception):
    pass


def say(msg: str) -> None:
    print(msg, flush=True)


def contract_hashes() -> dict[str, str]:
    return {
        name: hashlib.sha256((PKG_DIR / name).read_bytes()).hexdigest()
        for name in CONTRACT_FILES
    }


class Runner:
    def __init__(self, out_dir: Path):
        os.chdir(REPO)
        out_dir.mkdir(parents=True, exist_ok=True)
        if not out_dir.is_dir():
            raise CheckError(f"output path is not a directory: {out_dir}")
        self.evidence = Path(tempfile.mkdtemp(prefix="check.", dir=out_dir)).resolve()
        for sub in ("logs", "bin", "replay-ctrl", "bench", "mut"):
            (self.evidence / sub).mkdir()

        # Resolve hashed Odin build root before modifying environment variables.
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        if not build_root:
            raise CheckError("scripts/odin_paths.py returned empty build root")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()

        env = dict(os.environ)
        env["TMPDIR"] = str(self.run_tmp)
        env["TMP"] = str(self.run_tmp)
        env["TEMP"] = str(self.run_tmp)
        if shutil.which("mise") is not None:
            where = subprocess.run(
                ["mise", "where", "github:leanprover/lean4"],
                capture_output=True,
                text=True,
            )
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                env["PATH"] = f"{lean_root}/bin{os.pathsep}{env.get('PATH', '')}"
        self.env = env
        self.counter = 0
        self.commands: list[dict] = []
        self.report: dict = {}

    def cleanup(self) -> None:
        shutil.rmtree(self.run_tmp, ignore_errors=True)

    def run(
        self,
        name: str,
        argv: list[str],
        *,
        env: dict[str, str] | None = None,
        expect_fail: bool = False,
        timeout: int = 1800,
        cwd: Path | None = None,
    ) -> tuple[int, str, str, Path]:
        self.counter += 1
        log_path = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        str_argv = [str(a) for a in argv]
        t0 = time.time()
        try:
            proc = subprocess.run(
                str_argv,
                cwd=cwd or REPO,
                env=env if env is not None else self.env,
                capture_output=True,
                timeout=timeout,
            )
            rc = proc.returncode
            out = proc.stdout.decode("utf-8", "replace")
            err = proc.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            rc, out, err = 124, "", f"timeout after {timeout}s\n"
        elapsed = round(time.time() - t0, 3)
        with log_path.open("w") as f:
            f.write(f"$ {' '.join(str_argv)}\n# expect_fail={expect_fail}\n")
            if out:
                f.write("--- STDOUT ---\n" + out)
                if not out.endswith("\n"):
                    f.write("\n")
            if err:
                f.write("--- STDERR ---\n" + err)
                if not err.endswith("\n"):
                    f.write("\n")
            f.write(f"--- EXIT {rc} ({elapsed}s) ---\n")
        self.commands.append(
            {
                "name": name,
                "argv": str_argv,
                "exit": rc,
                "expect_fail": expect_fail,
                "seconds": elapsed,
                "log": str(log_path.relative_to(self.evidence)),
            }
        )
        say(f"STEP {name} exit={rc} expect_fail={expect_fail} seconds={elapsed}")
        if rc == 124:
            raise CheckError(f"{name}: timed out after {timeout}s (log: {log_path})")
        if (rc != 0) != expect_fail:
            raise CheckError(
                f"{name}: exit={rc}, expected {'non-zero' if expect_fail else '0'} (log: {log_path})"
            )
        return rc, out, err, log_path


def gate_tools(r: Runner) -> None:
    if platform.system() != "Darwin":
        raise CheckError("macOS Darwin host is required")
    if not (REPO / ".raven" / "raven").is_file():
        raise CheckError("missing .raven/raven; run `mise run build:raven` first")
    for tool in ("odin", "lean", "quint", "sw_vers", "sysctl"):
        if shutil.which(tool, path=r.env.get("PATH")) is None:
            raise CheckError(f"missing required tool: {tool}")

    _, odin_v, _, _ = r.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in odin_v:
        raise CheckError(f"expected Odin dev-2026-12, got {odin_v.strip()!r}")
    _, lean_v, _, _ = r.run("lean-version", ["lean", "--version"])
    _, quint_v, _, _ = r.run("quint-version", ["quint", "--version"])
    _, os_v, _, _ = r.run("sw-vers", ["sw_vers"])
    _, cpu_v, _, _ = r.run("sysctl", ["sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize"])

    stamp_path = REPO / ".raven" / "caret-positions-contract.json"
    if not stamp_path.is_file() or stamp_path.is_symlink():
        raise CheckError(f"missing or symlinked contract stamp: {stamp_path}")
    stamped = json.loads(stamp_path.read_text())
    actual = contract_hashes()
    if stamped != actual:
        raise CheckError(f"contract hash mismatch: stamped={stamped} actual={actual}")

    # Verify no production benchmark counters or #config hooks in text/positions.odin.
    pos_code = "\n".join(
        line.split("//", 1)[0] for line in (REPO / "text" / "positions.odin").read_text().splitlines()
    )
    for forbidden in ("#config", "bench", "BENCH", "counter", "COUNTER", "stats", "STATS"):
        if forbidden in pos_code:
            raise CheckError(f"forbidden benchmark/counter token {forbidden!r} in text/positions.odin")

    # Verify caret_boundaries remains shaping-free.
    bnd_src = (REPO / "text" / "boundaries.odin").read_text()
    for forbidden in ("CoreText", "CT.", "LineCreate", "FontCreate"):
        if forbidden in bnd_src:
            raise CheckError(f"unexpected shaping token {forbidden!r} in text/boundaries.odin")

    # Verify default downstream package imports compile and pass.
    imp_bin = r.evidence / "bin" / "imports-test"
    r.run("imports-test", ["odin", "test", "tests/imports", "-vet", f"-out:{imp_bin}"])

    r.report["versions"] = {
        "odin": odin_v.strip(),
        "lean": lean_v.strip(),
        "quint": quint_v.strip(),
        "os": "; ".join(line.strip() for line in os_v.splitlines() if line.strip()),
        "machine": "; ".join(line.strip() for line in cpu_v.splitlines() if line.strip()),
    }
    r.report["contract"] = actual


def gate_replay_controls(r: Runner) -> None:
    # 1. Run named Quint tests in positions.qnt.
    _, qtest_out, qtest_err, _ = r.run(
        "quint-named-tests",
        ["quint", "test", "text/positions/positions.qnt"],
    )
    combined = qtest_out + qtest_err
    for name in ("reverseTest", "duplicateTest", "conflictTest"):
        if name not in combined:
            raise CheckError(f"quint test output missing named test {name}")

    # 2. Build production replay driver.
    replay_bin = r.evidence / "bin" / "positions-replay"
    r.run("replay-build", ["odin", "build", "text/positions/replay", "-vet", f"-out:{replay_bin}"])

    # 3. Generate valid ITF traces (pick one containing push + finish(false) + finish(true)).
    ctrl_dir = r.evidence / "replay-ctrl"
    trace_pattern = ctrl_dir / "valid.itf.json"
    r.run(
        "quint-gen-trace",
        [
            "quint",
            "run",
            "text/positions/positions.qnt",
            "--backend",
            "rust",
            "--invariant",
            "safe",
            "--max-samples",
            "10",
            "--max-steps",
            "60",
            "--seed",
            "12345",
            f"--out-itf={trace_pattern}",
        ],
    )
    trace_files = sorted(ctrl_dir.glob("*.itf.json"))
    if not trace_files:
        raise CheckError("quint run generated no ITF traces")

    # Find a trace with a push step, a non-fault finish step, and a finish step with calls.
    chosen_trace = None
    chosen_data = None
    push_idx = None
    finish_ok_idx = None
    finish_any_idx = None
    for tf in trace_files:
        data = json.loads(tf.read_text())
        states = data.get("states", [])
        p_i = next((i for i, st in enumerate(states) if st.get("op") == "push"), None)
        f_ok = next(
            (i for i, st in enumerate(states) if st.get("op") == "finish" and st.get("error") is False and st.get("output")),
            None,
        )
        f_any = next(
            (i for i, st in enumerate(states) if st.get("op") == "finish" and st.get("calls")),
            None,
        )
        if p_i is not None and f_ok is not None and f_any is not None:
            chosen_trace = tf
            chosen_data = data
            push_idx = p_i
            finish_ok_idx = f_ok
            finish_any_idx = f_any
            break
    if chosen_trace is None or chosen_data is None:
        raise CheckError("could not find a generated trace with push and successful finish steps")

    # Valid trace passes cleanly.
    _, rep_out, _, _ = r.run("replay-valid", [str(replay_bin), str(chosen_trace)])
    if "Replayed 1 traces" not in rep_out:
        raise CheckError(f"unexpected replay valid output: {rep_out!r}")

    # Negative controls: corrupt calls, output, and slots independently.
    neg_controls = [
        ("corrupt-calls", finish_any_idx, "calls", [{"#bigint": "999"}]),
        ("corrupt-output", finish_ok_idx, "output", [{"#bigint": "999"}]),
        ("corrupt-slots", push_idx, "slots", [{"#bigint": "999"}, {"#bigint": "-1"}, {"#bigint": "-1"}, {"#bigint": "-1"}]),
    ]
    neg_results = {}
    for cname, step_idx, field, bad_val in neg_controls:
        bad = copy.deepcopy(chosen_data)
        bad["states"][step_idx][field] = bad_val
        bad_path = ctrl_dir / f"{cname}.itf.json"
        bad_path.write_text(json.dumps(bad))
        rc, out, err, log_p = r.run(f"replay-{cname}", [str(replay_bin), str(bad_path)], expect_fail=True)
        if rc != 1:
            raise CheckError(f"replay {cname}: expected exit 1 (state mismatch), got {rc} (log: {log_p})")
        text_diag = out + err
        if f"step {step_idx}" not in text_diag or f"field {field}:" not in text_diag:
            raise CheckError(
                f"replay {cname}: missing expected step {step_idx} / field {field} diagnostic (log: {log_p})"
            )
        neg_results[cname] = {"step": step_idx, "field": field, "exit": rc}

    r.report["replay_controls"] = {
        "valid_trace": chosen_trace.name,
        "negative": neg_results,
    }


def parse_consumer_marker(out: str, label: str) -> int:
    matches = re.findall(r"^POSITIONS_EQUIVALENT cases=(\d+) leaks=0 bad_frees=0$", out, re.M)
    if len(matches) != 1:
        raise CheckError(f"{label}: expected exactly one POSITIONS_EQUIVALENT marker, got {matches!r}")
    cases = int(matches[0])
    if cases < 100:
        raise CheckError(f"{label}: expected cases >= 100, got {cases}")
    return cases


def gate_consumer(r: Runner) -> None:
    results = {}
    for mode in ("none", "speed"):
        bin_path = r.evidence / "bin" / f"consumer-{mode}"
        r.run(f"consumer-build-{mode}", ["odin", "build", "text/positions/consumer", "-vet", f"-o:{mode}", f"-out:{bin_path}"])
        _, out, _, _ = r.run(f"consumer-run-{mode}", [str(bin_path)])
        results[mode] = {"cases": parse_consumer_marker(out, f"consumer-{mode}")}
    r.report["consumer"] = results


REGRESSION_CASES = 13


def gate_independent_regression(r: Runner) -> None:
    for mode in ("none", "speed"):
        binary = r.evidence / "bin" / f"regression-{mode}"
        r.run(f"regression-build-{mode}", ["odin", "build", "text/positions/regression", "-vet", f"-o:{mode}", f"-out:{binary}"])
        _, out, _, log = r.run(f"regression-run-{mode}", [str(binary)])
        if len(re.findall(rf"^POSITIONS_REGRESSION cases={REGRESSION_CASES}$", out, re.M)) != 1:
            raise CheckError(f"regression {mode}: missing success marker (log: {log})")
    r.report["independent_regression"] = {"cases": REGRESSION_CASES, "modes": ["none", "speed"]}


def parse_kv_line(line: str) -> dict[str, str]:
    parts = line.strip().split()[1:]
    kv: dict[str, str] = {}
    for tok in parts:
        if "=" in tok:
            k, v = tok.split("=", 1)
            kv[k] = v
    return kv


def gate_bench_and_stats(r: Runner) -> None:
    # 1. Test-only corpus fallback-call instrumentation (never compiled into production builds).
    stats_bin = r.evidence / "bin" / "corpus-stats"
    r.run(
        "stats-build",
        [
            "odin",
            "build",
            "text",
            "-build-mode:test",
            "-vet",
            "-o:none",
            "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_NAMES=gekko_text.positions_corpus_stats",
            f"-out:{stats_bin}",
        ],
    )
    _, stats_out, _, _ = r.run("stats-run", [str(stats_bin)])
    stats_map: dict[tuple[str, int], dict] = {}
    for line in stats_out.splitlines():
        if line.startswith("CORPUS_STATS "):
            kv = parse_kv_line(line)
            key = (kv["corpus"], int(kv["units"]))
            if key in stats_map:
                raise CheckError(f"duplicate stats row for {key}")
            stats_map[key] = {
                "stops": int(kv["stops"]),
                "enum_used": kv["enum_used"] == "true",
                "fallback_calls": int(kv["fallback_calls"]),
                "checksum": kv["checksum"],
            }

    # 2. Build and run paired alternating benchmark in -o:speed.
    bench_bin = r.evidence / "bin" / "positions-bench"
    r.run("bench-build", ["odin", "build", "text/positions/bench", "-vet", "-o:speed", f"-out:{bench_bin}"])
    pairs = int(os.environ.get("POSITIONS_BENCH_PAIRS", "11"))
    warmup = int(os.environ.get("POSITIONS_BENCH_WARMUP", "2"))
    if pairs < 11:
        raise CheckError(f"POSITIONS_BENCH_PAIRS must be >= 11, got {pairs}")
    _, bench_out, _, _ = r.run(
        "bench-run",
        [str(bench_bin), "--pairs", str(pairs), "--warmup", str(warmup)],
        timeout=1800,
    )

    preflight_map: dict[tuple[str, int], dict] = {}
    raw_pairs: dict[tuple[str, int], list[dict]] = {}
    summary_map: dict[tuple[str, int], dict] = {}

    for line in bench_out.splitlines():
        if line.startswith("PREFLIGHT "):
            kv = parse_kv_line(line)
            key = (kv["corpus"], int(kv["units"]))
            if key in preflight_map:
                raise CheckError(f"duplicate preflight row for {key}")
            preflight_map[key] = {
                "stops": int(kv["stops"]),
                "iters": int(kv["iters"]),
                "scratch_allocs": int(kv["scratch_allocs"]),
                "checksum": kv["checksum"],
                "ok": kv["ok"] == "true",
            }
        elif line.startswith("PAIR "):
            kv = parse_kv_line(line)
            key = (kv["corpus"], int(kv["units"]))
            raw_pairs.setdefault(key, []).append(
                {
                    "pair": int(kv["pair"]),
                    "order": kv["order"],
                    "direct_us": float(kv["direct_us"]),
                    "batch_us": float(kv["batch_us"]),
                }
            )
        elif line.startswith("SUMMARY "):
            kv = parse_kv_line(line)
            key = (kv["corpus"], int(kv["units"]))
            if key in summary_map:
                raise CheckError(f"duplicate summary row for {key}")
            summary_map[key] = {
                "stops": int(kv["stops"]),
                "pairs": int(kv["pairs"]),
                "scratch_allocs": int(kv["scratch_allocs"]),
                "direct_median_us": float(kv["direct_median_us"]),
                "direct_p95_us": float(kv["direct_p95_us"]),
                "batch_median_us": float(kv["batch_median_us"]),
                "batch_p95_us": float(kv["batch_p95_us"]),
                "speedup": float(kv["speedup"]),
            }

    expected_keys = {(corpus, sz) for corpus in EXPECTED_CORPORA for sz in EXPECTED_SIZES}
    for name, rows in (("stats", stats_map), ("preflight", preflight_map),
                       ("pairs", raw_pairs), ("summary", summary_map)):
        if set(rows) != expected_keys:
            raise CheckError(f"{name}: unexpected or missing rows: {set(rows) ^ expected_keys}")

    bench_rows = []
    adverse = []
    for corpus in EXPECTED_CORPORA:
        for sz in EXPECTED_SIZES:
            key = (corpus, sz)
            if key not in stats_map or key not in preflight_map or key not in summary_map:
                raise CheckError(f"missing benchmark/stats row for {key}")
            st = stats_map[key]
            pf = preflight_map[key]
            sm = summary_map[key]
            rp = raw_pairs.get(key, [])
            if len(rp) != pairs:
                raise CheckError(f"{key}: expected {pairs} raw pairs, got {len(rp)}")
            for index, pair in enumerate(rp):
                if pair["pair"] != index or pair["order"] != ("DB" if index % 2 == 0 else "BD"):
                    raise CheckError(f"{key}: invalid pair sequence: {pair}")
                if any(not math.isfinite(pair[field]) or pair[field] <= 0 for field in ("direct_us", "batch_us")):
                    raise CheckError(f"{key}: invalid pair timing: {pair}")
            if sm["pairs"] != pairs or sm["stops"] != pf["stops"] or pf["iters"] <= 0:
                raise CheckError(f"{key}: inconsistent benchmark counts")
            for prefix in ("direct", "batch"):
                values = sorted(pair[f"{prefix}_us"] for pair in rp)
                mid = len(values) // 2
                median = values[mid] if len(values) % 2 else (values[mid - 1] + values[mid]) / 2
                p95 = values[(95 * len(values) + 99) // 100 - 1]
                for field, actual in ((f"{prefix}_median_us", median), (f"{prefix}_p95_us", p95)):
                    if not math.isfinite(sm[field]) or abs(sm[field] - actual) > 0.0011:
                        raise CheckError(f"{key}: {field} does not match raw pairs")
            d, b = sm["direct_median_us"], sm["batch_median_us"]
            if not math.isfinite(sm["speedup"]) or b <= 0.0005:
                raise CheckError(f"{key}: invalid speedup or insufficient timing precision")
            # Summaries and pairs are printed to three decimals; allow for that
            # quantization when checking the ratio of the unrounded medians.
            lower = (d - 0.0005) / (b + 0.0005) - 0.0005
            upper = (d + 0.0005) / (b - 0.0005) + 0.0005
            if not lower <= sm["speedup"] <= upper:
                raise CheckError(f"{key}: speedup does not match medians")
            if not pf["ok"] or pf["checksum"] != st["checksum"] or pf["stops"] != st["stops"]:
                raise CheckError(f"{key}: preflight/stats mismatch pf={pf} st={st}")
            if sm["scratch_allocs"] != 0 or pf["scratch_allocs"] != 0:
                raise CheckError(f"{key}: expected 0 scratch allocations, got {sm['scratch_allocs']}")
            if corpus in ("ascii", "japanese"):
                if not st["enum_used"]:
                    raise CheckError(f"{key}: expected fast-path enumeration to be enabled")
                if st["fallback_calls"] != 2:
                    raise CheckError(f"{key}: expected 2 endpoint fallback calls, got {st['fallback_calls']}")
            elif st["enum_used"] or st["fallback_calls"] != st["stops"]:
                raise CheckError(f"{key}: expected scalar lookup for mixed-direction runs, got {st}")

            # Require repeatable measured improvement on long plain rows (256, 1024, 4096).
            if corpus in ("ascii", "japanese") and sz >= 256:
                if not (sm["batch_median_us"] < sm["direct_median_us"] and sm["speedup"] > 1.5):
                    raise CheckError(
                        f"{key}: expected repeatable speedup > 1.5x on long plain row, got {sm}"
                    )
            if sm["batch_median_us"] >= sm["direct_median_us"]:
                adverse.append({"corpus": corpus, "units": sz, "speedup": sm["speedup"]})
            if sm["batch_p95_us"] >= sm["direct_p95_us"]:
                adverse.append({"corpus": corpus, "units": sz, "tail": "batch p95 >= direct p95"})

            bench_rows.append(
                {
                    "corpus": corpus,
                    "units": sz,
                    "stops": sm["stops"],
                    "pairs": sm["pairs"],
                    "enum_used": st["enum_used"],
                    "fallback_calls": st["fallback_calls"],
                    "scratch_allocs": sm["scratch_allocs"],
                    "checksum": st["checksum"],
                    "direct_median_us": sm["direct_median_us"],
                    "direct_p95_us": sm["direct_p95_us"],
                    "batch_median_us": sm["batch_median_us"],
                    "batch_p95_us": sm["batch_p95_us"],
                    "speedup": sm["speedup"],
                    "raw_pairs": rp,
                }
            )

    bench_report_path = r.evidence / "bench" / "report.json"
    bench_report_path.write_text(json.dumps({"rows": bench_rows, "adverse": adverse}, indent=2))
    r.report["bench"] = {
        "report": str(bench_report_path.relative_to(r.evidence)),
        "adverse": adverse,
        "summary": [
            {k: row[k] for k in ("corpus", "units", "stops", "fallback_calls", "scratch_allocs", "direct_median_us", "direct_p95_us", "batch_median_us", "batch_p95_us", "speedup")}
            for row in bench_rows
        ],
    }


def apply_exact_replacement(path: Path, old: str, new: str, label: str) -> str:
    src = path.read_text()
    count = src.count(old)
    if count != 1:
        raise CheckError(f"mutation {label}: expected 1 occurrence in {path.name}, found {count}")
    mutated = src.replace(old, new, 1)
    path.write_text(mutated)
    return src


def gate_mutations(r: Runner) -> None:
    # Build an isolated copy of `text/` with read-only symlinks to sibling deps so
    # repository files and verify.py's INPUTS snapshot are never touched.
    mut_repo = r.evidence / "mut" / "repo"
    mut_repo.mkdir()
    shutil.copytree(REPO / "text", mut_repo / "text")
    for sibling in ("metal", "paths", "vendor"):
        (mut_repo / sibling).symlink_to(REPO / sibling)

    mut_pos = mut_repo / "text" / "positions.odin"
    mut_line = mut_repo / "text" / "line.odin"
    mut_consumer_pkg = mut_repo / "text" / "positions" / "consumer"
    mut_text_pkg = mut_repo / "text"

    def build_and_run_consumer(tag: str, expect_fail: bool = False) -> tuple[int, str, str, Path]:
        bin_p = r.evidence / "mut" / f"consumer-{tag}"
        # Compilation MUST ALWAYS succeed (reject compilation failures as mutant controls).
        r.run(f"mut-build-{tag}", ["odin", "build", str(mut_consumer_pkg), "-vet", f"-out:{bin_p}"], cwd=mut_repo)
        return r.run(f"mut-run-{tag}", [str(bin_p)], expect_fail=expect_fail, cwd=mut_repo)

    def build_and_run_premature_test(tag: str, expect_fail: bool = False) -> tuple[int, str, str, Path]:
        bin_p = r.evidence / "mut" / f"premature-{tag}"
        r.run(
            f"mut-build-{tag}",
            [
                "odin",
                "build",
                str(mut_text_pkg),
                "-build-mode:test",
                "-vet",
                "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_NAMES=gekko_text.positions_atomic_no_premature_publication",
                f"-out:{bin_p}",
            ],
            cwd=mut_repo,
        )
        return r.run(f"mut-run-{tag}", [str(bin_p)], expect_fail=expect_fail, cwd=mut_repo)

    # 0. Clean passing baselines on isolated copy.
    _, base_c_out, _, _ = build_and_run_consumer("baseline", expect_fail=False)
    parse_consumer_marker(base_c_out, "mut-baseline-consumer")
    build_and_run_premature_test("baseline", expect_fail=False)

    results = {}

    # An independent driver must reject acceptance of conflicting edges. Compile
    # separately so a build failure cannot masquerade as a killed mutant.
    def regression_control(tag: str, expect_fail: bool = False) -> None:
        binary = r.evidence / "mut" / f"regression-{tag}"
        pkg = mut_repo / "text" / "positions" / "regression"
        r.run(f"mut-build-regression-{tag}", ["odin", "build", str(pkg), "-vet", f"-out:{binary}"], cwd=mut_repo)
        rc, out, err, log = r.run(f"mut-run-regression-{tag}", [str(binary)], expect_fail=expect_fail, cwd=mut_repo)
        if expect_fail:
            if rc != 1 or "REGRESSION_FAIL conflict" not in out + err:
                raise CheckError(f"conflict mutant: wrong failure (log: {log})")
        elif len(re.findall(rf"^POSITIONS_REGRESSION cases={REGRESSION_CASES}$", out, re.M)) != 1:
            raise CheckError(f"regression {tag}: missing marker (log: {log})")

    regression_control("baseline")
    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(mut_pos, "if !accepted {\n\t\t\tlp, ls, ok := direct_lookup", "if !accepted && i == 0 {\n\t\t\tlp, ls, ok := direct_lookup", "later_fallback")
        binary = r.evidence / "mut" / "regression-later-fallback"
        pkg = mut_repo / "text" / "positions" / "regression"
        r.run("mut-build-regression-later-fallback", ["odin", "build", str(pkg), "-vet", f"-out:{binary}"], cwd=mut_repo)
        rc, out, err, log = r.run("mut-run-regression-later-fallback", [str(binary)], expect_fail=True, cwd=mut_repo)
        if rc != 1 or "REGRESSION_FAIL mixed" not in out + err:
            raise CheckError(f"later fallback mutant: wrong failure (log: {log})")
    finally:
        mut_pos.write_text(orig_pos)
    regression_control("restored-later-fallback")
    results["later_fallback"] = {"exit": 1, "matched": "REGRESSION_FAIL mixed"}
    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(mut_pos,
            "if lo < len(c.units) && c.units[lo] == u {",
            "if false && lo < len(c.units) && c.units[lo] == u {", "sparse_lookup")
        binary = r.evidence / "mut" / "regression-sparse"
        pkg = mut_repo / "text" / "positions" / "regression"
        r.run("mut-build-regression-sparse", ["odin", "build", str(pkg), "-vet", f"-out:{binary}"], cwd=mut_repo)
        rc, out, err, log = r.run("mut-run-regression-sparse", [str(binary)], expect_fail=True, cwd=mut_repo)
        if rc != 1 or "REGRESSION_FAIL sparse" not in out + err:
            raise CheckError(f"sparse mutant: wrong failure (log: {log})")
    finally:
        mut_pos.write_text(orig_pos)
    regression_control("restored-sparse")
    results["sparse_lookup"] = {"exit": 1, "matched": "REGRESSION_FAIL sparse"}
    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(mut_pos,
            "transmute(u64)st.primary == transmute(u64)st.secondary &&",
            "true &&", "accept_conflict")
        regression_control("accept-conflict", expect_fail=True)
    finally:
        mut_pos.write_text(orig_pos)
    regression_control("restored")
    results["accept_conflict"] = {"exit": 1, "matched": "REGRESSION_FAIL conflict"}

    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(mut_pos,
            "transmute(u64)st.primary == transmute(u64)st.secondary &&",
            "st.primary == st.secondary &&", "numeric_zero_equality")
        binary = r.evidence / "mut" / "regression-numeric-zero"
        pkg = mut_repo / "text" / "positions" / "regression"
        r.run("mut-build-regression-numeric-zero", ["odin", "build", str(pkg), "-vet", f"-out:{binary}"], cwd=mut_repo)
        rc, out, err, log = r.run("mut-run-regression-numeric-zero", [str(binary)], expect_fail=True, cwd=mut_repo)
        if rc != 1 or "REGRESSION_FAIL signed_zero" not in out + err:
            raise CheckError(f"numeric zero mutant: wrong failure (log: {log})")
    finally:
        mut_pos.write_text(orig_pos)
    regression_control("restored-numeric-zero")
    results["numeric_zero_equality"] = {"exit": 1, "matched": "REGRESSION_FAIL signed_zero"}

    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(mut_pos,
            "if parent_index < b || parent_index >= end {",
            "if parent_index >= end {", "lower_bound")
        binary = r.evidence / "mut" / "regression-lower-bound"
        pkg = mut_repo / "text" / "positions" / "regression"
        r.run("mut-build-regression-lower-bound", ["odin", "build", str(pkg), "-vet", f"-out:{binary}"], cwd=mut_repo)
        rc, out, err, log = r.run("mut-run-regression-lower-bound", [str(binary)], expect_fail=True, cwd=mut_repo)
        if rc != 1 or "REGRESSION_FAIL below_origin" not in out + err:
            raise CheckError(f"lower bound mutant: wrong failure (log: {log})")
    finally:
        mut_pos.write_text(orig_pos)
    regression_control("restored-lower-bound")
    results["lower_bound"] = {"exit": 1, "matched": "REGRESSION_FAIL below_origin"}

    # 1. Wrong parent index mutation: omit `c.base` / `base` in parent lookups and edge projection.
    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(
            mut_pos,
            "lp, ls, ok := direct_lookup(direct_ctx, CF.Index(c.base + u))",
            "lp, ls, ok := direct_lookup(direct_ctx, CF.Index(u))",
            "wrong_index_finish",
        )
        apply_exact_replacement(
            mut_pos,
            "p, s, ok := direct_lookup(direct_ctx, CF.Index(base + u))",
            "p, s, ok := direct_lookup(direct_ctx, CF.Index(u))",
            "wrong_index_direct",
        )
        rc, out, err, log_p = build_and_run_consumer("wrong-index", expect_fail=True)
        diag = out + err
        if rc != 1 or not re.search(r"(PRIMARY_MISMATCH|SECONDARY_MISMATCH|WRONG_INDEX)", diag):
            raise CheckError(f"wrong_index mutant failed with wrong exit/diagnostic rc={rc} (log: {log_p})")
        if "ts_" not in diag and "gen_nonzero_" not in diag:
            raise CheckError(f"wrong_index mutant did not fail on a nonzero-origin case (log: {log_p})")
        results["wrong_index"] = {"exit": rc, "diagnostic": diag.strip().splitlines()[-1]}
    finally:
        mut_pos.write_text(orig_pos)
    _, rest_out, _, _ = build_and_run_consumer("restored-wrong-index", expect_fail=False)
    parse_consumer_marker(rest_out, "mut-restored-wrong-index")

    # 2. Lost secondary mutation: collapse secondary = primary and has_secondary = false.
    orig_pos = mut_pos.read_text()
    try:
        apply_exact_replacement(
            mut_pos,
            "\t\tc.stops[i] = Stop {\n\t\t\tbyte_offset   = byte_off,\n\t\t\tutf16_offset  = u,\n\t\t\tprimary       = p,\n\t\t\tsecondary     = s,\n\t\t\thas_secondary = abs(s - p) > 1e-6,\n\t\t}",
            "\t\t_ = s\n\t\tc.stops[i] = Stop {\n\t\t\tbyte_offset   = byte_off,\n\t\t\tutf16_offset  = u,\n\t\t\tprimary       = p,\n\t\t\tsecondary     = p,\n\t\t\thas_secondary = false,\n\t\t}",
            "lost_secondary_finish",
        )
        apply_exact_replacement(
            mut_pos,
            "\t\tstops[i] = Stop {\n\t\t\tbyte_offset   = byte_off,\n\t\t\tutf16_offset  = u,\n\t\t\tprimary       = p,\n\t\t\tsecondary     = s,\n\t\t\thas_secondary = abs(s - p) > 1e-6,\n\t\t}",
            "\t\t_ = s\n\t\tstops[i] = Stop {\n\t\t\tbyte_offset   = byte_off,\n\t\t\tutf16_offset  = u,\n\t\t\tprimary       = p,\n\t\t\tsecondary     = p,\n\t\t\thas_secondary = false,\n\t\t}",
            "lost_secondary_direct",
        )
        rc, out, err, log_p = build_and_run_consumer("lost-secondary", expect_fail=True)
        diag = out + err
        if rc != 1 or "LOST_SECONDARY" not in diag:
            raise CheckError(f"lost_secondary mutant failed with wrong exit/diagnostic rc={rc} (log: {log_p})")
        results["lost_secondary"] = {"exit": rc, "diagnostic": diag.strip().splitlines()[-1]}
    finally:
        mut_pos.write_text(orig_pos)
    _, rest_out, _, _ = build_and_run_consumer("restored-lost-secondary", expect_fail=False)
    parse_consumer_marker(rest_out, "mut-restored-lost-secondary")

    # 3. Premature publication mutation: publish line.stops before fill_caret_positions finishes.
    orig_line = mut_line.read_text()
    try:
        apply_exact_replacement(
            mut_line,
            "\tif ferr := fill_caret_positions(line.ct_line, .Source, 0, total16, units, stops, &line.table, direct_ctx, direct_lookup); ferr != .None {\n\t\tdelete(stops, alloc)\n\t\treturn ferr\n\t}\n\tline.stops = stops\n\treturn .None",
            "\tline.stops = stops\n\tif ferr := fill_caret_positions(line.ct_line, .Source, 0, total16, units, stops, &line.table, direct_ctx, direct_lookup); ferr != .None {\n\t\treturn ferr\n\t}\n\treturn .None",
            "premature_publication",
        )
        rc, out, err, log_p = build_and_run_premature_test("premature-pub", expect_fail=True)
        diag = out + err
        if rc != 1 or "PREMATURE_PUBLICATION" not in diag:
            raise CheckError(f"premature_publication mutant failed with wrong exit/diagnostic rc={rc} (log: {log_p})")
        if "leaked" in diag.lower() or "bad free" in diag.lower():
            raise CheckError(f"premature_publication mutant triggered unrelated memory diagnostic (log: {log_p})")
        results["premature_publication"] = {"exit": rc, "matched": "PREMATURE_PUBLICATION"}
    finally:
        mut_line.write_text(orig_line)
    build_and_run_premature_test("restored-premature-pub", expect_fail=False)

    r.report["mutations"] = results


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <private-output-dir>", file=sys.stderr)
        return 2
    out_dir = Path(sys.argv[1])
    before_hashes = contract_hashes()
    runner = Runner(out_dir)
    try:
        gate_tools(runner)
        gate_replay_controls(runner)
        gate_consumer(runner)
        gate_independent_regression(runner)
        gate_bench_and_stats(runner)
        gate_mutations(runner)
        after_hashes = contract_hashes()
        if before_hashes != after_hashes:
            raise CheckError("contract files changed during check.py")
        runner.report["commands"] = runner.commands
        report_path = runner.evidence / "report.json"
        report_path.write_text(json.dumps(runner.report, indent=2))
        say(f"REPORT {report_path}")
        say("CARET_POSITIONS_OK")
        return 0
    except CheckError as exc:
        print(f"CHECK_FAIL: {exc}", file=sys.stderr, flush=True)
        return 1
    finally:
        runner.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())
