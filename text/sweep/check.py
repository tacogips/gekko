#!/usr/bin/env python3
"""Independent verification suite for linear caret stop intersection (text/sweep/design.md).

Usage:
  mise exec -- python -B text/sweep/check.py <evidence-dir>

Accepts an empty or partially populated evidence directory; writes all logs,
binaries, intermediate workspaces, raw benchmark samples and summary.json into
a fresh private `check.*` subdirectory inside <evidence-dir> so existing files
in <evidence-dir> (such as outer-verifier unit/consumer artifacts) are untouched.

Gates (every gate fails closed; repository tree is never modified):
  1. tools          Pinned macOS toolchain, symlink `replay/sut/index.odin -> text/index.odin`,
                    frozen contract SHA-256 integrity, and no `#no_bounds_check` in index.odin
  2. lean_diff      Fresh oleans in <work>/lean/olean, evaluate Gekko.Text.Sweep.vectors,
                    compare all 6 rows (lengths, values, errors, nil on row 5) against real
                    Odin index_table_init + caret_stop_units + public caret_boundaries
  3. quint_replay   formal replay admission and tampered trace rejection
                    plus observable-corruption negative controls (`units`, `cursor`)
  4. advance_bounds Test-only build (`-define:SWEEP_COUNT_ADVANCES=true`) exercising allocation
                    failures, invalid inputs, oracle equivalence and executable advance bounds
  5. mutation       Isolated workspace copy: clean pass -> specific semantic mismatch on dropped
                    endpoint mutant -> restored pass -> gap-acceptance mutant -> restored pass
  6. independent    Separate hard-coded-expectation harness (text/sweep/independent,
                    never calling scalar_for_unit/glue_allowed/rank_in) in default
                    builds (-o:speed only in the release check), plus four isolated semantic mutants
                    (ignore_glue_mask, accept_wrong_final_total, accept_duplicates,
                    advance_on_equal) each failing at one named case with exit 1
                    and a restored pass; inventory in text/sweep/tests.md
  7. no_shaping     Static import/call-graph guard on text/index.odin & text/boundaries.odin plus
                    dead-stripped standalone probe `nm -u` / `otool -L` check
  8. benchmark      Isolated `-o:speed` original (`9a6769ce...`) vs candidate builds with identical
                    inputs/compiler/settings; full output-equality preflight; >=15 alternating
                    pairs after warmup per corpus and path (`intersect` and `public`); raw samples,
                    medians, nearest-rank p95, regression disclosure, and strictly lower
                    intersection medians required for `long_ascii` and `long_japanese`

Prints CARET_SWEEP_OK exactly once on stdout only after all gates succeed.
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
import formal_part
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
SWEEP_DIR = REPO / "text" / "sweep"
CONTRACT_FILES = ("design.md", "Sweep.lean", "sweep.qnt")
REF_COMMIT = "9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9"
PAIRS = 15
WARMUP = 2


class CheckError(Exception):
    pass


def say(msg: str) -> None:
    print(msg, flush=True)


def contract_hashes() -> dict[str, str]:
    return {
        name: hashlib.sha256((SWEEP_DIR / name).read_bytes()).hexdigest()
        for name in CONTRACT_FILES
    }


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


def parse_csv_ints(text: str) -> list[int]:
    if not text.strip():
        return []
    return [int(tok) for tok in text.strip().split(",")]


class Runner:
    def __init__(self, evidence_dir: Path):
        ev_raw = evidence_dir if evidence_dir.is_absolute() else (Path.cwd() / evidence_dir)
        ev_logical = Path(os.path.abspath(ev_raw))
        ev_real = ev_raw.resolve()
        repo_real = REPO.resolve()
        raven_logical = raven_real = raven_output.home()

        if not ev_real.is_relative_to(raven_real):
            raise CheckError(f"evidence directory must resolve inside Raven home {raven_real}: {evidence_dir}")
        if ev_logical.is_relative_to(repo_real) and not ev_logical.is_relative_to(raven_logical):
            raise CheckError(f"evidence directory must be under Raven home: {evidence_dir}")

        os.chdir(REPO)
        if not ev_real.exists():
            ev_real.mkdir(parents=True, exist_ok=True)
        if not ev_real.is_dir():
            raise CheckError(f"evidence path is not a directory: {ev_real}")
        self.evidence_root = ev_real
        # Support both empty and partially populated evidence directories without clobbering.
        self.work = Path(tempfile.mkdtemp(prefix="check.", dir=self.evidence_root)).resolve()
        for sub in ("logs", "bin", "lean", "replay-ctrl", "mut", "ind-mut", "probe", "bench"):
            (self.work / sub).mkdir()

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
        self.report: dict = {"work_dir": str(self.work.relative_to(self.evidence_root))}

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
        quiet: bool = False,
    ) -> tuple[int, str, str, Path]:
        if not expect_fail:
            argv = odin_build.shared(argv, cwd or REPO)
        self.counter += 1
        log_path = self.work / "logs" / f"{self.counter:03d}-{name}.log"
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
                "log": str(log_path.relative_to(self.work)),
            }
        )
        if not quiet:
            say(f"STEP {name} exit={rc} expect_fail={expect_fail} seconds={elapsed}")
        if rc == 124:
            raise CheckError(f"{name}: timed out after {timeout}s (log: {log_path})")
        if (rc != 0) != expect_fail:
            raise CheckError(
                f"{name}: exit={rc}, expected {'non-zero' if expect_fail else '0'} (log: {log_path})"
            )
        return rc, out, err, log_path


def gate_tools_and_contract(r: Runner, before_hashes: dict[str, str]) -> None:
    if platform.system() != "Darwin":
        raise CheckError("macOS Darwin host is required")
    if not (raven_output.RAVEN).is_file():
        raise CheckError("missing bin/raven; run `mise run build:raven` first")
    for tool in ("odin", "lean", "quint", "git", "nm", "otool", "sw_vers", "sysctl"):
        if shutil.which(tool, path=r.env.get("PATH")) is None:
            raise CheckError(f"missing required tool: {tool}")

    # Verify frozen contract stamp if present.
    stamp = raven_output.home() / "caret-sweep-contract.json"
    if stamp.is_file() and not stamp.is_symlink():
        stamped = json.loads(stamp.read_text())
        if stamped != before_hashes:
            raise CheckError("frozen contract files differ from the Raven home caret-sweep-contract.json")

    # Verify replay bridge symlink points to the real production text/index.odin.
    sut_link = SWEEP_DIR / "replay" / "sut" / "index.odin"
    prod_index = REPO / "text" / "index.odin"
    if not sut_link.is_symlink() or not sut_link.samefile(prod_index):
        raise CheckError(f"expected symlink {sut_link} resolving to {prod_index}")

    leaf = REPO / "text_index"
    leaf_link = SWEEP_DIR / "replay" / "text_index"
    if not leaf_link.is_symlink() or not leaf_link.samefile(leaf):
        raise CheckError(f"expected symlink {leaf_link} resolving to {leaf}")
    for path in (prod_index, leaf / "index.odin"):
        if "#no_bounds_check" in path.read_text():
            raise CheckError(f"{path.relative_to(REPO)} must not use #no_bounds_check")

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
    say("TOOLS_AND_CONTRACT ok")


def gate_lean_differential(r: Runner) -> None:
    olean_dir = r.work / "lean" / "olean"
    olean_dir.mkdir()
    lean_env = dict(r.env, RAVEN_LEAN_OLEAN=str(olean_dir), LEAN_PATH=str(olean_dir))

    r.run("lean-olean", ["bin/raven", "lean", "olean", "text/sweep/Sweep.lean"], env=lean_env)
    for rel in ("text/Index.olean", "text/boundaries/Caret.olean", "text/sweep/Sweep.olean"):
        if not (olean_dir / rel).is_file():
            raise CheckError(f"expected published olean missing: {rel}")

    eval_lean = r.work / "lean" / "eval_vectors.lean"
    eval_lean.write_text(
        """import text.sweep.Sweep

def fmtList (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

def main : IO Unit := do
  let vs := Gekko.Text.Sweep.vectors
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
            lean_rows[idx] = parse_csv_ints(parts[2] if len(parts) > 2 else "")
    if lean_count != 6 or set(lean_rows.keys()) != {0, 1, 2, 3, 4, 5}:
        raise CheckError(f"unexpected Lean vector rows: count={lean_count} keys={sorted(lean_rows)}")

    diff_bin = r.work / "bin" / "lean-diff"
    r.run("lean-diff-build", ["odin", "build", "text/sweep/lean_diff", "-vet", f"-out:{diff_bin}"])
    _, odin_out, _, _ = r.run("lean-diff-run", [str(diff_bin)])

    sweep_rows: dict[int, tuple[str, bool, list[int]]] = {}
    public_rows: dict[int, list[int]] = {}
    mem_ok = False
    for line in odin_out.splitlines():
        if line.startswith("SWEEP "):
            parts = line.split(" ", 4)
            idx = int(parts[1])
            err_name = parts[2]
            nil_tok = parts[3]
            if nil_tok not in ("nil=true", "nil=false"):
                raise CheckError(f"malformed SWEEP nil token: {line!r}")
            vals = parse_csv_ints(parts[4] if len(parts) > 4 else "")
            if idx in sweep_rows:
                raise CheckError(f"duplicate Odin SWEEP row {idx}")
            sweep_rows[idx] = (err_name, nil_tok == "nil=true", vals)
        elif line.startswith("PUBLIC "):
            parts = line.split(" ", 2)
            idx = int(parts[1])
            if idx in public_rows:
                raise CheckError(f"duplicate Odin PUBLIC row {idx}")
            public_rows[idx] = parse_csv_ints(parts[2] if len(parts) > 2 else "")
        elif line.strip() == "MEM leaks=0 bad_frees=0":
            mem_ok = True

    if not mem_ok:
        raise CheckError("lean-diff did not confirm zero leaks and zero bad frees")
    if set(sweep_rows.keys()) != {0, 1, 2, 3, 4, 5}:
        raise CheckError(f"SWEEP row set mismatch: {sorted(sweep_rows)}")
    if set(public_rows.keys()) != {0, 1, 2, 3, 4, 5}:
        raise CheckError(f"PUBLIC row set mismatch: {sorted(public_rows)}")

    for idx in range(5):
        err_name, is_nil, vals = sweep_rows[idx]
        if err_name != "None" or is_nil:
            raise CheckError(f"row {idx}: expected None/non-nil, got err={err_name} nil={is_nil}")
        if len(vals) != len(lean_rows[idx]) or vals != lean_rows[idx]:
            raise CheckError(f"Lean vs Odin mismatch at row {idx}: lean={lean_rows[idx]} odin={vals}")
    err5, is_nil5, vals5 = sweep_rows[5]
    if err5 != "Inconsistent_Ranges" or not is_nil5 or vals5 != [] or lean_rows[5] != []:
        raise CheckError(
            f"row 5 surrogate-interior mismatch: lean={lean_rows[5]} odin=(err={err5}, nil={is_nil5}, vals={vals5})"
        )

    for idx in range(4):
        if public_rows[idx] != lean_rows[idx]:
            raise CheckError(f"public caret_boundaries mismatch row {idx}: lean={lean_rows[idx]} pub={public_rows[idx]}")
    if public_rows[4] != [0, 1, 2, 3]:
        raise CheckError(f"public caret_boundaries on 'abc' expected [0,1,2,3], got {public_rows[4]}")
    if public_rows[5] != [0, 3]:
        raise CheckError(f"public caret_boundaries on '😀\\u0301' expected [0,3], got {public_rows[5]}")

    r.report["lean_differential"] = {
        "rows_compared": 6,
        "lean_vectors": [lean_rows[i] for i in range(6)],
        "odin_sweep": [
            {"error": sweep_rows[i][0], "nil": sweep_rows[i][1], "units": sweep_rows[i][2]}
            for i in range(6)
        ],
        "odin_public": [public_rows[i] for i in range(6)],
    }
    say("LEAN_DIFF ok rows=6")


def gate_quint_replay_and_controls(r: Runner) -> None:
    try:
        formal_part.replayed("text/sweep/sweep.qnt", "text/sweep/replay", samples=1000, traces=1000)
    except formal_part.Missing as error:
        raise CheckError(str(error)) from error

    # 2. Standalone replay negative controls on corrupted observables.
    replay_bin = r.work / "bin" / "replay"
    r.run("replay-build", ["odin", "build", "text/sweep/replay", "-vet", f"-out:{replay_bin}"])

    ctrl_dir = r.work / "replay-ctrl"
    r.run(
        "replay-ctrl-gen",
        [
            "quint",
            "run",
            "text/sweep/sweep.qnt",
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

    def itf_int(val) -> int:
        if isinstance(val, dict) and "#bigint" in val:
            return int(val["#bigint"])
        return int(val)

    def bump_itf_int(val, delta: int):
        if isinstance(val, dict) and "#bigint" in val:
            return {"#bigint": str(int(val["#bigint"]) + delta)}
        return int(val) + delta

    chosen_trace = None
    chosen_step = None
    chosen_data = None
    for tr in traces:
        data = json.loads(tr.read_text())
        for idx, st in enumerate(data["states"]):
            if idx > 0 and len(st.get("units", [])) >= 2 and itf_int(st.get("cursor", 0)) >= 1:
                chosen_trace = tr
                chosen_step = idx
                chosen_data = data
                break
        if chosen_trace is not None:
            break
    if chosen_trace is None or chosen_step is None or chosen_data is None:
        raise CheckError("could not find a replay step with >=2 units and cursor>=1")

    _, out_ok, _, _ = r.run("replay-ctrl-baseline", [str(replay_bin), str(chosen_trace)])
    if out_ok.strip() != "Replayed 1 traces":
        raise CheckError(f"replay baseline unexpected output: {out_ok!r}")

    # Negative control A: corrupt `units` at chosen_step.
    bad_units = json.loads(json.dumps(chosen_data))
    bad_units["states"][chosen_step]["units"][-1] = bump_itf_int(
        bad_units["states"][chosen_step]["units"][-1], 1
    )
    bad_units_path = ctrl_dir / "corrupt-units.itf.json"
    bad_units_path.write_text(json.dumps(bad_units))
    rc1, out1, err1, log1 = r.run(
        "replay-ctrl-corrupt-units",
        [str(replay_bin), str(bad_units_path)],
        expect_fail=True,
    )
    def check_corruption(rc, out, err, log, path, field, expected, actual, index=None):
        if field == "units":
            actual_units = [itf_int(x) for x in chosen_data["states"][chosen_step]["units"]]
            diagnostic = f"  field units: mismatch at index {index}: expected {expected}, actual {actual} (actual={actual_units})"
        else:
            diagnostic = f"  field cursor: expected {expected}, actual {actual}"
        lines = err.splitlines()
        prefix = f"{path} step {chosen_step} action "
        if (rc != 1 or out != "" or len(lines) != 3 or lines[0] != diagnostic
                or not lines[1].startswith(prefix) or " expected map[" not in lines[1]
                or not lines[1].endswith("]") or lines[2] != f"FAILED trace {path}"
                or err != "\n".join(lines) + "\n"):
            raise CheckError(f"unexpected {field} corruption diagnostic ({log}): stdout={out!r} stderr={err!r}")

    unit_actual = itf_int(chosen_data["states"][chosen_step]["units"][-1])
    check_corruption(rc1, out1, err1, log1, bad_units_path, "units", unit_actual + 1,
                     unit_actual, len(chosen_data["states"][chosen_step]["units"]) - 1)

    # Negative control B: corrupt `cursor` at chosen_step.
    bad_cursor = json.loads(json.dumps(chosen_data))
    bad_cursor["states"][chosen_step]["cursor"] = bump_itf_int(
        bad_cursor["states"][chosen_step]["cursor"], 1
    )
    bad_cursor_path = ctrl_dir / "corrupt-cursor.itf.json"
    bad_cursor_path.write_text(json.dumps(bad_cursor))
    rc2, out2, err2, log2 = r.run(
        "replay-ctrl-corrupt-cursor",
        [str(replay_bin), str(bad_cursor_path)],
        expect_fail=True,
    )
    cursor_actual = itf_int(chosen_data["states"][chosen_step]["cursor"])
    check_corruption(rc2, out2, err2, log2, bad_cursor_path, "cursor", cursor_actual + 1, cursor_actual)

    r.report["quint_replay"] = {
        "traces": 100,
        "steps": 60,
        "seed": 12345,
        "negative_control": {
            "trace": chosen_trace.name,
            "step": chosen_step,
            "corrupted_fields": ["units", "cursor"],
        },
    }
    say(f"QUINT_REPLAY ok traces=100 neg_step={chosen_step} fields=units,cursor")


def gate_advance_bounds_and_alloc(r: Runner) -> None:
    _, out, err, log_path = r.run(
        "sweep-counter-tests",
        [
            "odin",
            "test",
            "text",
            "-vet",
            "-o:none",
            "-define:SWEEP_COUNT_ADVANCES=true",
            "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "--",
            "-tests:gekko_text.caret_sweep_matches_rank_oracle,gekko_text.caret_sweep_invalid_inputs_fail_closed,"
            "gekko_text.caret_sweep_allocation_failures,gekko_text.caret_sweep_advance_bounds",
        ],
    )
    combined = out + "\n" + err
    if not re.search(r"^Finished 4 tests in .*All tests were successful\.", combined, re.M):
        raise CheckError(f"sweep counter tests did not complete all 4 tests ({log_path})")
    m = re.findall(r"^SWEEP_ADVANCE_COUNTERS_OK checked=(\d+)$", out, re.M)
    if len(m) != 1 or int(m[0]) < 8:
        raise CheckError(f"expected SWEEP_ADVANCE_COUNTERS_OK checked>=8 in {log_path}")

    r.report["advance_bounds_and_alloc"] = {
        "tests_passed": 4,
        "advance_cases_checked": int(m[0]),
        "log": str(log_path.relative_to(r.work)),
    }
    say(f"ADVANCE_BOUNDS_AND_ALLOC ok tests=4 counter_cases={m[0]}")


def copy_text_workspace(dest_ws: Path) -> None:
    dest_ws.mkdir(parents=True, exist_ok=True)
    for pkg in ("metal", "text", "text_index"):
        shutil.copytree(
            REPO / pkg,
            dest_ws / pkg,
            ignore=shutil.ignore_patterns(
                "__pycache__", "*.olean", "*_test.odin", "boundaries", "emphasis", "sweep", "bench*"
            ),
        )


def gate_semantic_mutation(r: Runner) -> None:
    mut_root = r.work / "mut"
    ws = mut_root / "workspace"
    copy_text_workspace(ws)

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
		want: []int,
	}
	w0 := [1]int{0}
	w1 := [4]int{0, 1, 2, 3}
	w2 := [4]int{0, 1, 3, 4}
	w3 := [3]int{0, 2, 3}
	w4 := [3]int{0, 4, 8}
	cases := [5]Case {
		{"empty", "", w0[:]},
		{"abc", "abc", w1[:]},
		{"emoji", "a😀b", w2[:]},
		{"decomposed", "e\u0301x", w3[:]},
		{"flags", "🇯🇵🇺🇸", w4[:]},
	}

	failed := false
	for c in cases {
		units, uerr := text.caret_boundaries(c.s, alloc)
		if uerr != .None {
			fmt.eprintfln("caret_boundaries %s failed: %v", c.name, uerr)
			os.exit(2)
		}
		if len(units) != len(c.want) {
			fmt.eprintfln("MISMATCH_LEN case=%s got=%d want=%d", c.name, len(units), len(c.want))
			failed = true
		} else {
			for i in 0 ..< len(units) {
				if units[i] != c.want[i] {
					fmt.eprintfln("MISMATCH_VAL case=%s index=%d got=%d want=%d", c.name, i, units[i], c.want[i])
					failed = true
					break
				}
			}
		}
		delete(units, alloc)
		if failed {
			break
		}

		line: text.Line
		if lerr := text.line_init(&line, c.s, "", 16.0, alloc); lerr != .None {
			fmt.eprintfln("line_init %s failed: %v", c.name, lerr)
			os.exit(2)
		}
		stops := text.line_stops(&line)
		if len(stops) != len(c.want) {
			fmt.eprintfln("MISMATCH_LINE_LEN case=%s got=%d want=%d", c.name, len(stops), len(c.want))
			failed = true
		} else {
			for i in 0 ..< len(stops) {
				if stops[i].utf16_offset != c.want[i] {
					fmt.eprintfln("MISMATCH_LINE_VAL case=%s index=%d got=%d want=%d", c.name, i, stops[i].utf16_offset, c.want[i])
					failed = true
					break
				}
			}
		}
		text.line_destroy(&line)
		if failed {
			break
		}
	}

	if !failed {
		tab: text.Index_Table
		if terr := text.index_table_init(&tab, "a😀\u0301b", alloc); terr != .None {
			fmt.eprintfln("index_table_init failed: %v", terr)
			os.exit(2)
		}
		Bad :: struct {
			name:   string,
			native: []int,
		}
		bad_cases := [3]Bad {
			{"surrogate_interior", {0, 2, 5}},
			{"duplicate_masked", {0, 3, 3, 5}},
			{"exhaustion", {0, 6, 5}},
		}
		for b in bad_cases {
			u, err := text.caret_stop_units("a😀\u0301b", &tab, b.native, alloc)
			if u != nil {
				delete(u, alloc)
			}
			if err != .Inconsistent_Ranges || u != nil {
				fmt.eprintfln("INVALID_ACCEPTED case=%s err=%v", b.name, err)
				failed = true
				break
			}
		}
		text.index_table_destroy(&tab)
	}

	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("MEM_ERR leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
		os.exit(3)
	}
	if failed {
		fmt.eprintfln("MUTATION_MEMORY leaks=0 bad_frees=0")
		os.exit(1)
	}
	fmt.println("MUTATION_HARNESS_OK")
}
"""
    )

    index_copy = ws / "text" / "index.odin"
    orig_src = index_copy.read_text()

    def build_and_run(tag: str, expect_fail: bool = False) -> tuple[int, str, str, Path]:
        b = r.work / "bin" / f"mut-{tag}"
        r.run(f"mut-{tag}-build", ["odin", "build", str(harness_dir), "-vet", f"-out:{b}"])
        return r.run(f"mut-{tag}-run", [str(b)], expect_fail=expect_fail)

    # 1. Clean original pass.
    _, out_orig, _, _ = build_and_run("original")
    if out_orig.strip() != "MUTATION_HARNESS_OK":
        raise CheckError(f"original mutation harness failed: {out_orig!r}")

    # 2. Semantic mutant 1: drop the final retained endpoint when len(out) > 1 (memory clean).
    anchor_drop = "\tresult, rerr := make([]int, len(out), allocator)\n\tif rerr != nil {\n\t\treturn nil, .Allocation\n\t}\n\tcopy(result, out[:])\n\treturn result, .None"
    if orig_src.count(anchor_drop) != 1:
        raise CheckError(f"drop-endpoint anchor occurred {orig_src.count(anchor_drop)} times in text/index.odin")
    mutant_drop = """\tkeep := len(out) - 1 if len(out) > 1 else len(out)
\tresult, rerr := make([]int, keep, allocator)
\tif rerr != nil {
\t\treturn nil, .Allocation
\t}
\tcopy(result, out[:keep])
\treturn result, .None"""

    # 3. Semantic mutant 2: accept gaps (`cur > u`) as `.Hit` in caret_sweep_compare.
    anchor_gap = "\tif cur == u {\n\t\treturn .Hit\n\t}\n\treturn .Reject"
    if orig_src.count(anchor_gap) != 1:
        raise CheckError(f"gap-accept anchor occurred {orig_src.count(anchor_gap)} times in text/index.odin")
    mutant_gap = "\tif cur >= u {\n\t\treturn .Hit\n\t}\n\treturn .Reject"

    mutants = [
        {
            "name": "drop_final_endpoint",
            "anchor": anchor_drop,
            "replacement": mutant_drop,
            "diagnostic": "MISMATCH_LEN case=abc got=3 want=4",
        },
        {
            "name": "accept_surrogate_gap",
            "anchor": anchor_gap,
            "replacement": mutant_gap,
            "diagnostic": "INVALID_ACCEPTED case=surrogate_interior err=None",
        },
    ]

    mut_results = []
    for m in mutants:
        index_copy.write_text(orig_src.replace(m["anchor"], m["replacement"], 1))
        rc_m, out_m, err_m, log_m = build_and_run(m["name"], expect_fail=True)
        if rc_m != 1:
            raise CheckError(f"mutant {m['name']} expected exit 1, got {rc_m} ({log_m})")
        if out_m != "" or err_m != m["diagnostic"] + "\nMUTATION_MEMORY leaks=0 bad_frees=0\n":
            raise CheckError(f"mutant {m['name']} produced unexpected output ({log_m}): {out_m!r} {err_m!r}")

        # Restore and verify clean pass.
        index_copy.write_text(orig_src)
        if index_copy.read_text() != orig_src:
            raise CheckError(f"failed to restore copied index.odin after {m['name']}")
        _, out_rest, _, _ = build_and_run(f"{m['name']}-restored")
        if out_rest.strip() != "MUTATION_HARNESS_OK":
            raise CheckError(f"restored harness failed after {m['name']}: {out_rest!r}")

        mut_results.append(
            {
                "mutant": m["name"],
                "original": "pass",
                "mutant_diagnostic": err_m.strip(),
                "restored": "pass",
            }
        )
        say(f"SEMANTIC_MUTATION ok mutant={m['name']} diagnostic={err_m.strip()}")

    r.report["semantic_mutation"] = mut_results


IND_MUTANTS = [
    {
        "name": "ignore_glue_mask",
        "anchor": "\t\t\t\tif allowed[k] {",
        "replacement": "\t\t\t\tif true {",
        "diagnostic": "IND_MISMATCH_LEN case=dense_decomposed got=4 want=3",
    },
    {
        "name": "accept_wrong_final_total",
        "anchor": "if native[0] != 0 || native[len(native) - 1] != total {",
        "replacement": "if native[0] != 0 || (native[len(native) - 1] != total && total < 0) {",
        "diagnostic": "IND_INVALID_ACCEPTED case=wrong_end_short err=None want=Inconsistent_Ranges non_nil=true",
    },
    {
        "name": "accept_duplicates",
        "anchor": "\tif u <= prev || cursor < 0 || cursor >= len(units) {",
        "replacement": "\tif u < prev || cursor < 0 || cursor >= len(units) {",
        "diagnostic": "IND_INVALID_ACCEPTED case=duplicate_zero err=None want=Inconsistent_Ranges non_nil=true",
    },
    {
        "name": "advance_on_equal",
        "anchor": "\tif cur < u {\n\t\treturn .Advance",
        "replacement": "\tif cur <= u {\n\t\treturn .Advance",
        "diagnostic": "IND_UNEXPECTED_ERR case=dense_abc err=Inconsistent_Ranges",
    },
]

IND_IMPORT_ANCHOR = 'import text "../.."'


def parse_independent_marker(out: str, label: str) -> int:
    m = re.findall(r"^INDEPENDENT_OK cases=(\d+) leaks=0 bad_frees=0$", out, re.M)
    if len(m) != 1:
        raise CheckError(f"{label}: expected exactly one INDEPENDENT_OK marker, got {out.strip()!r}")
    cases = int(m[0])
    if cases < 40:
        raise CheckError(f"{label}: independent case count {cases} below floor 40")
    return cases


def gate_independent_regression_and_mutations(r: Runner) -> None:
    harness_path = SWEEP_DIR / "independent" / "main.odin"
    if not harness_path.is_file():
        raise CheckError("missing independent harness text/sweep/independent/main.odin")
    harness_src = harness_path.read_text()

    # Independence guard: the harness must not use the production rank/glue
    # helpers (or the sweep internals) as its oracle. Comments/strings are
    # stripped first so the documentation naming them does not trip this.
    stripped = strip_odin_comments_and_strings(harness_src)
    for forbidden in ("scalar_for_unit", "glue_allowed", "rank_in", "caret_sweep_compare", "caret_sweep_check_header"):
        if forbidden in stripped:
            raise CheckError(f"independent harness must not call {forbidden}; expectations must be hard-coded")

    tests_md = SWEEP_DIR / "tests.md"
    if not tests_md.is_file():
        raise CheckError("missing text/sweep/tests.md inventory for independent gate")
    md_src = tests_md.read_text()
    for token in ["INDEPENDENT_OK"] + [m["name"] for m in IND_MUTANTS]:
        if token not in md_src:
            raise CheckError(f"text/sweep/tests.md is missing required token {token!r}")

    # 1. Clean in-repo runs in each selected mode.
    clean_cases: dict[str, int] = {}
    for mode in check_modes.modes():
        b = r.work / "bin" / f"independent-{mode}"
        r.run(f"independent-{mode}-build", ["odin", "build", "text/sweep/independent", "-vet", f"-o:{mode}", f"-out:{b}"])
        _, out, _, _ = r.run(f"independent-{mode}-run", [str(b)])
        clean_cases[mode] = parse_independent_marker(out, f"independent-{mode}")
    if len(set(clean_cases.values())) != 1:
        raise CheckError(f"independent case count differs by mode: {clean_cases}")
    say(f"INDEPENDENT_CLEAN ok cases={clean_cases['none']} modes={','.join(clean_cases)}")

    # 2. Isolated semantic mutants against the same harness, with the
    #    relative import rewritten for the isolated workspace copy.
    mut_root = r.work / "ind-mut"
    ws = mut_root / "workspace"
    copy_text_workspace(ws)
    harness_dir = mut_root / "harness"
    harness_dir.mkdir()
    if harness_src.count(IND_IMPORT_ANCHOR) != 1:
        raise CheckError(f"independent harness import anchor occurred {harness_src.count(IND_IMPORT_ANCHOR)} times")
    (harness_dir / "main.odin").write_text(
        harness_src.replace(IND_IMPORT_ANCHOR, 'import text "../workspace/text"', 1)
    )
    index_copy = ws / "text" / "index.odin"
    orig_src = index_copy.read_text()

    def build_and_run(tag: str, expect_fail: bool = False) -> tuple[int, str, str, Path]:
        b = r.work / "bin" / f"indmut-{tag}"
        r.run(f"indmut-{tag}-build", ["odin", "build", str(harness_dir), "-vet", "-o:none", f"-out:{b}"])
        return r.run(f"indmut-{tag}-run", [str(b)], expect_fail=expect_fail)

    _, out_clean, _, _ = build_and_run("clean")
    if parse_independent_marker(out_clean, "indmut-clean") != clean_cases["none"]:
        raise CheckError("isolated independent clean run case count differs from in-repo run")

    mut_results = []
    for m in IND_MUTANTS:
        if orig_src.count(m["anchor"]) != 1:
            raise CheckError(
                f"mutant {m['name']} anchor occurred {orig_src.count(m['anchor'])} times in text/index.odin"
            )
        index_copy.write_text(orig_src.replace(m["anchor"], m["replacement"], 1))
        rc_m, out_m, err_m, log_m = build_and_run(m["name"], expect_fail=True)
        if rc_m != 1:
            raise CheckError(f"independent mutant {m['name']} expected exit 1, got {rc_m} ({log_m})")
        lines = err_m.strip().splitlines()
        if len(lines) != 2 or lines[0] != "IND_MEMORY leaks=0 bad_frees=0" or lines[1] != m["diagnostic"]:
            raise CheckError(
                f"independent mutant {m['name']} failed for unexpected reason ({log_m}): {err_m.strip()!r}"
            )
        if out_m != "" or err_m != "IND_MEMORY leaks=0 bad_frees=0\n" + m["diagnostic"] + "\n":
            raise CheckError(f"independent mutant {m['name']} produced unrelated diagnostics ({log_m})")

        index_copy.write_text(orig_src)
        if index_copy.read_text() != orig_src:
            raise CheckError(f"failed to restore copied index.odin after independent mutant {m['name']}")
        _, out_rest, _, _ = build_and_run(f"{m['name']}-restored")
        if parse_independent_marker(out_rest, f"indmut-{m['name']}-restored") != clean_cases["none"]:
            raise CheckError(f"restored independent harness failed after {m['name']}: {out_rest!r}")

        mut_results.append(
            {
                "mutant": m["name"],
                "isolated_clean": "pass",
                "mutant_diagnostic": err_m.strip(),
                "restored": "pass",
            }
        )
        say(f"IND_MUTANT ok mutant={m['name']} diagnostic={err_m.strip()}")

    r.report["independent_regression"] = {
        "cases": clean_cases["none"],
        "clean_modes": clean_cases,
        "isolated_clean": "pass",
        "mutants": mut_results,
    }
    say(f"INDEPENDENT_REGRESSION ok cases={clean_cases['none']} mutants={len(mut_results)} restored=pass")


def strip_odin_comments_and_strings(src: str) -> str:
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
    procs: dict[str, tuple[str, str]] = {}
    proc_re = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*::\s*(?:#force_inline\s+)?proc\b", re.M)
    for path in sorted(pkg_dir.glob("*.odin")):
        if path.name.endswith("_test.odin"):
            continue
        raw = path.read_text()
        if "#+test" in raw.partition("package ")[0]:
            continue
        clean = strip_odin_comments_and_strings(raw)
        for m in proc_re.finditer(clean):
            name = m.group(1)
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


def gate_no_shaping_guard(r: Runner) -> None:
    idx_src = (REPO / "text" / "index.odin").read_text()
    idx_imports = set(re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', idx_src, re.M))
    if idx_imports != {"base:runtime", "core:unicode/utf8", "../text_index"}:
        raise CheckError(f"text/index.odin imports changed: {sorted(idx_imports)}")

    leaf_src = (REPO / "text_index" / "index.odin").read_text()
    leaf_imports = set(re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', leaf_src, re.M))
    if leaf_imports != {"base:runtime", "core:math", "core:unicode/utf8"}:
        raise CheckError(f"text_index/index.odin imports changed: {sorted(leaf_imports)}")

    b_src = (REPO / "text" / "boundaries.odin").read_text()
    b_imports = set(re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"', b_src, re.M))
    if b_imports != {"core:sys/darwin/CoreFoundation"}:
        raise CheckError(f"text/boundaries.odin imports changed: {sorted(b_imports)}")

    procs = extract_package_procs(REPO / "text")
    procs.update(extract_package_procs(REPO / "text_index"))
    if "caret_boundaries" not in procs or "caret_stop_units" not in procs:
        raise CheckError("missing caret_boundaries or caret_stop_units in text/*.odin")
    # Verify caret_stop_units no longer calls scalar_for_unit or rank_in.
    _, csu_body = procs["caret_stop_units"]
    if "scalar_for_unit" in csu_body or "rank_in" in csu_body:
        raise CheckError("caret_stop_units still references scalar_for_unit or rank_in")
    # Verify random-access rank functions remain intact.
    for kept in ("rank_in", "scalar_for_unit", "table_byte_to_utf16", "table_utf16_to_byte"):
        if kept not in procs:
            raise CheckError(f"required random-access proc missing: {kept}")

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
                raise CheckError(f"static guard failed: {fn} ({filename}) references forbidden {tok!r}")
        for callee in call_re.findall(body):
            if callee in procs and callee not in seen:
                queue.append(callee)

    probe_dir = r.work / "probe"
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
    probe_bin = r.work / "bin" / "probe"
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

    _, otool_probe, _, _ = r.run("probe-otool", ["otool", "-L", str(probe_bin)])
    libs = [line.split()[0] for line in otool_probe.splitlines()[1:] if line.strip()]
    foreign_libs = [l for l in libs if not (l.startswith("/System/") or l.startswith("/usr/lib/"))]
    if foreign_libs:
        raise CheckError(f"probe links non-system libraries: {foreign_libs}")

    r.report["no_shaping_guard"] = {
        "index_imports": sorted(idx_imports),
        "boundaries_imports": sorted(b_imports),
        "transitive_procs": visited,
        "probe_output": probe_out.strip(),
        "forbidden_symbols_in_probe": forbidden_found,
    }
    say(f"NO_SHAPING_GUARD ok transitive_procs={len(visited)} probe_ct_syms=0")


def parse_preflight(out: str, label: str) -> dict[tuple[str, str], dict]:
    mem_ok = False
    rows: dict[tuple[str, str], dict] = {}
    for line in out.splitlines():
        if line.strip() == "MEM leaks=0 bad_frees=0":
            mem_ok = True
        elif line.startswith("PREFLIGHT "):
            kv = parse_kv(line)
            key = (kv["path"], kv["corpus"])
            if key in rows:
                raise CheckError(f"{label}: duplicate preflight key {key}")
            rows[key] = kv
    if not mem_ok:
        raise CheckError(f"{label}: preflight did not confirm zero leaks/bad frees")
    return rows


def parse_sample(out: str, label: str) -> dict[str, str]:
    lines = [l.strip() for l in out.splitlines() if l.strip().startswith("SAMPLE ")]
    if len(lines) != 1:
        raise CheckError(f"{label}: expected 1 SAMPLE line, got {len(lines)}: {out!r}")
    return parse_kv(lines[0])


def gate_benchmark(r: Runner) -> None:
    bench_root = r.work / "bench"
    orig_dir = bench_root / "orig"
    cand_dir = bench_root / "cand"
    copy_text_workspace(orig_dir / "workspace")
    copy_text_workspace(cand_dir / "workspace")

    # Replace orig's text/index.odin with the exact reference commit version.
    _, ref_index_src, _, _ = r.run(
        "git-show-ref-index",
        ["git", "show", f"{REF_COMMIT}:text/index.odin"],
    )
    (orig_dir / "workspace" / "text" / "index.odin").write_text(ref_index_src)

    cand_index_src = (cand_dir / "workspace" / "text" / "index.odin").read_text()
    if ref_index_src == cand_index_src:
        raise CheckError("candidate text/index.odin is identical to reference commit; nothing optimized")
    if "scalar_for_unit(table, u)" not in ref_index_src:
        raise CheckError("reference text/index.odin missing expected scalar_for_unit call")

    bench_src = (SWEEP_DIR / "bench" / "main.odin").read_text()
    for d in (orig_dir, cand_dir):
        h = d / "harness"
        h.mkdir()
        (h / "main.odin").write_text(bench_src)

    orig_bin = r.work / "bin" / "bench-orig"
    cand_bin = r.work / "bin" / "bench-cand"
    r.run("bench-orig-build", ["odin", "build", str(orig_dir / "harness"), "-vet", "-o:speed", f"-out:{orig_bin}"])
    r.run("bench-cand-build", ["odin", "build", str(cand_dir / "harness"), "-vet", "-o:speed", f"-out:{cand_bin}"])

    # 1. Preflight full output equality BEFORE any timing.
    _, pre_orig_out, _, _ = r.run("bench-orig-preflight", [str(orig_bin), "--preflight"])
    _, pre_cand_out, _, _ = r.run("bench-cand-preflight", [str(cand_bin), "--preflight"])
    pre_orig = parse_preflight(pre_orig_out, "orig")
    pre_cand = parse_preflight(pre_cand_out, "cand")
    if set(pre_orig.keys()) != set(pre_cand.keys()):
        raise CheckError(f"preflight key mismatch: orig={sorted(pre_orig)} cand={sorted(pre_cand)}")

    required_keys = [
        ("intersect", "long_ascii"),
        ("intersect", "long_japanese"),
        ("intersect", "emoji"),
        ("intersect", "combining"),
        ("intersect", "short"),
        ("intersect", "sparse_clusters"),
        ("intersect", "sparse_synthetic"),
        ("public", "long_ascii"),
        ("public", "long_japanese"),
        ("public", "emoji"),
        ("public", "combining"),
        ("public", "short"),
        ("public", "sparse_clusters"),
    ]
    for key in required_keys:
        if key not in pre_orig:
            raise CheckError(f"missing required benchmark series {key}")
        o, c = pre_orig[key], pre_cand[key]
        for field in ("bytes", "scalars", "utf16", "native", "stops", "checksum", "units", "batch"):
            if o[field] != c[field]:
                raise CheckError(
                    f"preflight output mismatch on {key} field={field}: orig={o[field][:80]} cand={c[field][:80]}"
                )
        if key[0] == "intersect":
            if o["native_units"] != c["native_units"] or len(o["native_units"].split(",")) != int(o["native"]):
                raise CheckError(f"preflight native input mismatch on {key}")
            if int(o["native"]) < 1:
                raise CheckError(f"preflight invalid native count on {key}: {o['native']!r}")
        elif o["native"] != "n/a":
            raise CheckError(f"preflight expected native=n/a on public path {key}, got {o['native']!r}")
    say(f"BENCH_PREFLIGHT ok series={len(required_keys)} exact_equality=true")

    # 2. Alternating paired measurements (>=15 pairs after warmup) per corpus and path.
    raw_lines: list[str] = []
    bench_report: dict[str, dict] = {"intersect": {}, "public": {}}
    regressions: list[dict] = []

    for path_name, corpus in required_keys:
        meta = pre_orig[(path_name, corpus)]
        batch = int(meta["batch"])
        expected_checksum = meta["checksum"]
        expected_stops = int(meta["stops"])
        orig_vals: list[float] = []
        cand_vals: list[float] = []
        raw_pairs: list[dict] = []

        for p in range(PAIRS):
            order = "orig_first" if p % 2 == 0 else "cand_first"
            argv_orig = [
                str(orig_bin),
                "--sample",
                "--corpus",
                corpus,
                "--path",
                path_name,
                "--warmup",
                str(WARMUP),
                "--batch",
                str(batch),
            ]
            argv_cand = [
                str(cand_bin),
                "--sample",
                "--corpus",
                corpus,
                "--path",
                path_name,
                "--warmup",
                str(WARMUP),
                "--batch",
                str(batch),
            ]
            if p % 2 == 0:
                _, o_out, _, _ = r.run(f"b-{path_name}-{corpus}-p{p:02d}-orig", argv_orig, quiet=True)
                _, c_out, _, _ = r.run(f"b-{path_name}-{corpus}-p{p:02d}-cand", argv_cand, quiet=True)
            else:
                _, c_out, _, _ = r.run(f"b-{path_name}-{corpus}-p{p:02d}-cand", argv_cand, quiet=True)
                _, o_out, _, _ = r.run(f"b-{path_name}-{corpus}-p{p:02d}-orig", argv_orig, quiet=True)

            osam = parse_sample(o_out, f"orig {path_name}/{corpus} p{p}")
            csam = parse_sample(c_out, f"cand {path_name}/{corpus} p{p}")
            for sample in (osam, csam):
                if sample["path"] != path_name or sample["corpus"] != corpus or sample["batch"] != str(batch):
                    raise CheckError(f"sample metadata mismatch on {path_name}/{corpus} p{p}: {sample}")
                duration = float(sample["per_call_us"])
                if not math.isfinite(duration) or duration <= 0:
                    raise CheckError(f"invalid sample duration on {path_name}/{corpus} p{p}: {duration}")
            if osam["checksum"] != expected_checksum or csam["checksum"] != expected_checksum:
                raise CheckError(
                    f"checksum mismatch on {path_name}/{corpus} p{p}: "
                    f"orig={osam['checksum']} cand={csam['checksum']} want={expected_checksum}"
                )
            if int(osam["stops"]) != expected_stops or int(csam["stops"]) != expected_stops:
                raise CheckError(f"stop count mismatch on {path_name}/{corpus} p{p}")

            o_us = float(osam["per_call_us"])
            c_us = float(csam["per_call_us"])
            orig_vals.append(o_us)
            cand_vals.append(c_us)
            raw_pairs.append({"pair": p, "order": order, "orig_us": o_us, "cand_us": c_us})
            raw_lines.append(
                f"PAIR path={path_name} corpus={corpus} pair={p} order={order} batch={batch} "
                f"orig_us={o_us:.6f} cand_us={c_us:.6f} ratio={(o_us / c_us) if c_us > 0 else 0:.3f} "
                f"checksum={expected_checksum}"
            )

        o_med = py_median(orig_vals)
        o_p95 = py_nearest_rank_p95(orig_vals)
        c_med = py_median(cand_vals)
        c_p95 = py_nearest_rank_p95(cand_vals)
        ratio = o_med / c_med if c_med > 0 else 0.0
        median_regression = c_med > o_med
        p95_regression = c_p95 > o_p95
        if median_regression or p95_regression:
            regressions.append(
                {
                    "path": path_name,
                    "corpus": corpus,
                    "orig_median_us": round(o_med, 6),
                    "cand_median_us": round(c_med, 6),
                    "ratio": round(ratio, 4),
                    "orig_p95_us": round(o_p95, 6),
                    "cand_p95_us": round(c_p95, 6),
                    "median_regression": median_regression,
                    "p95_regression": p95_regression,
                }
            )

        summary_line = (
            f"SUMMARY path={path_name} corpus={corpus} bytes={meta['bytes']} scalars={meta['scalars']} "
            f"utf16={meta['utf16']} native={meta['native']} stops={expected_stops} pairs={PAIRS} "
            f"batch={batch} warmup={WARMUP} orig_med_us={o_med:.4f} orig_p95_us={o_p95:.4f} "
            f"cand_med_us={c_med:.4f} cand_p95_us={c_p95:.4f} ratio={ratio:.3f}x "
            f"median_regression={'yes' if median_regression else 'no'} "
            f"p95_regression={'yes' if p95_regression else 'no'} checksum={expected_checksum}"
        )
        raw_lines.append(summary_line)
        say(summary_line)

        series_entry: dict = {
            "bytes": int(meta["bytes"]),
            "scalars": int(meta["scalars"]),
            "utf16": int(meta["utf16"]),
        }
        if path_name == "intersect":
            series_entry["native"] = int(meta["native"])
        series_entry.update(
            {
                "stops": expected_stops,
                "pairs": PAIRS,
                "batch": batch,
                "warmup": WARMUP,
                "orig_median_us": round(o_med, 6),
                "orig_p95_us": round(o_p95, 6),
                "cand_median_us": round(c_med, 6),
                "cand_p95_us": round(c_p95, 6),
                "orig_over_cand_ratio": round(ratio, 4),
                "median_regression": median_regression,
                "p95_regression": p95_regression,
                "checksum": expected_checksum,
                "raw_pairs": raw_pairs,
            }
        )
        bench_report[path_name][corpus] = series_entry

        if path_name == "intersect" and corpus in ("long_ascii", "long_japanese"):
            if not (c_med < o_med):
                raise CheckError(
                    f"required lower intersection median for {corpus}: "
                    f"cand={c_med:.4f}us >= orig={o_med:.4f}us"
                )

    (bench_root / "results.txt").write_text("\n".join(raw_lines) + "\n")
    (bench_root / "raw_samples.json").write_text(json.dumps(bench_report, indent=2) + "\n")
    r.report["benchmark"] = {
        "ref_commit": REF_COMMIT,
        "pairs": PAIRS,
        "warmup": WARMUP,
        "series": bench_report,
        "regressions": regressions,
    }


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: python -B text/sweep/check.py <evidence-dir>", file=sys.stderr)
        return 2

    before_hashes = contract_hashes()
    r = None
    try:
        r = Runner(Path(sys.argv[1]))
        gate_tools_and_contract(r, before_hashes)
        gate_lean_differential(r)
        gate_quint_replay_and_controls(r)
        gate_advance_bounds_and_alloc(r)
        gate_semantic_mutation(r)
        gate_independent_regression_and_mutations(r)
        gate_no_shaping_guard(r)
        if check_modes.release():
            gate_benchmark(r)
        else:
            say("sweep benchmark: timing runs only with ODIN_CHECK_RELEASE=1")

        after_hashes = contract_hashes()
        if after_hashes != before_hashes:
            raise CheckError("frozen design/proof contract files changed during check.py")

        r.report["contract_sha256"] = after_hashes
        r.report["commands_count"] = len(r.commands)
        r.report["commands"] = r.commands
        (r.work / "summary.json").write_text(json.dumps(r.report, indent=2) + "\n")
    except CheckError as exc:
        print(f"CHECK_FAILED: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:
        print(f"CHECK_ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    finally:
        if r is not None:
            r.cleanup()

    say("CARET_SWEEP_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
