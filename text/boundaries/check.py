#!/usr/bin/env python3
"""Independent verification suite for native caret boundaries (text/boundaries/design.md).

Usage:
  mise exec -- python -B text/boundaries/check.py <fresh-evidence-dir>

Gates (every gate fails closed; nothing in the repository tree is modified):
  1. tools      Verify pinned macOS toolchain (Odin dev-2026-12, Lean, Quint, Raven)
  2. lean_diff  Build fresh oleans in <out>, evaluate Gekko.Text.Caret.vectors with Lean,
                compare every row and length against real Odin index_table_init +
                caret_stop_units and independently check public caret_boundaries
  3. replay_neg Run production replay driver on a valid trace (pass) and on corrupted
                traces (exact rejection at the corrupted step and field, zero leaks)
  4. mutation   Copy package into <out>, run original (pass), semantic mutant dropping
                the final unit (exact length mismatch), and restored (pass)
  5. regression Public consumer (text/boundaries/consumer) in each selected mode:
                caret_boundaries vs the line_init/line_stops oracle (named matrix plus
                >=100 generated combinations), validation matrix, malformed native
                ranges, allocator-failure sweep through success, ownership/reuse;
                exactly one CARET_EQUIVALENT line with cases>=100, zero leaks/bad frees
  6. regression_mutations
                Isolated copies of the package, consumer rebuilt per mutant:
                value+1 offset mutant, hard-break validation dropped, and a leaked
                copy on success; each requires the exact intended diagnostic and
                exit, plus original pass and restored pass
  7. guard      Static transitive call-graph inspection across text/*.odin plus
                dead-stripped standalone probe nm -u symbol guard (with bench positive control)
  8. bench      Optimized (-o:speed) paired alternating benchmarks (>=11 pairs/corpus,
                separate warmups, checksummed offset consumption, raw/median/p95/ratios,
                strictly lower new median on 4096 ASCII and long Japanese)

Prints CARET_BOUNDARIES_OK once on stdout only after every gate passes.
"""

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
sys.path.append(str(REPO / "scripts"))
import fault_controls
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
PKG_DIR = REPO / "text" / "boundaries"
CONTRACT_FILES = ("design.md", "Caret.lean", "boundary.qnt")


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
    def __init__(self, evidence_dir: Path):
        os.chdir(REPO)
        if not evidence_dir.exists():
            evidence_dir.mkdir(parents=True, exist_ok=True)
        if not evidence_dir.is_dir():
            raise CheckError(f"evidence path is not a directory: {evidence_dir}")
        if any(evidence_dir.iterdir()):
            raise CheckError(f"evidence directory must be fresh/empty: {evidence_dir}")
        self.evidence = evidence_dir.resolve()
        for sub in ("logs", "bin", "lean", "replay-ctrl", "mut", "mut2", "consumer", "probe", "bench"):
            (self.evidence / sub).mkdir()

        # Resolve hashed Odin build root before modifying any environment variables.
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
        check_tools.use_pinned_lean(REPO, env)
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
        if not expect_fail:
            argv = odin_build.shared(argv, cwd or REPO)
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
    if not (raven_output.RAVEN).is_file():
        raise CheckError("missing bin/raven; run `mise run build:raven` first")
    for tool in ("odin", "lean", "quint", "nm", "otool", "sw_vers", "sysctl"):
        if shutil.which(tool, path=r.env.get("PATH")) is None:
            raise CheckError(f"missing required tool: {tool}")
    _, odin_v, _, _ = r.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in odin_v:
        raise CheckError(f"expected Odin dev-2026-12, got {odin_v.strip()!r}")
    _, lean_v, _, _ = r.run("lean-version", ["lean", "--version"])
    _, quint_v, _, _ = r.run("quint-version", ["quint", "--version"])
    _, os_v, _, _ = r.run("sw-vers", ["sw_vers"])
    _, cpu_v, _, _ = r.run("sysctl", ["sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize"])
    r.report["versions"] = {
        "odin": odin_v.strip(),
        "lean": lean_v.strip(),
        "quint": quint_v.strip(),
        "os": "; ".join(line.strip() for line in os_v.splitlines() if line.strip()),
        "machine": "; ".join(line.strip() for line in cpu_v.splitlines() if line.strip()),
    }


def parse_csv_ints(text: str) -> list[int]:
    if not text.strip():
        return []
    return [int(tok) for tok in text.strip().split(",")]


def gate_lean_differential(r: Runner) -> None:
    olean_dir = r.evidence / "lean" / "olean"
    olean_dir.mkdir()
    lean_env = dict(r.env, RAVEN_LEAN_OLEAN=str(olean_dir), LEAN_PATH=str(olean_dir))

    r.run("lean-olean", ["bin/raven", "lean", "olean", "text/boundaries/Caret.lean"], env=lean_env)
    for rel in ("text/Index.olean", "text/boundaries/Caret.olean"):
        if not (olean_dir / rel).is_file():
            raise CheckError(f"expected published olean missing: {rel}")

    eval_lean = r.evidence / "lean" / "eval_vectors.lean"
    eval_lean.write_text(
        """import text.boundaries.Caret

def fmtList (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

def main : IO Unit := do
  let vs := Gekko.Text.Caret.vectors
  IO.println s!"COUNT {vs.length}"
  for (v, idx) in vs.zipIdx do
    IO.println s!"LEAN {idx} {fmtList v}"
"""
    )
    _, lean_out, _, _ = r.run("lean-eval-vectors", ["lean", "--run", str(eval_lean)], env=lean_env)

    lean_count = None
    lean_rows: dict[int, list[int]] = {}
    for line in lean_out.splitlines():
        if line.startswith("COUNT "):
            lean_count = int(line.split()[1])
        elif line.startswith("LEAN "):
            parts = line.split(" ", 2)
            idx = int(parts[1])
            if idx in lean_rows:
                raise CheckError(f"duplicate Lean vector row {idx}")
            lean_rows[idx] = parse_csv_ints(parts[2])
    if lean_count != 5 or set(lean_rows.keys()) != {0, 1, 2, 3, 4}:
        raise CheckError(f"unexpected Lean vector rows: count={lean_count} keys={sorted(lean_rows)}")

    diff_bin = r.evidence / "bin" / "lean-diff"
    r.run("lean-diff-build", ["odin", "build", "text/boundaries/lean_diff", "-vet", f"-out:{diff_bin}"])
    _, odin_out, _, _ = r.run("lean-diff-run", [str(diff_bin)])

    filter_rows: dict[int, list[int]] = {}
    public_rows: dict[int, list[int]] = {}
    mem_ok = False
    for line in odin_out.splitlines():
        if line.startswith("FILTER "):
            parts = line.split(" ", 2)
            idx = int(parts[1])
            if idx in filter_rows:
                raise CheckError(f"duplicate Odin FILTER row {idx}")
            filter_rows[idx] = parse_csv_ints(parts[2])
        elif line.startswith("PUBLIC "):
            parts = line.split(" ", 2)
            idx = int(parts[1])
            if idx in public_rows:
                raise CheckError(f"duplicate Odin PUBLIC row {idx}")
            public_rows[idx] = parse_csv_ints(parts[2])
        elif line.strip() == "MEM leaks=0 bad_frees=0":
            mem_ok = True

    if not mem_ok:
        raise CheckError("lean-diff did not confirm zero leaks and zero bad frees")
    if set(filter_rows.keys()) != set(lean_rows.keys()):
        raise CheckError(f"FILTER row set mismatch: odin={sorted(filter_rows)} lean={sorted(lean_rows)}")
    if set(public_rows.keys()) != {0, 1, 2, 3, 4}:
        raise CheckError(f"PUBLIC row set mismatch: {sorted(public_rows)}")

    for idx in range(5):
        if len(filter_rows[idx]) != len(lean_rows[idx]) or filter_rows[idx] != lean_rows[idx]:
            raise CheckError(
                f"Lean vs Odin filter mismatch at row {idx}: lean={lean_rows[idx]} odin={filter_rows[idx]}"
            )
    # Public API with real native CF segmentation matches rows 0..3 and does not omit index 1 on "abc" (row 4).
    for idx in range(4):
        if public_rows[idx] != lean_rows[idx]:
            raise CheckError(
                f"Lean vs public caret_boundaries mismatch at row {idx}: lean={lean_rows[idx]} pub={public_rows[idx]}"
            )
    if public_rows[4] != [0, 1, 2, 3]:
        raise CheckError(f"public caret_boundaries on 'abc' expected [0,1,2,3], got {public_rows[4]}")
    if lean_rows[4] != [0, 2, 3]:
        raise CheckError(f"synthetic omission vector 4 expected [0,2,3], got {lean_rows[4]}")

    r.report["lean_differential"] = {
        "rows_compared": 5,
        "lean_vectors": [lean_rows[i] for i in range(5)],
        "odin_filter": [filter_rows[i] for i in range(5)],
        "odin_public": [public_rows[i] for i in range(5)],
    }
    say("LEAN_DIFF ok rows=5")


def gate_replay_negative_control(r: Runner) -> None:
    replay_bin = r.evidence / "bin" / "replay"
    r.run("replay-build", ["odin", "build", "text/boundaries/replay", "-vet", f"-out:{replay_bin}"])

    ctrl_dir = r.evidence / "replay-ctrl"
    r.run(
        "replay-ctrl-gen",
        [
            "quint",
            "run",
            "text/boundaries/boundary.qnt",
            "--backend",
            "rust",
            "--invariant",
            "safe",
            "--max-samples",
            "5",
            "--n-traces",
            "5",
            "--max-steps",
            "60",
            "--seed",
            "12345",
            "--out-itf",
            str(ctrl_dir / "{seq}.itf.json"),
            "--verbosity",
            "1",
        ],
    )
    traces = sorted(ctrl_dir.glob("*.itf.json"))
    if len(traces) != 5:
        raise CheckError(f"expected 5 control traces, got {len(traces)}")

    # Choose a trace and a non-initial step where live == 1 and len(units) >= 2.
    chosen_trace = None
    chosen_step = None
    chosen_data = None
    for tr in traces:
        data = json.loads(tr.read_text())
        for idx, st in enumerate(data["states"]):
            if idx > 0 and st.get("live") == {"#bigint": "1"} or (idx > 0 and st.get("live") == 1):
                if len(st.get("units", [])) >= 2:
                    chosen_trace = tr
                    chosen_step = idx
                    chosen_data = data
                    break
        if chosen_trace is not None:
            break
    if chosen_trace is None or chosen_step is None or chosen_data is None:
        raise CheckError("could not find a live step with >=2 units in generated traces")

    # Baseline pass on the unmodified trace.
    _, out_ok, _, _ = r.run("replay-ctrl-baseline", [str(replay_bin), str(chosen_trace)])
    if out_ok.strip() != "Replayed 1 traces":
        raise CheckError(f"replay baseline unexpected output: {out_ok!r}")

    def bump_itf_int(val, delta: int):
        if isinstance(val, dict) and "#bigint" in val:
            return {"#bigint": str(int(val["#bigint"]) + delta)}
        return int(val) + delta

    # Negative control 1: corrupt `units` at chosen_step.
    bad_units = json.loads(json.dumps(chosen_data))
    bad_units["states"][chosen_step]["units"][-1] = bump_itf_int(
        bad_units["states"][chosen_step]["units"][-1], 1
    )
    bad_units_path = ctrl_dir / "corrupt-units.itf.json"
    bad_units_path.write_text(json.dumps(bad_units))
    rc1, _, err1, log1 = r.run(
        "replay-ctrl-corrupt-units",
        [str(replay_bin), str(bad_units_path)],
        expect_fail=True,
    )
    if rc1 != 1:
        raise CheckError(f"corrupt-units expected exit 1 (mismatch, zero leaks), got {rc1} ({log1})")
    if f"step {chosen_step} " not in err1 or "field units:" not in err1:
        raise CheckError(
            f"corrupt-units did not report step {chosen_step} and field units ({log1}): {err1.strip()}"
        )
    if "memory error" in err1.lower():
        raise CheckError(f"corrupt-units leaked memory on divergence ({log1})")

    # Negative control 2: corrupt `calls` at chosen_step.
    bad_calls = json.loads(json.dumps(chosen_data))
    bad_calls["states"][chosen_step]["calls"] = bump_itf_int(
        bad_calls["states"][chosen_step]["calls"], 1
    )
    bad_calls_path = ctrl_dir / "corrupt-calls.itf.json"
    bad_calls_path.write_text(json.dumps(bad_calls))
    rc2, _, err2, log2 = r.run(
        "replay-ctrl-corrupt-calls",
        [str(replay_bin), str(bad_calls_path)],
        expect_fail=True,
    )
    if rc2 != 1:
        raise CheckError(f"corrupt-calls expected exit 1 (mismatch, zero leaks), got {rc2} ({log2})")
    if f"step {chosen_step} " not in err2 or "field calls:" not in err2:
        raise CheckError(
            f"corrupt-calls did not report step {chosen_step} and field calls ({log2}): {err2.strip()}"
        )
    if "memory error" in err2.lower():
        raise CheckError(f"corrupt-calls leaked memory on divergence ({log2})")

    r.report["replay_negative_control"] = {
        "trace": chosen_trace.name,
        "step": chosen_step,
        "corrupted_fields": ["units", "calls"],
    }
    say(f"REPLAY_NEG_CONTROL ok step={chosen_step} fields=units,calls")


HARD_BREAK_ANCHOR = "\t\tif is_hard_break(r) {\n\t\t\treturn .Hard_Break\n\t\t}\n"

IMPORT_ANCHOR = 'import text "../.."'

RETURN_ANCHOR = "return caret_stop_units(text, &table, native, allocator)"


def gate_semantic_mutation(r: Runner) -> None:
    mut_root = r.evidence / "mut"
    ws = mut_root / "workspace"
    ws.mkdir()
    for pkg in ("metal", "text", "text_index"):
        shutil.copytree(
            REPO / pkg,
            ws / pkg,
            ignore=shutil.ignore_patterns(
                "__pycache__", "*.olean", "*_test.odin", "boundaries", "emphasis", "bench*"
            ),
        )

    harness_dir = mut_root / "harness"
    harness_dir.mkdir()
    (harness_dir / "main.odin").write_text(
        """#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import text "../workspace/text"

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Case :: struct {
		name: string,
		s:    string,
	}
	cases := [5]Case {
		{"empty", ""},
		{"abc", "abc"},
		{"emoji", "a😀b"},
		{"decomposed", "e\u0301x"},
		{"flags", "🇯🇵🇺🇸"},
	}

	mismatch := false
	for c in cases {
		line: text.Line
		if lerr := text.line_init(&line, c.s, "", 16.0, alloc); lerr != .None {
			fmt.eprintfln("line_init %s failed: %v", c.name, lerr)
			os.exit(2)
		}
		units, uerr := text.caret_boundaries(c.s, alloc)
		if uerr != .None {
			text.line_destroy(&line)
			fmt.eprintfln("caret_boundaries %s failed: %v", c.name, uerr)
			os.exit(2)
		}
		stops := text.line_stops(&line)
		if len(units) != len(stops) {
			fmt.eprintfln("MISMATCH_LEN case=%s got=%d want=%d", c.name, len(units), len(stops))
			mismatch = true
		} else {
			for i in 0 ..< len(units) {
				if units[i] != stops[i].utf16_offset {
					fmt.eprintfln("MISMATCH_VAL case=%s index=%d got=%d want=%d", c.name, i, units[i], stops[i].utf16_offset)
					mismatch = true
					break
				}
			}
		}
		delete(units, alloc)
		text.line_destroy(&line)
		if mismatch {
			break
		}
	}

	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("MEM_ERR leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
		os.exit(3)
	}
	if mismatch {
		os.exit(1)
	}
	fmt.println("MUTATION_HARNESS_OK")
}
"""
    )

    boundaries_copy = ws / "text" / "boundaries.odin"
    orig_src = boundaries_copy.read_text()
    anchor = RETURN_ANCHOR
    if orig_src.count(anchor) != 1:
        raise CheckError(f"mutation anchor occurred {orig_src.count(anchor)} times in boundaries.odin")

    # 1. Original pass.
    orig_bin = r.evidence / "bin" / "mut-original"
    r.run("mut-original-build", ["odin", "build", str(harness_dir), "-vet", f"-out:{orig_bin}"])
    _, out_orig, _, _ = r.run("mut-original-run", [str(orig_bin)])
    if out_orig.strip() != "MUTATION_HARNESS_OK":
        raise CheckError(f"original mutation harness failed: {out_orig!r}")

    # 2. Semantic mutant: drop the final returned unit (keeping memory clean).
    mutant_code = """res, rerr := caret_stop_units(text, &table, native, allocator)
	if rerr == .None && len(res) > 1 {
		trimmed, terr := make([]int, len(res) - 1, allocator)
		if terr != nil {
			delete(res, allocator)
			return nil, .Allocation
		}
		copy(trimmed, res[:len(res) - 1])
		delete(res, allocator)
		return trimmed, .None
	}
	return res, rerr"""
    boundaries_copy.write_text(orig_src.replace(anchor, mutant_code, 1))

    mut_bin = r.evidence / "bin" / "mut-mutant"
    r.run("mut-mutant-build", ["odin", "build", str(harness_dir), "-vet", f"-out:{mut_bin}"])
    rc_mut, out_mut, err_mut, log_mut = r.run("mut-mutant-run", [str(mut_bin)], expect_fail=True)
    if rc_mut != 1:
        raise CheckError(f"mutant expected exit 1 (semantic mismatch), got {rc_mut} ({log_mut})")
    if "MISMATCH_LEN case=abc got=3 want=4" not in err_mut:
        raise CheckError(f"mutant failed for unexpected reason ({log_mut}): {err_mut.strip()!r}")
    if "MEM_ERR" in err_mut or "MUTATION_HARNESS_OK" in out_mut:
        raise CheckError(f"mutant produced unrelated diagnostics ({log_mut})")

    # 3. Restored pass.
    boundaries_copy.write_text(orig_src)
    if boundaries_copy.read_text() != orig_src:
        raise CheckError("failed to restore copied boundaries.odin")
    rest_bin = r.evidence / "bin" / "mut-restored"
    r.run("mut-restored-build", ["odin", "build", str(harness_dir), "-vet", f"-out:{rest_bin}"])
    _, out_rest, _, _ = r.run("mut-restored-run", [str(rest_bin)])
    if out_rest.strip() != "MUTATION_HARNESS_OK":
        raise CheckError(f"restored mutation harness failed: {out_rest!r}")

    r.report["semantic_mutation"] = {
        "mutant": "drop final returned unit",
        "original": "pass",
        "mutant_diagnostic": err_mut.strip(),
        "restored": "pass",
    }
    say(f"SEMANTIC_MUTATION ok diagnostic={err_mut.strip()}")


def parse_consumer_output(out: str, label: str) -> dict:
    equiv_lines = [l.strip() for l in out.splitlines() if l.strip().startswith("CARET_EQUIVALENT ")]
    if len(equiv_lines) != 1:
        raise CheckError(f"{label}: expected exactly one CARET_EQUIVALENT line, got {len(equiv_lines)}")
    m = re.fullmatch(r"CARET_EQUIVALENT cases=(\d+) leaks=0 bad_frees=0", equiv_lines[0])
    if not m:
        raise CheckError(f"{label}: malformed CARET_EQUIVALENT line: {equiv_lines[0]!r}")
    cases = int(m.group(1))
    if cases < 100:
        raise CheckError(f"{label}: CARET_EQUIVALENT cases={cases}, expected >=100")
    both_lines = [l.strip() for l in out.splitlines() if l.strip().startswith("BOTH_FAIL ")]
    if len(both_lines) != 1:
        raise CheckError(f"{label}: expected exactly one BOTH_FAIL line, got {len(both_lines)}")
    bm = re.fullmatch(r"BOTH_FAIL cases=(\d+)", both_lines[0])
    if not bm:
        raise CheckError(f"{label}: malformed BOTH_FAIL line: {both_lines[0]!r}")
    sweep_lines = [l.strip() for l in out.splitlines() if l.strip().startswith("SWEEP_OK ")]
    if len(sweep_lines) != 1:
        raise CheckError(f"{label}: expected exactly one SWEEP_OK line, got {len(sweep_lines)}")
    sm = re.fullmatch(r"SWEEP_OK attempts=(\d+)", sweep_lines[0])
    if not sm:
        raise CheckError(f"{label}: malformed SWEEP_OK line: {sweep_lines[0]!r}")
    attempts = int(sm.group(1))
    if attempts < 2:
        raise CheckError(f"{label}: allocator sweep attempts={attempts}, expected >=2 (failures then success)")
    return {"cases": cases, "both_fail": int(bm.group(1)), "sweep_attempts": attempts}


def gate_regression(r: Runner) -> None:
    results: dict[str, dict] = {}
    modes = dict(check_modes.select(("debug", []), ("speed", ["-o:speed"])))
    for mode, extra in modes.items():
        consumer_bin = r.evidence / "bin" / f"consumer-{mode}"
        r.run(
            f"consumer-{mode}-build",
            ["odin", "build", "text/boundaries/consumer", "-vet", *extra, f"-out:{consumer_bin}"],
        )
        _, out, _, log_path = r.run(f"consumer-{mode}-run", [str(consumer_bin)])
        parsed = parse_consumer_output(out, f"consumer {mode}")
        parsed["log"] = str(log_path.relative_to(r.evidence))
        results[mode] = parsed
        say(
            f"CONSUMER {mode} ok cases={parsed['cases']} both_fail={parsed['both_fail']} "
            f"sweep_attempts={parsed['sweep_attempts']}"
        )
    for mode in list(modes)[1:]:
        for field, what in (("cases", "case count"), ("both_fail", "both-fail count"),
                            ("sweep_attempts", "sweep attempts")):
            if results[mode][field] != results["debug"][field]:
                raise CheckError(
                    f"consumer {what} differs by mode: debug={results['debug'][field]} {mode}={results[mode][field]}"
                )
    r.report["regression"] = results
    say(
        f"REGRESSION ok cases={results['debug']['cases']} both_fail={results['debug']['both_fail']} "
        f"sweep_attempts={results['debug']['sweep_attempts']}"
    )


def gate_regression_mutations(r: Runner) -> None:
    mut_root = r.evidence / "mut2"
    ws = mut_root / "workspace"
    ws.mkdir()
    for pkg in ("metal", "text", "text_index"):
        shutil.copytree(
            REPO / pkg,
            ws / pkg,
            ignore=shutil.ignore_patterns(
                "__pycache__", "*.olean", "*_test.odin", "boundaries", "emphasis", "bench*"
            ),
        )

    consumer_dir = mut_root / "consumer"
    consumer_dir.mkdir()
    consumer_src = (PKG_DIR / "consumer" / "main.odin").read_text()
    import_anchor = IMPORT_ANCHOR
    if consumer_src.count(import_anchor) != 1:
        raise CheckError(f"consumer import anchor occurred {consumer_src.count(import_anchor)} times")
    (consumer_dir / "main.odin").write_text(
        consumer_src.replace(import_anchor, 'import text "../workspace/text"', 1)
    )

    def build_and_run(tag: str, expect_fail: bool = False) -> tuple[int, str, str, Path]:
        mut_bin = r.evidence / "bin" / f"regmut-{tag}"
        r.run(f"regmut-{tag}-build", ["odin", "build", str(consumer_dir), "-vet", f"-out:{mut_bin}"])
        return r.run(f"regmut-{tag}-run", [str(mut_bin)], expect_fail=expect_fail)

    boundaries_copy = ws / "text" / "boundaries.odin"
    index_copy = ws / "text_index" / "index.odin"
    orig_boundaries = boundaries_copy.read_text()
    orig_index = index_copy.read_text()

    _, out_orig, _, _ = build_and_run("original")
    parse_consumer_output(out_orig, "regmut original")

    return_anchor = RETURN_ANCHOR
    if orig_boundaries.count(return_anchor) != 1:
        raise CheckError(
            f"regression mutation anchor occurred {orig_boundaries.count(return_anchor)} times in boundaries.odin"
        )
    hard_break_anchor = HARD_BREAK_ANCHOR
    if orig_index.count(hard_break_anchor) != 1:
        raise CheckError(
            f"regression mutation anchor occurred {orig_index.count(hard_break_anchor)} times in text_index/index.odin"
        )

    mutants = [
        {
            "name": "value_plus_one",
            "target": boundaries_copy,
            "orig": orig_boundaries,
            "anchor": return_anchor,
            "replacement": """res0, rerr0 := caret_stop_units(text, &table, native, allocator)
	if rerr0 == .None {
		for &v in res0 {
			v += 1
		}
	}
	return res0, rerr0""",
            "exit": 1,
            "diagnostic": "EQUIV_MISMATCH_VAL case=empty index=0 got=1 want=0",
        },
        {
            "name": "hard_break_dropped",
            "target": index_copy,
            "orig": orig_index,
            "anchor": hard_break_anchor,
            "replacement": "",
            "exit": 1,
            "diagnostic": "VALIDATION_MISMATCH case=hard_break_lf want=Hard_Break got=None non_nil=true",
        },
        {
            "name": "leaked_copy",
            "target": boundaries_copy,
            "orig": orig_boundaries,
            "anchor": return_anchor,
            "replacement": """res1, rerr1 := caret_stop_units(text, &table, native, allocator)
	if rerr1 == .None && len(res1) > 0 {
		leaked, lerr1 := make([]int, len(res1), allocator)
		if lerr1 == nil {
			copy(leaked, res1)
			leaked[0] = res1[0]
		}
	}
	return res1, rerr1""",
            "exit": 3,
            "diagnostic": "MEM_ERR case=empty leaks=1 bad_frees=0",
        },
    ]

    mutation_report = []
    for mut in mutants:
        target: Path = mut["target"]
        target.write_text(mut["orig"].replace(mut["anchor"], mut["replacement"], 1))
        rc, out_mut, err_mut, log_mut = build_and_run(f"{mut['name']}-mutant", expect_fail=True)
        if rc != mut["exit"]:
            raise CheckError(f"mutant {mut['name']}: expected exit {mut['exit']}, got {rc} ({log_mut})")
        if mut["diagnostic"] not in err_mut:
            raise CheckError(
                f"mutant {mut['name']} failed for unexpected reason ({log_mut}): {err_mut.strip()!r}"
            )
        if "CARET_EQUIVALENT" in out_mut:
            raise CheckError(f"mutant {mut['name']} printed CARET_EQUIVALENT despite failing ({log_mut})")
        if mut["exit"] == 1 and "MEM_ERR" in err_mut:
            raise CheckError(f"mutant {mut['name']} reported a memory error instead of its semantic diagnostic ({log_mut})")
        if mut["exit"] == 3 and "EQUIV_" in err_mut:
            raise CheckError(f"mutant {mut['name']} reported an equivalence error instead of the leak ({log_mut})")

        target.write_text(mut["orig"])
        if target.read_text() != mut["orig"]:
            raise CheckError(f"failed to restore copied {target.name} after mutant {mut['name']}")
        _, out_rest, _, _ = build_and_run(f"{mut['name']}-restored")
        parse_consumer_output(out_rest, f"regmut {mut['name']} restored")

        mutation_report.append(
            {
                "mutant": mut["name"],
                "target": str(target.relative_to(ws)),
                "expected_exit": mut["exit"],
                "diagnostic": mut["diagnostic"],
                "original": "pass",
                "restored": "pass",
            }
        )
        say(f"REGRESSION_MUTATION ok mutant={mut['name']} exit={mut['exit']} diagnostic={mut['diagnostic']}")

    r.report["regression_mutations"] = mutation_report


def strip_odin_comments_and_strings(src: str) -> str:
    """Replace comments and string literals with spaces while preserving line structure and braces."""
    out = []
    i = 0
    n = len(src)
    block_depth = 0
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue
        if ch == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if ch == '"':
            out.append(" ")
            i += 1
            while i < n:
                if src[i] == "\\":
                    out.append("  ")
                    i += 2
                elif src[i] == '"':
                    out.append(" ")
                    i += 1
                    break
                else:
                    out.append("\n" if src[i] == "\n" else " ")
                    i += 1
            continue
        if ch == "`":
            out.append(" ")
            i += 1
            while i < n:
                if src[i] == "`":
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
            continue
        if ch == "'":
            out.append(" ")
            i += 1
            while i < n:
                if src[i] == "\\":
                    out.append("  ")
                    i += 2
                elif src[i] == "'":
                    out.append(" ")
                    i += 1
                    break
                else:
                    out.append(" ")
                    i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def extract_package_procs(pkg_dir: Path) -> dict[str, tuple[str, str]]:
    """Extract top-level `name :: proc(...) { body }` across non-test *.odin files."""
    procs: dict[str, tuple[str, str]] = {}
    proc_re = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*::\s*proc\b", re.M)
    for path in sorted(pkg_dir.glob("*.odin")):
        if path.name.endswith("_test.odin"):
            continue
        raw = path.read_text()
        if "#+test" in raw.partition("package ")[0]:
            continue
        clean = strip_odin_comments_and_strings(raw)
        for m in proc_re.finditer(clean):
            name = m.group(1)
            # Find opening brace of the procedure body.
            pos = clean.find("{", m.end())
            if pos < 0:
                continue
            depth = 0
            end = pos
            while end < len(clean):
                if clean[end] == "{":
                    depth += 1
                elif clean[end] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            procs[name] = (path.name, clean[pos : end + 1])
    return procs


def gate_no_shaping_guard(r: Runner, bench_bin: Path) -> None:
    # 1. Static direct import check on text/boundaries.odin.
    b_src = (REPO / "text" / "boundaries.odin").read_text()
    imports = set(re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', b_src, re.M))
    allowed_imports = {"core:sys/darwin/CoreFoundation"}
    extra_imports = imports - allowed_imports
    if extra_imports:
        raise CheckError(f"text/boundaries.odin has unexpected imports: {sorted(extra_imports)}")

    # 2. Static transitive call-graph inspection across text/*.odin.
    procs = extract_package_procs(REPO / "text")
    procs.update(extract_package_procs(REPO / "text_index"))
    if "caret_boundaries" not in procs:
        raise CheckError("caret_boundaries not found in text/*.odin")

    visited: list[str] = []
    seen: set[str] = set()
    queue = ["caret_boundaries"]
    call_re = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(")
    forbidden_tokens = (
        "CT.",
        "CG.",
        "MTL.",
        "metal.",
        "LineGetOffsetForStringIndex",
        "LineCreateWithAttributedString",
        "LineGetStringIndexForPosition",
        "LineGetTypographicBounds",
        "FontCreate",
        "line_init",
        "make_ct_line",
        "build_stops",
        "create_font",
        "rasterize",
    )
    while queue:
        fn = queue.pop(0)
        if fn in seen:
            continue
        seen.add(fn)
        visited.append(fn)
        filename, body = procs[fn]
        for tok in forbidden_tokens:
            if tok in body:
                raise CheckError(
                    f"static guard failed: reachable proc {fn} ({filename}) references forbidden {tok!r}"
                )
        for callee in call_re.findall(body):
            if callee in procs and callee not in seen:
                queue.append(callee)

    # 3. Executable standalone probe + dead-stripped binary symbol check.
    probe_dir = r.evidence / "probe"
    rel_text = os.path.relpath(REPO / "text", probe_dir)
    (probe_dir / "main.odin").write_text(
        f"""#+build darwin
package main

import "core:fmt"
import "core:os"
import text "{rel_text}"

main :: proc() {{
	units, err := text.caret_boundaries("a😀b e\u0301x 🇯🇵🇺🇸")
	if err != .None {{
		fmt.eprintfln("probe caret_boundaries failed: %v", err)
		os.exit(1)
	}}
	defer delete(units)
	fmt.printfln("PROBE_OK count=%d last=%d", len(units), units[len(units) - 1])
}}
"""
    )
    probe_bin = r.evidence / "bin" / "probe"
    r.run(
        "probe-build",
        [
            "odin",
            "build",
            str(probe_dir),
            "-vet",
            f"-o:{check_modes.binary_mode()}",
            "-extra-linker-flags:-dead_strip",
            f"-out:{probe_bin}",
        ],
    )
    _, probe_out, _, _ = r.run("probe-run", [str(probe_bin)])
    if not probe_out.strip().startswith("PROBE_OK count="):
        raise CheckError(f"probe did not report PROBE_OK: {probe_out!r}")

    _, nm_probe, _, _ = r.run("probe-nm", ["nm", "-u", str(probe_bin)])
    probe_syms = {line.strip().split()[-1] for line in nm_probe.splitlines() if line.strip()}
    bad_sym_re = re.compile(r"^_?(?:CT[A-Z]|kCT[A-Z]|CG[A-Z]|MTLCreate)")
    forbidden_found = sorted(s for s in probe_syms if bad_sym_re.match(s))
    if forbidden_found:
        raise CheckError(f"dead-stripped probe references CoreText/CoreGraphics/Metal symbols: {forbidden_found}")

    # Positive control on the symbol guard: bench binary links line_init and MUST reference CT symbols.
    _, nm_bench, _, _ = r.run("bench-nm-control", ["nm", "-u", str(bench_bin)])
    bench_syms = {line.strip().split()[-1] for line in nm_bench.splitlines() if line.strip()}
    for required_ct in ("_CTLineGetOffsetForStringIndex", "_CTLineCreateWithAttributedString"):
        if required_ct not in bench_syms:
            raise CheckError(
                f"symbol guard positive control failed: {required_ct} not found in bench binary"
            )

    _, otool_probe, _, _ = r.run("probe-otool", ["otool", "-L", str(probe_bin)])
    libs = [line.split()[0] for line in otool_probe.splitlines()[1:] if line.strip()]
    foreign_libs = [l for l in libs if not (l.startswith("/System/") or l.startswith("/usr/lib/"))]
    if foreign_libs:
        raise CheckError(f"probe links non-system libraries: {foreign_libs}")

    r.report["no_shaping_guard"] = {
        "direct_imports": sorted(imports),
        "transitive_procs": visited,
        "probe_output": probe_out.strip(),
        "forbidden_symbols_in_probe": forbidden_found,
        "positive_control_ct_symbols_in_bench": [
            "_CTLineGetOffsetForStringIndex",
            "_CTLineCreateWithAttributedString",
        ],
    }
    say(f"NO_SHAPING_GUARD ok transitive_procs={len(visited)} probe_ct_syms=0")


def py_median(vals: list[float]) -> float:
    s = sorted(vals)
    n = len(s)
    return s[n // 2] if n % 2 == 1 else 0.5 * (s[n // 2 - 1] + s[n // 2])


def py_nearest_rank_p95(vals: list[float]) -> float:
    s = sorted(vals)
    n = len(s)
    idx = max(0, min(n - 1, math.ceil(0.95 * n) - 1))
    return s[idx]


def parse_kv(line: str) -> dict[str, str]:
    out = {}
    for tok in line.split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def gate_benchmark(r: Runner) -> Path:
    bench_bin = r.evidence / "bin" / "bench"
    r.run(
        "bench-build",
        ["odin", "build", "text/boundaries/bench", "-vet", f"-o:{check_modes.binary_mode()}", f"-out:{bench_bin}"],
    )
    _, bench_out, _, _ = r.run("bench-run", [str(bench_bin), "--pairs", "15", "--warmup", "3"])
    (r.evidence / "bench" / "results.txt").write_text(bench_out)

    preflights: dict[str, dict[str, str]] = {}
    pairs_by_corpus: dict[str, list[dict[str, str]]] = {}
    summaries: dict[str, dict[str, str]] = {}

    for line in bench_out.splitlines():
        if line.startswith("PREFLIGHT "):
            kv = parse_kv(line)
            preflights[kv["corpus"]] = kv
        elif line.startswith("PAIR "):
            kv = parse_kv(line)
            pairs_by_corpus.setdefault(kv["corpus"], []).append(kv)
        elif line.startswith("SUMMARY "):
            kv = parse_kv(line)
            summaries[kv["corpus"]] = kv

    required_corpora = ("ascii_4096", "long_japanese", "mixed_grapheme")
    for name in required_corpora:
        if name not in preflights or preflights[name].get("ok") != "true":
            raise CheckError(f"missing or failed preflight for corpus {name}")
        if name not in summaries:
            raise CheckError(f"missing SUMMARY for corpus {name}")
        rows = pairs_by_corpus.get(name, [])
        if len(rows) < 11:
            raise CheckError(f"corpus {name}: expected >=11 pairs, got {len(rows)}")
        expected_batch = rows[0]["batch"]
        expected_checksum = summaries[name]["checksum"]
        base_vals: list[float] = []
        new_vals: list[float] = []
        for idx, row in enumerate(rows):
            if int(row["pair"]) != idx:
                raise CheckError(f"corpus {name}: non-sequential pair index {row['pair']}")
            want_order = "base_first" if idx % 2 == 0 else "new_first"
            if row["order"] != want_order:
                raise CheckError(f"corpus {name} pair {idx}: expected order {want_order}, got {row['order']}")
            if row["batch"] != expected_batch:
                raise CheckError(f"corpus {name} pair {idx}: batch mismatch")
            if row["checksum"] != expected_checksum:
                raise CheckError(f"corpus {name} pair {idx}: checksum mismatch")
            base_vals.append(float(row["base_us"]))
            new_vals.append(float(row["new_us"]))

        b_med = py_median(base_vals)
        b_p95 = py_nearest_rank_p95(base_vals)
        n_med = py_median(new_vals)
        n_p95 = py_nearest_rank_p95(new_vals)
        ratio = b_med / n_med

        # Cross-check Odin summary against independently computed Python stats.
        s = summaries[name]
        for label, got, want in (
            ("base_median_us", float(s["base_median_us"]), b_med),
            ("base_p95_us", float(s["base_p95_us"]), b_p95),
            ("new_median_us", float(s["new_median_us"]), n_med),
            ("new_p95_us", float(s["new_p95_us"]), n_p95),
            ("median_ratio", float(s["median_ratio"]), ratio),
        ):
            if abs(got - want) > 0.02:
                raise CheckError(f"corpus {name} {label} math mismatch: odin={got} py={want}")

        if name == "ascii_4096" and int(s["bytes"]) != 4096:
            raise CheckError(f"ascii_4096 must be 4096 bytes, got {s['bytes']}")
        if name in ("ascii_4096", "long_japanese") and not (n_med < b_med):
            raise CheckError(
                f"corpus {name}: required new median ({n_med:.3f} us) < baseline median ({b_med:.3f} us)"
            )
        say(
            f"BENCH {name} bytes={s['bytes']} utf16={s['utf16']} stops={s['stops']} "
            f"pairs={len(rows)} batch={expected_batch} "
            f"base_med={b_med:.3f}us base_p95={b_p95:.3f}us "
            f"new_med={n_med:.3f}us new_p95={n_p95:.3f}us ratio={ratio:.2f}x"
        )

    r.report["benchmark"] = {
        name: {
            "bytes": int(summaries[name]["bytes"]),
            "utf16": int(summaries[name]["utf16"]),
            "stops": int(summaries[name]["stops"]),
            "pairs": len(pairs_by_corpus[name]),
            "batch": int(summaries[name]["batch"]),
            "warmup": int(summaries[name]["warmup"]),
            "base_median_us": float(summaries[name]["base_median_us"]),
            "base_p95_us": float(summaries[name]["base_p95_us"]),
            "new_median_us": float(summaries[name]["new_median_us"]),
            "new_p95_us": float(summaries[name]["new_p95_us"]),
            "median_ratio": float(summaries[name]["median_ratio"]),
            "checksum": summaries[name]["checksum"],
            "raw_pairs": [
                {
                    "pair": int(p["pair"]),
                    "order": p["order"],
                    "base_us": float(p["base_us"]),
                    "new_us": float(p["new_us"]),
                }
                for p in pairs_by_corpus[name]
            ],
        }
        for name in required_corpora
    }
    return bench_bin


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: python -B text/boundaries/check.py <fresh-evidence-dir>", file=sys.stderr)
        return 2

    before_hashes = contract_hashes()
    r = None
    try:
        r = Runner(Path(sys.argv[1]))
        gate_tools(r)
        gate_lean_differential(r)
        gate_replay_negative_control(r)
        gate_regression(r)

        def controls():
            gate_semantic_mutation(r)
            gate_regression_mutations(r)

        fault_controls.gate("verify:window-text", len(r.report["regression"]), [
            fault_controls.Anchor("semantic and regression", "text/boundaries.odin", RETURN_ANCHOR),
            fault_controls.Anchor("hard break", "text_index/index.odin", HARD_BREAK_ANCHOR),
            fault_controls.Anchor("staged consumer", "text/boundaries/consumer/main.odin", IMPORT_ANCHOR),
        ], controls, root=REPO)
        bench_bin = gate_benchmark(r)
        gate_no_shaping_guard(r, bench_bin)

        after_hashes = contract_hashes()
        if after_hashes != before_hashes:
            raise CheckError("design/proof contract files changed during check.py")

        r.report["contract_sha256"] = after_hashes
        r.report["commands"] = r.commands
        (r.evidence / "summary.json").write_text(json.dumps(r.report, indent=2) + "\n")
    except CheckError as exc:
        print(f"CHECK_FAILED: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:
        print(f"CHECK_ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    finally:
        if r is not None:
            r.cleanup()

    say("CARET_BOUNDARIES_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
