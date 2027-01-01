#!/usr/bin/env python3
"""Fail-closed acceptance gate for the Gekko status_item package.

Run from the repository root, in the foreground:

    mise exec -- python -B status_item/check.py

It never invokes `mise run test` and never writes sources: every control runs on a copy.
Gates, in order (a missing piece of evidence is a failure, never a skip):

  tools and hygiene            versions, reviewed imports, forbidden dependencies, required
                               theorem and test names, package-private seams
  Lean                         warnings-as-errors olean compilation and the executable Lean oracle on a common corpus
  oracle                       the Odin driver of the PRODUCTION state decisions, compared
                               exactly with Lean in each selected mode
  builds and closures          dependency closures with deps.py through a `-vet` forwarding
                               wrapper, headless and framework checks, visibility negatives
  Odin tests                   state (worker threads), facade worker_rejection, and one
                               main-thread process per native scenario, in each selected mode,
                               memory tracking with bad memory fatal
  example                      the external consumer `--smoke`, in each selected mode
  Quint and replay             directed scenarios and two seeded random sets
                               (rust backend, ITF), replayed against production transitions
  baseline then controls       a false Lean conclusion, a flipped production decision seen by
                               the oracle comparison, a corrupted ITF post-state, and a disabled
                               stale-token guard seen by the replay

Evidence (every child's argv, seed, exit status, timeout and complete log) lives in a unique
`status-item.XXXXXXXX` directory under Raven home; `summary.log` there is published atomically as
`status-item-check.log` in Raven home on every outcome. Scratch space is a private run directory under
the odin_paths build root; only that run is removed.
"""

import hashlib
import json
import os
import platform
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
import fault_controls
import gate_verdicts
import check_modes  # noqa: E402
import check_tools  # noqa: E402
import raven_output  # noqa: E402
import check_runner  # noqa: E402
import owned_group  # noqa: E402

PKG = REPO / "status_item"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
TEST_DEFINES = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_CLIPBOARD=false",
]
NATIVE_TIMEOUT = 30
OTHER_TIMEOUT = 300
SCENARIOS = ["hosted", "fresh_accessory", "fault_injection", "stress_witness", "media_content", "media_actions",
             "media_faults"]
RANDOM_SEEDS = [20261215, 20261216]
RANDOM_SAMPLES = 50
RANDOM_TRACES = 50
RANDOM_STEPS = 60
DIRECTED = [  # name, budget, seed
    ("capacity", 24, 11), ("rollback", 32, 12), ("routes", 32, 13),
    ("fifo", 100, 14), ("callback", 40, 15), ("reset", 48, 16), ("media", 64, 17), ("popover", 40, 18),
]
U64 = 2**64 - 1
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")

REQUIRED_THEOREMS = [
    "publish_serial_gt", "publish_lifetime", "publish_clears", "publish_in_u64", "reject_identity",
    "exhausted_cannot_update", "reuse_excludes_old", "choose_all_live", "chooseCode_full",
    "choose_skips_exhausted", "send_busy_first", "send_accepted_iff", "send_stale_before_foreign",
    "send_full_sets_only_overflow", "send_rejected_preserves", "accepted_bounded", "pop_head",
    "pop_empty", "take_returns_prior_and_clears", "take_invalid_preserves", "icon_bounded",
    "zero_sections_empty", "empty_section_rejected", "separator_after_separator_rejected",
    "trailing_separator_rejected", "dispatch_busy_implies_pump_busy",
    "choose_exhausted_none", "chooseCode_exhausted", "take_busy_preserves", "take_keeps_fifo",
    "icon_offset_bounded", "normalize_length_le", "normalize_no_leading_sep",
    "normalize_no_trailing_sep", "normalize_no_consecutive_sep", "normalize_ids_unique_nonzero",
    "normalize_row_kinds", "inv_publish", "inv_detach", "inv_pop", "inv_send", "send_step_inv",
    # media extension
    "absent_canonical", "memberOk_iff", "member_cost_packed", "member_cost_bounded", "complete_iff",
    "pair_accept_eq", "pair_accept_iff", "pair_one_sided_rejected", "pair_one_sided_rejected_sym",
    "pair_present_facts", "pair_cost_packed", "pair_equal_points", "row_end_bounded", "max_strip_pair_cost",
    "max_menu_pair_cost", "largest_member_is_8_mib", "button_conflict_rejected", "debit_fold_eq",
    "debit_fold_success_iff", "debit_fold_remainder", "budget_late_row_rejected",
    "traverse_invalid_rejected", "traverse_map_some", "revision_invalid_rejected",
    "revision_remainder_exact", "revision_late_excess", "exact_fill_accepted", "exact_fill_plus_min_rejected",
    "twelve_rows_accepted", "thirteen_rows_rejected", "strip_four_rows_accepted", "strip_five_rows_rejected",
    "text_accepts_iff", "tooltip_inclusive_limit", "tooltip_over_limit_rejected", "label_bound_independent",
    "separator_with_images_rejected", "media_failure_preserves_slot", "media_failure_preserves_queue",
]
REQUIRED_STATE_TESTS = [
    "string_limits", "icon_rules", "section_normalization", "count_limits", "publication_and_serials",
    "rejected_update_preserves_everything", "capacity_and_exhaustion", "fifo_semantics",
    "send_precedence_and_identity", "guard_masks", "dispatch_state_precedence", "independent_slots",
    "candidate_commit_guards",
    # media extension (state/media_test.odin)
    "tooltip_limits", "forged_descriptors", "icon_length_and_legacy", "pair_rules", "media_sources",
    "image_budget", "required_fixture", "media_publication",
    "look_rules", "click_table", "press_full_queue_closes", "primary_rules", "secondary_click_rules",
    "place_on_displays",
]
# Production decisions the oracle and replay drivers must call, never re-implement.
DECISION_PROCS = ["busy", "enter", "leave", "normalize", "validate_spec", "valid_icon", "valid_string",
                  "choose_slot", "prepare_attach", "prepare_update", "commit", "detach", "push", "pop", "poll",
                  "take_overflow", "send_entered", "send", "slot_of", "click", "press", "dismiss",
                  "valid_text", "valid_tooltip", "slice_span_ok", "icon_length", "icon_absent", "present_cost",
                  "legacy_scale_ok", "pair_absent", "pair_cost", "debit", "valid_button_media", "normalize_budget"]
REQUIRED_NATIVE_TESTS = ["worker_rejection"] + SCENARIOS

# Reviewed direct imports per source file.
IMPORTS = {
    "status_item/state/state.odin": {"core:unicode/utf8"},
    "status_item/state/state_test.odin": {"core:math", "core:testing"},
    "status_item/state/media_test.odin": {"core:testing"},
    "status_item/state/popover.odin": set(),
    "status_item/state/popover_test.odin": {"core:testing"},
    "status_item/popover.odin": {"base:intrinsics", "base:runtime", "state",
                                 "core:sys/darwin/Foundation", "core:sys/darwin/ObjectiveC"},
    "status_item/popover_test.odin": {"base:intrinsics", "core:fmt", "core:testing", "core:sys/darwin/Foundation",
                                      "core:sys/darwin/ObjectiveC"},
    "status_item/status_item.odin": {"base:intrinsics", "state", "core:sys/darwin/Foundation"},
    "status_item/native.odin": {"base:intrinsics", "base:runtime", "core:mem", "state",
                                "core:sys/darwin/Foundation", "core:sys/darwin/ObjectiveC"},
    "status_item/native_test.odin": {"base:intrinsics", "core:testing", "state", "core:sys/darwin/Foundation"},
    "status_item/consumer_test/consumer_test.odin": {"core:testing", "core:thread", "../"},
    "status_item/example/main.odin": {"core:fmt", "core:mem", "core:os", "../"},
    "status_item/oracle/main.odin": {"core:fmt", "core:mem", "core:os", "core:strconv", "core:strings", "../state"},
    "status_item/replay/main.odin": {"core:encoding/json", "core:fmt", "core:mem", "core:os", "core:strings",
                                    "../../vendor/raven/quint-odin", "../state"},
}
FORBIDDEN_FACADE = re.compile(r"\b(window|metal|Metal|MetalKit|bridge|gputest)\b|vendor:darwin/Metal")
FORBIDDEN_DIRS = ["window", "metal", "ui", "bridge", "text", "ime"]
CLOSURES = {
    "state": {"status_item/state"},
    "facade": {"status_item", "status_item/state"},
    "replay": {"status_item/replay", "status_item/state", "vendor/raven/quint-odin"},
    "oracle": {"status_item/oracle", "status_item/state"},
    "example": {"status_item/example", "status_item", "status_item/state"},
}


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def no_duplicate_keys(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate key {k}")
        out[k] = v
    return out


def itf_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


# ---- harness -----------------------------------------------------------------------------------

class Harness:
    def __init__(self):
        self.started = time.time()
        os.chdir(REPO)
        self.prior_summary = None
        old = raven_output.home() / "status-item-check.log"
        if old.is_file():
            # Retry discipline: read the previous summary (and its logs) before replacing it.
            self.prior_summary = old.read_text()
            print("previous status-item-check.log (tail):", flush=True)
            print("".join(self.prior_summary.splitlines(True)[-12:]), flush=True)
        self.prior_media = None
        media_log = raven_output.home() / "status-media-check.log"
        if media_log.is_file():
            # The coordinator's foreground transcript: read on retries, never written or replaced here.
            self.prior_media = media_log.read_text(errors="replace")
            print("previous status-media-check.log (tail):", flush=True)
            print("".join(self.prior_media.splitlines(True)[-12:]), flush=True)
        # The unique run directory exists before any probe: every artifact below is run-local.
        self.run_dir = raven_output.fresh("status-item.")
        check_tools.use_pinned_lean(REPO, os.environ)
        for tool in ("odin", "quint", "lean", "otool", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        # ODIN_BUILD_ROOT lives inside the run; `root` is resolved with the real HOME before anything
        # changes it, and the private scratch run is created under it.
        self.build_root = self.run_dir / "build-root"
        self.build_root.mkdir()
        path_env = dict(os.environ, ODIN_BUILD_ROOT=str(self.build_root))
        scratch_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True,
                                      text=True, check=True, env=path_env).stdout.strip()
        if not scratch_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        if not Path(scratch_root).resolve().is_relative_to(self.run_dir):
            raise Gate(f"build root {scratch_root} is outside the run directory {self.run_dir}")
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.scratch = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.scratch), TMP=str(self.scratch), TEMP=str(self.scratch),
                        ODIN_BUILD_ROOT=str(self.build_root))
        for sub in ("logs", "bin", "lean", "oracle", "quint", "neg", "controls"):
            (self.run_dir / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0
        self.odin_root = None
        self.lock, self.local = threading.RLock(), threading.local()
        os.environ.update(TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])
        self.summary = open(self.run_dir / "summary.log", "w")
        self.say(f"status_item check run directory: {self.run_dir}")
        self.say(f"scratch: {self.scratch}")

    def say(self, line):
        with self.lock:
            self.summary.write(line + "\n")
            self.summary.flush()
            print(line, flush=True)

    def last(self):
        """The newest command of the calling line."""
        return self.local.command

    def build(self, name, package, **options):
        """A test binary from the shared helper; control copies pass scratch."""
        with self.lock:
            self.counter += 1
            number = self.counter
        log = self.run_dir / "logs" / f"{number:03d}-{name}.log"
        argv = ["odin_binary", str(package), *(f"{k}={v}" for k, v in options.items())]
        t0, failure = time.time(), None
        try:
            binary = check_runner.odin_binary(package, **options)
            text, rc = binary.log.read_text() + ("reused\n" if binary.reused else ""), 0
        except (check_runner.CompileError, ValueError) as e:
            text, rc, failure = str(e), 1, Gate(f"{name}: build failed, log {log}")
        log.write_text("$ " + " ".join(argv) + "\n" + text + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "seed": None, "mode": options.get("mode"),
                                  "exit": rc, "status": str(rc), "log": str(log), "expected_failure": False,
                                  "seconds": round(time.time() - t0, 2)})
            self.say(f"[{number:03d}] {name}: exit={rc} seed=None log={log}")
        if failure:
            raise failure
        return binary

    def run(self, name, argv, timeout=OTHER_TIMEOUT, expect_fail=False, env=None, seed=None, mode=None,
            stdout_to=None):
        """Runs one foreground child in its own process group. On timeout the group is killed and
        reaped, the failure is recorded and the partial log is kept. Returns (stdout, stderr)."""
        with self.lock:
            self.counter += 1
            number = self.counter
        log = self.run_dir / "logs" / f"{number:03d}-{name}.log"
        argv = [str(a) for a in argv]
        t0 = time.time()
        timed_out = False
        # An owned process group (not a detached session): the group is signalled on timeout and
        # swept after exit, and the child is reaped before the next command starts.
        proc = subprocess.Popen(argv, cwd=REPO, env=env or self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, process_group=0)
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            owned_group.sweep_group(proc.pid)
            out, err = proc.communicate()
        owned_group.sweep_group(proc.pid)  # nothing of this command may outlive it
        rc = proc.returncode
        out_s, err_s = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + "\n")
            f.write("--- STDOUT ---\n")
            f.write(out_s if stdout_to is None else f"(written to {stdout_to})\n")
            f.write("--- STDERR ---\n")
            f.write(err_s)
            f.write(f"\n--- EXIT {'TIMEOUT' if timed_out else rc} after {time.time() - t0:.1f}s ---\n")
        if stdout_to is not None:
            Path(stdout_to).write_text(out_s)
        status = "timeout" if timed_out else ("signal" if rc is not None and rc < 0 else str(rc))
        self.local.command = {"name": name, "argv": argv, "seed": seed, "mode": mode, "exit": rc,
                              "status": status, "log": str(log), "expected_failure": expect_fail,
                              "seconds": round(time.time() - t0, 2)}
        with self.lock:
            self.commands.append(self.local.command)
        self.say(f"[{number:03d}] {name}: exit={status} seed={seed} log={log}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout}s, partial log {log}")
        if rc is not None and rc < 0 and not expect_fail:
            raise Gate(f"{name}: killed by signal {-rc}, log {log}")
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        return out_s, err_s

    def finish(self, ok, error):
        try:
            shutil.rmtree(self.scratch)
        except FileNotFoundError:
            pass
        except OSError as e:
            ok = False
            error = f"{error + '; ' if error else ''}cleanup of {self.scratch} failed: {e}"
        self.say("")
        self.say("commands:")
        for c in self.commands:
            self.say(f"  {c['name']}: argv={' '.join(c['argv'])}")
            self.say(f"    seed={c['seed']} mode={c['mode']} exit={c['status']} seconds={c['seconds']} log={c['log']}")
        self.say("coverage: " + json.dumps(self.coverage, sort_keys=True))
        self.say("notes: " + json.dumps(self.notes, sort_keys=True))
        self.say(f"RESULT {'PASS' if ok else 'FAIL'}: {error or ''}")
        self.say(f"FINAL EXIT STATUS {0 if ok else 1}")
        self.summary.close()
        manifest = {"overall_exit": 0 if ok else 1, "error": error, "commands": self.commands,
                    "coverage": self.coverage, "notes": self.notes, "evidence": str(self.run_dir)}
        (self.run_dir / "manifest.json").write_text(json.dumps(manifest, indent=1))
        tmp = raven_output.home() / f"status-item-check.log.{os.getpid()}"
        shutil.copyfile(self.run_dir / "summary.log", tmp)
        os.replace(tmp, raven_output.home() / "status-item-check.log")
        return ok, error


# ---- hygiene -----------------------------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def strip_lean_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def test_names(path):
    return re.findall(r"^@\(test\)\s*\n(\w+) :: proc\(t: \^testing\.T\)", Path(path).read_text(), re.M)


def check_hygiene(h):
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
    for rel in IMPORTS:
        text = re.sub(r"//[^\n]*", "", (REPO / rel).read_text())
        if "status_item/state" in rel or "replay" in rel or "oracle" in rel:
            if re.search(r"vendor:darwin|sys/darwin|AppKit|foreign import", text):
                raise Gate(f"{rel}: headless code must not reach AppKit, Foundation or foreign libraries")
        if rel == "status_item/popover.odin":
            text = text.replace('"window"', '')  # AppKit's NSView selector
        if FORBIDDEN_FACADE.search(text) and not rel.endswith("_test.odin"):
            raise Gate(f"{rel}: forbidden window/metal reference")
    for rel in ("status_item/oracle/main.odin", "status_item/replay/main.odin"):
        text = (REPO / rel).read_text()
        for name in DECISION_PROCS:
            if re.search(rf"^{name}\s*::\s*proc", text, re.M):
                raise Gate(f"{rel} re-implements the production decision `{name}`; it must call state")
    state_src = "\n".join((REPO / rel).read_text() for rel in
                           ("status_item/state/state.odin", "status_item/state/popover.odin"))
    if re.search(r"^g_\w+\s*:", state_src, re.M):
        raise Gate("state must have no mutable globals")
    native = (REPO / "status_item/native.odin").read_text()
    for name in ("g_registry", "g_target_class"):
        if not re.search(rf'@\(private = "package"\)\n{name}:', native):
            raise Gate(f"{name} must be declared @(private = \"package\") in native.odin")
    # Borrowed client data must never be retained: no string, slice, spec, plan, image or proc
    # field in the installed graph, the registry slot or the route.
    for rel, struct in (("status_item/native.odin", "Graph"), ("status_item/state/state.odin", "Slot"),
                        ("status_item/state/state.odin", "Route"), ("status_item/state/state.odin", "Registry"),
                        ("status_item/state/state.odin", "Event"), ("status_item/state/state.odin", "Token")):
        text = re.sub(r"//[^\n]*", "", (REPO / rel).read_text())
        m = re.search(rf"^{struct} :: struct \{{(.*?)^\}}", text, re.M | re.S)
        if not m:
            raise Gate(f"{rel}: struct {struct} not found")
        if re.search(r"\[\]|\bstring\b|\bcstring\b|\bIcon\b|\bImage_Pair\b|\bSpec\b|\bPlan\b|\bFlat\b|\bproc\b|\brawptr\b|\[dynamic\]|\bmap\b",
                     m.group(1)):
            raise Gate(f"{rel}: {struct} holds borrowed client data or a closure")
    state_text = (REPO / "status_item/state/state.odin").read_text()
    for const in ("MAX_TOOLTIP :: 16384", "MAX_STRING :: 1024", "MAX_IMAGE_BYTES :: 16 * 1024 * 1024",
                  "MAX_STRIP_W :: 4096", "MAX_STRIP_H :: 512", "MAX_DIM :: 512"):
        if const not in state_text:
            raise Gate(f"state.odin must define `{const}`")
    state_tests = [name for path in sorted((PKG / "state").glob("*_test.odin")) for name in test_names(path)]
    native_tests = test_names(PKG / "native_test.odin")
    for need in REQUIRED_STATE_TESTS:
        if need not in state_tests:
            raise Gate(f"state_test.odin lacks the required test {need}")
    for need in REQUIRED_NATIVE_TESTS:
        if need not in native_tests:
            raise Gate(f"native_test.odin lacks the required test {need}")
    h.coverage["state_tests"] = len(state_tests)
    h.coverage["native_tests"] = len(native_tests)
    lean = strip_lean_comments((PKG / "Contract.lean").read_text())
    for token in ("sorry", "axiom", "partial", "unsafe", "native_decide", "extern", "implemented_by", "csimp",
                  "admit", "opaque"):
        if re.search(rf"\b{token}\b", lean):
            raise Gate(f"status_item/Contract.lean uses forbidden `{token}`")
    if re.search(r"\bIO\b|\bdef main\b", lean):
        raise Gate("status_item/Contract.lean must stay pure")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"\btheorem {thm}\b", lean):
            raise Gate(f"status_item/Contract.lean lacks theorem {thm}")
    if "import status_item.Contract" not in (PKG / "Eval.lean").read_text():
        raise Gate("Eval.lean must import status_item.Contract")
    for rel in ("lifecycle.qnt",):
        if not (PKG / rel).is_file():
            raise Gate(f"missing {rel}")
    h.coverage["theorems_required"] = len(REQUIRED_THEOREMS)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    out, _ = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in out:
        raise Gate(f"Odin dev-2026-12 required, got {out.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: the coordinator must run `mise run build:raven` first")
    if not (REPO / "vendor/raven/quint-odin/replay.odin").is_file():
        raise Gate("missing pinned vendor/raven sources")
    q, _ = h.run("quint-version", ["quint", "--version"])
    lean_v, _ = h.run("lean-version", ["lean", "--version"])
    if not q.strip().startswith("0.35"):
        raise Gate(f"Quint 0.35.x required, got {q.strip()!r}")
    h.notes["versions"] = {"odin": out.strip(), "quint": q.strip(), "lean": lean_v.strip(),
                           "python": platform.python_version(), "machine": platform.platform()}


# ---- corpus (deterministic) ----------------------------------------------------------------------

ONE_BITS, TWO_BITS, EIGHT_BITS = 0x3FF0000000000000, 0x4000000000000000, 0x4020000000000000
MEDIA_GROUPS = list(range(1, 17))


def media_cases(add):
    """Media records (see status_item/Eval.lean): grp, title text, tooltip text, legacy icon, strip pair,
    sections of rows. Every group has independent positive and negative cases; nothing here carries an
    expected decision, Lean and the production oracle each decide."""

    def D(w, h, bits, tmpl=0, ptr=1, neg=0, mag=None):
        return [w, h, bits, tmpl, ptr, neg, w * h * 4 if mag is None else mag]

    ABS = [0, 0, 0, 0, 0, 0, 0]

    def P(w, h, t=0):
        return D(w, h, ONE_BITS, t), D(2 * w, 2 * h, TWO_BITS, t)

    def T(n=0, sel=0):
        return [n, sel]

    def row(i, pair=(ABS, ABS), flags=1, title=None, kind=0):
        return [kind, i, flags] + (title or T(1)) + list(pair[0]) + list(pair[1])

    def sep(pair=(ABS, ABS), title=None):
        return [1, 0, 0] + (title or T(0)) + list(pair[0]) + list(pair[1])

    def rec(grp, secs=(), bt=None, tip=None, legacy=ABS, strip=(ABS, ABS)):
        out = [grp] + (bt or T(1)) + (tip or T(0)) + list(legacy) + list(strip[0]) + list(strip[1]) + [len(secs)]
        for s in secs:
            out.append(len(s))
            for r in s:
                out += r
        add("media", out)

    one_sec = lambda *rows_: [list(rows_)]

    # 1 minima and maxima per destination
    for w, h in ((1, 1), (2048, 256), (2048, 1), (1, 256), (1000, 100)):
        rec(1, strip=P(w, h))
    for w, h in ((1, 1), (256, 256), (255, 255), (1, 256), (256, 1)):
        rec(1, one_sec(row(1, P(w, h))), strip=P(2, 2))
    rec(1, one_sec(row(1, P(2048, 256))))          # a strip-sized pair on an action
    rec(1, one_sec(row(1, P(257, 1))))
    rec(1)
    # 2 axis maxima +-1
    for w, h in ((2049, 1), (1, 257), (2049, 257), (2047, 255), (2048, 255), (2047, 256)):
        rec(2, strip=P(w, h))
    for w, h in ((257, 256), (256, 257), (256, 256), (255, 256)):
        rec(2, one_sec(row(1, P(w, h))))
    # 3 odd dimensions, width/height mismatch, swapped siblings
    a, b = P(3, 5)
    rec(3, strip=(a, b))
    rec(3, strip=(a, D(7, 10, TWO_BITS)))
    rec(3, strip=(a, D(6, 11, TWO_BITS)))
    rec(3, strip=(a, D(5, 10, TWO_BITS)))
    rec(3, strip=(a, D(6, 9, TWO_BITS)))
    rec(3, strip=(a, D(12, 20, TWO_BITS)))
    rec(3, strip=(b, a))
    rec(3, one_sec(row(1, (b, a))))
    rec(3, one_sec(row(1, P(3, 5))))
    rec(3, strip=(a, D(3, 5, TWO_BITS)))
    # 4 scale bits: adjacent patterns, NaN, infinities, -0
    odd_bits = [0, ONE_BITS + 1, ONE_BITS - 1, TWO_BITS + 1, TWO_BITS - 1, 0x7FF8000000000000, 0x7FF0000000000000,
                0xFFF0000000000000, 0x8000000000000000, 0xBFF0000000000000, 0x4008000000000000]
    for bits in odd_bits:
        a, b = P(4, 3)
        rec(4, strip=(D(4, 3, bits), b))
        rec(4, one_sec(row(1, (a, D(8, 6, bits)))))
    rec(4, strip=(D(4, 3, TWO_BITS), D(8, 6, TWO_BITS)))
    rec(4, strip=(D(4, 3, ONE_BITS), D(8, 6, ONE_BITS)))
    rec(4, strip=P(4, 3))
    # 5 template flags
    a, b = P(4, 3, 1)
    rec(5, strip=(a, b))
    rec(5, one_sec(row(1, P(4, 3, 1))))
    rec(5, strip=(D(4, 3, ONE_BITS, 1), D(8, 6, TWO_BITS, 0)))
    rec(5, strip=(D(4, 3, ONE_BITS, 0), D(8, 6, TWO_BITS, 1)))
    rec(5, one_sec(row(1, (D(4, 3, ONE_BITS, 1), D(8, 6, TWO_BITS, 0)))))
    # 6 missing siblings and noncanonical empties
    a, b = P(4, 3)
    rec(6, strip=(ABS, ABS))
    rec(6, strip=(a, ABS))
    rec(6, strip=(ABS, b))
    rec(6, one_sec(row(1, (a, ABS))))
    rec(6, one_sec(row(1, (ABS, b))))
    rec(6, strip=(D(0, 0, 0, 0, 1, 0, 0), ABS))             # non-nil empty storage
    rec(6, strip=(ABS, D(0, 0, 0, 0, 1, 0, 0)))
    rec(6, strip=(D(0, 0, 0, 1, 0, 0, 0), ABS))             # template only
    rec(6, strip=(D(0, 0, 0x8000000000000000, 0, 0, 0, 0), ABS))  # negative zero scale
    rec(6, strip=(D(1, 0, 0, 0, 0, 0, 0), ABS))
    rec(6, strip=(D(0, 1, 0, 0, 0, 0, 0), ABS))
    rec(6, strip=(a, D(0, 0, 0, 0, 1, 0, 0)))
    # 7 lengths: short, long, empty storage, nil data, extreme u32 values
    a, b = P(4, 3)
    rec(7, strip=(a, b))
    rec(7, strip=(D(4, 3, ONE_BITS, mag=47), b))
    rec(7, strip=(D(4, 3, ONE_BITS, mag=49), b))
    rec(7, strip=(a, D(8, 6, TWO_BITS, mag=191)))
    rec(7, strip=(a, D(8, 6, TWO_BITS, mag=193)))
    rec(7, strip=(a, D(8, 6, TWO_BITS, ptr=0, mag=0)))
    rec(7, strip=(D(4, 3, ONE_BITS, mag=0), b))
    rec(7, strip=(D(0xFFFFFFFF, 0xFFFFFFFF, ONE_BITS, mag=4), D(0xFFFFFFFE, 0xFFFFFFFE, TWO_BITS, mag=4)))
    rec(7, strip=(D(0x80000000, 0x80000000, ONE_BITS, mag=4), D(0, 0, TWO_BITS, mag=0)))
    rec(7, strip=(D(2048, 256, ONE_BITS), D(4096, 512, TWO_BITS, mag=4096 * 512 * 4 + 1)))
    rec(7, strip=(D(2048, 256, ONE_BITS), D(4096, 512, TWO_BITS)))
    rec(7, one_sec(row(1, (a, D(8, 6, TWO_BITS, mag=193)))))
    rec(7, legacy=D(0xFFFFFFFF, 1, TWO_BITS, mag=4))
    rec(7, legacy=D(4096, 512, TWO_BITS))
    # 8 simultaneous sources and unused fields
    a, b = P(4, 3)
    rec(8, legacy=D(4, 3, TWO_BITS))
    rec(8, strip=(a, b))
    rec(8, legacy=D(4, 3, TWO_BITS), strip=(a, b))
    rec(8, legacy=D(512, 512, TWO_BITS), strip=P(2, 2))
    rec(8, legacy=ABS, strip=(a, D(8, 6, TWO_BITS + 1)))
    rec(8, legacy=D(4, 3, 0), strip=(ABS, ABS))
    # 9 separators
    a, b = P(2, 2)
    rec(9, one_sec(row(1), sep(), row(2)))
    rec(9, one_sec(row(1), sep((a, b)), row(2)))
    rec(9, one_sec(row(1), sep((a, ABS)), row(2)))
    rec(9, one_sec(row(1), sep((ABS, b)), row(2)))
    rec(9, one_sec(row(1), sep((ABS, ABS), T(1)), row(2)))
    rec(9, [[row(1, (a, b))], [row(2, (a, b))]])
    rec(9, one_sec(row(1), row(2, kind=2)))
    # 10 a later bad row across a join
    a, b = P(2, 2)
    bad = (a, D(4, 4, TWO_BITS, mag=63))
    rec(10, [[row(1, (a, b))], [row(2, (a, b))]])
    rec(10, [[row(1, (a, b))], [row(2, bad)]])
    rec(10, [[row(1, (a, b)), row(2)], [row(3)], [row(4, bad)]])
    rec(10, [[row(1, (a, b))], [row(1, (a, b))]])
    rec(10, [[row(1)], [row(2, (a, ABS))]])
    # 11 repeated pairs, menu-only and enabled/checked combinations
    a, b = P(2, 2)
    rec(11, one_sec(row(1, (a, b), 0), row(2, (a, b), 1), row(3, (a, b), 3), row(4, (a, b), 2)))
    rec(11, [[row(1, (a, b), 0)], [row(2, (a, b), 0), row(3)]], strip=(a, b))
    rec(11, one_sec(row(1, (a, b)), row(2, (a, D(4, 4, TWO_BITS, 1)))))
    rec(11, one_sec(row(1, (a, b)), row(1, (a, b))))
    # 12 legacy fractional and boundary scales
    for bits in (ONE_BITS, 0x3FF8000000000000, TWO_BITS, 0x4008000000000000, EIGHT_BITS, EIGHT_BITS + 1,
                 ONE_BITS - 1, ONE_BITS + 1, 0, 0x7FF8000000000000, 0x7FF0000000000000, 0xBFF0000000000000,
                 0x8000000000000000):
        rec(12, legacy=D(3, 2, bits))
    rec(12, legacy=D(512, 512, TWO_BITS))
    rec(12, legacy=D(513, 512, TWO_BITS))
    rec(12, legacy=D(512, 513, TWO_BITS))
    rec(12, legacy=D(3, 2, 0x3FF8000000000000, 1))
    rec(12, legacy=D(3, 2, TWO_BITS, 0, 1, 0, 23))
    # 13 tooltip
    for n, sel in ((0, 0), (1, 0), (1024, 0), (1025, 0), (16383, 0), (16384, 0), (16385, 0), (15950, 4),
                   (16384, 1), (16385, 1), (16384, 2), (16384, 3), (16383, 3), (16384, 4), (16383, 4), (2, 1),
                   (1, 2), (1, 3), (40000, 0)):
        rec(13, tip=T(n, sel))
    # 14 titles and labels keep the 1024 bound
    for n, sel in ((1024, 0), (1025, 0), (1024, 1), (1025, 1), (1024, 2), (1024, 3), (1024, 4), (16384, 0)):
        rec(14, bt=T(n, sel))
        rec(14, one_sec(row(1, title=T(n, sel))))
    rec(14, one_sec(row(1)), bt=T(0))
    rec(14, one_sec(row(1, title=T(0))))
    rec(14, one_sec(row(1)), tip=T(1025))
    # 15 budget
    big = P(256, 256)                       # 1,310,720 bytes
    legacy_max = D(512, 512, TWO_BITS)      # 1,048,576
    legacy_narrow = D(511, 512, TWO_BITS)
    minimum = P(1, 1)                       # 20 bytes
    strip_max = P(2048, 256)                # 10,485,760

    def rows_of(n, first=1, pair=big):
        return [row(first + i, pair, flags=i % 2) for i in range(n)]

    rec(15, [rows_of(12)], legacy=legacy_max)                                   # exactly 16,777,216
    rec(15, [rows_of(12)], legacy=legacy_narrow)
    rec(15, [rows_of(12) + [row(13, minimum)]], legacy=legacy_max)               # 20 bytes over
    rec(15, [rows_of(12) + [row(13, minimum)]], legacy=legacy_narrow)
    rec(15, [rows_of(12)])
    rec(15, [rows_of(13)])
    rec(15, [rows_of(4)], strip=strip_max)
    rec(15, [rows_of(5)], strip=strip_max)
    rec(15, [rows_of(4), rows_of(4, 5), rows_of(4, 9)])
    rec(15, [rows_of(4), rows_of(4, 5), rows_of(4, 9), rows_of(1, 13)])
    rec(15, [rows_of(6), rows_of(6, 7)], legacy=legacy_max)
    rec(15, [rows_of(6), rows_of(7, 7)], legacy=legacy_max)
    rec(15, [rows_of(2), rows_of(2, 3)], strip=strip_max)
    rec(15, [rows_of(2), rows_of(3, 3)], strip=strip_max)
    rec(15, [[row(1, big)] * 1, [row(2, big)]], legacy=legacy_max)
    rec(15, [rows_of(12), [row(13, P(256, 256)), row(14, minimum)]])
    # 16 small exhaustive pair combinations, as strip and as action image
    members = [ABS, D(1, 1, ONE_BITS), D(1, 1, ONE_BITS, 1), D(2, 2, TWO_BITS), D(2, 2, TWO_BITS, 1),
               D(2, 2, TWO_BITS, 0, 1, 0, 15), D(1, 1, TWO_BITS)]
    for x in members:
        for y in members:
            rec(16, strip=(x, y))
            rec(16, one_sec(row(1, (x, y))))


def corpus_rows():
    rows = []
    rng = random.Random(20261215)

    def add(kind, ints):
        rows.append((kind, [int(x) for x in ints]))

    def slots_vec(spec):
        v = []
        for live, serial in spec:
            v += [live, serial]
        return v

    patterns = [[(1, 0)] * 16, [(0, 0)] * 16, [(0, U64)] * 16, [(1, U64)] * 16]
    for i in range(16):
        base = [(1, 0)] * 16
        base[i] = (0, 0)
        patterns.append(base)
        ex = [(1, 0)] * 16
        ex[i] = (0, U64)
        patterns.append(ex)
        m = [(1, 3)] * 16
        m[i] = (0, U64 - 1)
        patterns.append(m)
        for j in range(i + 1, 16, 5):
            both = [(1, 0)] * 16
            both[i], both[j] = (0, U64), (0, 7)
            patterns.append(both)
            both2 = [(1, 0)] * 16
            both2[i], both2[j] = (0, U64), (0, U64)
            patterns.append(both2)
    for _ in range(80):
        patterns.append([(rng.randint(0, 1), rng.choice([0, 1, 5, U64 - 1, U64])) for _ in range(16)])
    for p in patterns:
        add("sel", slots_vec(p))
        add("att", slots_vec(p) + [1])
        add("att", slots_vec(p) + [0])
    for valid in (0, 1):
        for life, serial in ((1, 1), (1, 5), (3, 3), (1, U64 - 1), (U64 - 1, U64 - 1), (U64, U64), (1, U64), (5, U64)):
            for spec_ok in (0, 1):
                add("upd", [valid, life, serial, spec_ok])
    send_cases = [(0, 0, 0), (31, 5, 0), (32, 31, 1), (32, 0, 0), (5, 30, 1)]
    for mask in range(16):
        for bits in range(256):
            live, lt, rev, recv, kind, found, en, idnz = [(bits >> k) & 1 for k in range(8)]
            for count, head, ovf in send_cases:
                add("send", [mask, live, lt, rev, recv, kind, 3 if idnz else 0, en, found, count, head, ovf])
    # take_overflow: every guard mask x valid/invalid handle x empty/partial/full queue x bit
    for mask in range(16):
        for valid in (0, 1):
            for count in (0, 5, 32):
                for ovf in (0, 1):
                    add("take", [mask, valid, count, ovf])
    # fifo: directed and random
    add("fifo", [0] + [1] * 32 + [1, 0, 0, 1])
    add("fifo", [31] + [1, 2, 3] * 12 + [0] * 5 + [4] * 3 + [0] * 40)
    add("fifo", [17] + [0, 0, 1, 0, 0])
    add("fifo", [5] + [128, 129 - 1, 3] + [0] * 3)
    for _ in range(300):
        n = rng.randint(1, 90)
        ops = [0 if rng.random() < 0.4 else rng.randint(1, 7) for _ in range(n)]
        add("fifo", [rng.randint(0, 31)] + ops)
    # norm: exhaustive short single sections, two small sections, boundaries
    alpha = {"A1": (0, 1, 5), "A2": (0, 2, 6), "A1d": (0, 1, 1 | 4), "Z": (0, 0, 5), "NT": (0, 3, 1), "S": (1, 0, 0),
             "SI": (1, 1, 0), "ST": (1, 0, 4), "SE": (1, 0, 1), "K": (2, 1, 5)}
    names = list(alpha)

    def sec(seq):
        return [len(seq)] + [x for s in seq for x in alpha[s]]

    singles = [[]]
    frontier = [[]]
    for _ in range(3):
        frontier = [s + [c] for s in frontier for c in names]
        singles += frontier
    for s in singles:
        add("norm", [1] + sec(s))
    small = ["A1", "A2", "S", "Z", "A1d"]
    two = [[]]
    fr = [[]]
    for _ in range(2):
        fr = [s + [c] for s in fr for c in small]
        two += fr
    for a in two:
        for b in two:
            add("norm", [2] + sec(a) + sec(b))
    add("norm", [0])
    add("norm", [3] + sec(["A1"]) + sec(["A2"]) + sec(["A1", "S", "S"]))
    big = lambda n, start: [n] + [x for i in range(n) for x in (0, start + i, 5)]
    add("norm", [1] + big(128, 1))
    add("norm", [1] + big(129, 1))
    add("norm", [2] + big(64, 1) + big(63, 100))
    add("norm", [2] + big(64, 1) + big(64, 100))
    for n in (16, 17):
        add("norm", [n] + [x for i in range(n) for x in (1, 0, i + 1, 5)])
    add("norm", [1, 2, 0, U64, 5, 0, 1, 5])
    # icon
    dims = [0, 1, 2, 3, 511, 512, 513, 65535, 4294967295]
    for w in dims:
        for hh in dims:
            lens = {0, 4, 1048576, 1048592}
            if w * hh * 4 <= 1048592:
                lens |= {w * hh * 4, w * hh * 4 + 1, max(0, w * hh * 4 - 1)}
            for ln in sorted(lens):
                if ln <= 1048592:
                    add("icon", [w, hh, ln])
    for mask in range(16):
        for entry in range(5):
            add("guard", [mask, entry])
    for serial in (0, 1, 2, U64 - 3, U64 - 2, U64 - 1):
        add("reuse", [serial])
    media_cases(add)  # appended last: every earlier case id and line stays unchanged
    return rows


def corpus_text(rows):
    return "".join(f"{i} {kind} {' '.join(str(x) for x in ints)}\n" for i, (kind, ints) in enumerate(rows))


def check_oracle_coverage(h, lines, rows):
    ids = [int(line.split(" ", 1)[0]) for line in lines]
    if ids != list(range(len(rows))) or len(set(ids)) != len(rows):
        raise Gate("oracle ids are not the distinct complete case list")
    seen = {}
    for line in lines:
        parts = line.split(" ")
        kind = parts[1]
        kv = dict(p.split("=", 1) for p in parts[2:] if "=" in p)
        seen.setdefault(kind, []).append(kv)
    need = {
        "sel": ("res", {"0", "3", "4"}), "att": ("res", {"0", "2", "3", "4"}), "upd": ("res", {"0", "1", "2", "4"}),
        "send": ("out", {str(i) for i in range(7)}), "norm": ("ok", {"0", "1"}), "icon": ("ok", {"0", "1"}),
        "guard": ("busy", {"0", "1"}), "take": ("res", {"0", "1", "6"}), "reuse": ("r2", {"0", "4"}), "fifo": ("ovf", {"0", "1"}),
        "media": ("ok", {"0", "1"}),
    }
    for kind, (key, want) in need.items():
        got = {kv[key] for kv in seen.get(kind, [])}
        if not want <= got:
            raise Gate(f"oracle coverage: {kind} {key} outcomes {sorted(got)} lack {sorted(want - got)}")
    takes = seen.get("take", [])
    for want in ({"res": "0", "ret": "1", "ovf": "0"}, {"res": "0", "ret": "0", "ovf": "0"},
                 {"res": "6", "ret": "0", "ovf": "1"}, {"res": "1", "ret": "0", "ovf": "1"}):
        if not any(all(kv[k] == v for k, v in want.items()) for kv in takes):
            raise Gate(f"oracle coverage: no take case with {want}")
    if {kv["count"] for kv in takes} != {"0", "5", "32"}:
        raise Gate("oracle coverage: take cases do not cross empty, partial and full queues")
    if len(takes) != 16 * 2 * 3 * 2:
        raise Gate("oracle coverage: take cases do not cover all 16 guard masks")
    if not any("-1" in kv["out"].split(",") for kv in seen["fifo"]):
        raise Gate("oracle coverage: no empty pop in the fifo cases")
    media = seen["media"]
    for grp in MEDIA_GROUPS:
        outcomes = {kv["ok"] for kv in media if kv["grp"] == str(grp)}
        if outcomes != {"0", "1"}:
            raise Gate(f"oracle coverage: media group {grp} lacks a positive or a negative case: {sorted(outcomes)}")
    for kv in media:
        want = "0" if kv["ok"] == "1" else "2"
        if kv["att"] != want or kv["upd"] != want:
            raise Gate(f"oracle coverage: media attach/update code {kv} disagrees with acceptance")
        failed = kv["ok"] == "0"
        if failed != (kv["rev"] == "1" and kv["cnt"] == "3" and kv["ovf"] == "1") or (failed and kv["n"] != "0"):
            raise Gate(f"oracle coverage: media failure did not preserve the slot, or success did not publish: {kv}")
    if not any(int(kv["n"]) > 0 and kv["ids"].count(",") + 1 == int(kv["n"]) for kv in media):
        raise Gate("oracle coverage: no accepted media case with ordered row identifiers")
    if sum(1 for kv in media if int(kv["n"]) > 0) < 20:
        raise Gate("oracle coverage: too few accepted media plans")
    h.coverage["oracle_media_groups"] = len(MEDIA_GROUPS)
    h.coverage["oracle_cases"] = len(rows)
    h.coverage["oracle_kinds"] = {k: len(v) for k, v in sorted(seen.items())}


# ---- odin helpers ----------------------------------------------------------------------------------

def odin_root(h):
    if h.odin_root is None:
        out, _ = h.run("odin-root", ["odin", "root"])
        h.odin_root = Path(os.path.realpath(out.strip()))
    return h.odin_root


def odin_build(pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", "build", str(pkg), "-vet", *MODES[mode], *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def odin_test(pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", "test", str(pkg), "-vet", *MODES[mode], *TEST_DEFINES, *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def odin_test_exe(pkg, mode, out, dep=None, extra=()):
    """Builds the test runner without executing it, so build time and native runtime are bounded
    separately."""
    cmd = ["odin", "build", str(pkg), "-build-mode:test", "-vet", *MODES[mode], *TEST_DEFINES, *extra,
           f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def fresh(path):
    path = Path(path)
    for stale in (path, Path(str(path) + ".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


def check_closure(h, depfile, kind, label, base=None):
    if not Path(depfile).is_file():
        raise Gate(f"{label}: no dependency export {depfile}")
    sources = json.loads(Path(depfile).read_text())["source_files"]
    base = Path(os.path.realpath(base or REPO))
    odin = odin_root(h)
    dirs = set()
    for src in sources:
        real = Path(os.path.realpath(src))
        if real.is_relative_to(base):
            rel = real.relative_to(base)
            if str(rel).startswith(".raven/"):
                raise Gate(f"{label}: evidence source {rel} in the closure")
            dirs.add(str(rel.parent))
        elif not real.is_relative_to(odin):
            raise Gate(f"{label}: unexpected external source {real}")
    if dirs != CLOSURES[kind]:
        raise Gate(f"{label}: local closure {sorted(dirs)} != {sorted(CLOSURES[kind])}")
    if kind in ("state", "replay", "oracle") and "status_item" in dirs:
        raise Gate(f"{label}: a headless build reaches the AppKit facade")
    h.notes.setdefault("closures", {})[label] = sorted(dirs)


def check_otool(h, binary, label, allow_appkit):
    out, _ = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    if any(re.search(r"Metal|MetalKit|QuartzCore", lib) for lib in libs):
        raise Gate(f"{label}: links a GPU framework: {libs}")
    if not allow_appkit and any(re.search(r"AppKit|Foundation", lib) for lib in libs):
        raise Gate(f"{label}: headless build links a UI framework: {libs}")
    if allow_appkit and not any("AppKit" in lib for lib in libs):
        raise Gate(f"{label}: the native build does not link AppKit: {libs}")


def check_test_log(text, expected, label):
    m = re.search(r"Finished (\d+) tests?", text)
    if not m or int(m.group(1)) != expected or expected == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp|leaked", text):
        raise Gate(f"{label}: memory or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed|\bFAILED\b", text):
        raise Gate(f"{label}: failing tests")


# ---- Lean and oracle -------------------------------------------------------------------------------

def gate_lean(h, rows):
    lean_dir = h.run_dir / "lean"
    corpus = lean_dir / "corpus.txt"
    corpus.write_text(corpus_text(rows))
    source, evalsrc = PKG / "Contract.lean", PKG / "Eval.lean"
    digests = {p: sha256(p) for p in (source, evalsrc)}
    print(f"proofs of status_item/Contract.lean: verify:formal", flush=True)
    count = gate_verdicts.theorem_count(source)
    if count < len(REQUIRED_THEOREMS):
        raise Gate("too few theorem declarations")
    h.coverage["lean_theorems"] = count
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", ["bin/raven", "lean", "olean", "status_item/Contract.lean"], env=env)
    if not (olean / "status_item" / "Contract.olean").is_file():
        raise Gate("the audited status_item/Contract.olean was not published")
    raw = lean_dir / "oracle.raw.txt"
    h.run("lean-eval", ["lean", "-DwarningAsError=true", "--run", "status_item/Eval.lean", corpus], env=env,
          stdout_to=raw)
    for path, digest in digests.items():
        if sha256(path) != digest:
            raise Gate(f"{path.name} changed during proof")
    lines = raw.read_text().split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if len(lines) != len(rows):
        raise Gate(f"Lean oracle printed {len(lines)} lines for {len(rows)} cases")
    check_oracle_coverage(h, lines, rows)
    return corpus, lines, env


def compare_lines(label, got, want):
    if len(got) != len(want):
        raise Gate(f"{label}: {len(got)} lines for {len(want)} Lean lines")
    bad = [i for i, (a, b) in enumerate(zip(got, want)) if a != b]
    if bad:
        i = bad[0]
        kind = want[i].split(" ")[1]
        raise Gate(f"{label}: {len(bad)} divergent cases; first id {i} kind {kind}: production {got[i][:240]!r} "
                   f"Lean {want[i][:240]!r}")


def gate_oracle(h, corpus, lean_lines):
    for mode in MODES:
        exe = fresh(h.run_dir / "bin" / f"oracle-{mode}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"oracle-build-{mode}", odin_build("status_item/oracle", mode, exe, dep), mode=mode)
        check_closure(h, dep, "oracle", f"oracle-{mode}")
        check_otool(h, exe, f"oracle-{mode}", allow_appkit=False)
        out, err = h.run(f"oracle-run-{mode}", [exe, corpus], mode=mode)
        if "memory error" in err or f"ORACLE cases={len(lean_lines)}" not in err:
            raise Gate(f"oracle-run-{mode}: missing case count or memory error")
        got = out.split("\n")
        if got and got[-1] == "":
            got.pop()
        compare_lines(f"oracle-{mode}", got, lean_lines)
        h.coverage[f"oracle_compared_{mode}"] = len(got)


# ---- builds, closures, visibility ----------------------------------------------------------------------

def gate_builds(h):
    wrap = h.scratch / "wrap"
    wrap.mkdir()
    real = shutil.which("odin")
    wrapper = wrap / "odin"
    wrapper.write_text(f'#!{sys.executable}\nimport os, sys\nos.execv({real!r}, [{real!r}] + sys.argv[1:] + ["-vet"])\n')
    wrapper.chmod(0o755)
    wenv = dict(h.env, PATH=f"{wrap}{os.pathsep}{h.env.get('PATH', '')}")
    forbid = []
    for d in FORBIDDEN_DIRS:
        if (REPO / d).is_dir():
            forbid += ["--forbid", d]
    plans = {
        "state": ("status_item/state", [], []),
        "facade": ("status_item", ["--require", "status_item/state"], []),
        "oracle": ("status_item/oracle", ["--require", "status_item/state"], []),
        "replay": ("status_item/replay", ["--require", "status_item/state", "--require", "vendor/raven/quint-odin"], []),
        "example": ("status_item/example", ["--require", "status_item", "--require", "status_item/state"], []),
    }
    for kind, (entry, req, _) in plans.items():
        out, _ = h.run(f"deps-{kind}", [sys.executable, "-B", DEPS, entry, *req, *forbid], env=wenv)
        printed = {line.strip() for line in out.splitlines() if line.strip()}
        if printed != CLOSURES[kind]:
            raise Gate(f"deps {kind}: printed {sorted(printed)} != {sorted(CLOSURES[kind])}")
        if kind in ("state", "oracle", "replay") and "status_item" in printed:
            raise Gate(f"deps {kind}: the facade is in a headless closure")
    for mode in MODES:
        for kind, entry in (("state", "status_item/state"), ("facade", "status_item")):
            obj = fresh(h.run_dir / "bin" / f"{kind}-{mode}.o")
            dep = Path(str(obj) + ".deps.json")
            h.run(f"package-{kind}-{mode}", odin_build(entry, mode, obj, dep, ["-build-mode:obj", "-no-entry-point"]),
                  mode=mode)
            check_closure(h, dep, kind, f"{kind}-{mode}")
    # reverse edges: nothing outside status_item reaches it
    for pkg in ("window", "metal"):
        if (REPO / pkg).is_dir():
            dep = fresh(h.run_dir / "bin" / f"reverse-{pkg}.o")
            dep = Path(str(dep) + ".deps.json")
            h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                    f"-out:{h.run_dir}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                    f"-export-dependencies-file:{dep}"])
            if any("/status_item/" in os.path.realpath(s) for s in json.loads(dep.read_text())["source_files"]):
                raise Gate(f"{pkg} reaches status_item (reverse edge)")
    # visibility: an external main with a collection pointing at the checkout
    neg = h.run_dir / "neg"
    ok = neg / "baseline"
    ok.mkdir()
    (ok / "main.odin").write_text('package main\n\nimport si "gekko:status_item"\n\nmain :: proc() {\n\th: si.Handle\n\t_ = h\n}\n')
    common = ["-vet", "-o:none", f"-collection:gekko={REPO}"]
    h.run("negative-baseline", ["odin", "build", ok, *common, f"-out:{ok}/bin"])
    for symbol in ("g_registry", "g_target_class", "test_perform_action"):
        d = neg / symbol
        d.mkdir()
        (d / "main.odin").write_text(
            f'package main\n\nimport si "gekko:status_item"\n\nmain :: proc() {{\n\t_ = &si.{symbol}\n}}\n')
        out, err = h.run(f"negative-{symbol}", ["odin", "build", d, *common, f"-out:{d}/bin"], expect_fail=True)
        diag = [ln for ln in (out + err).splitlines() if "Error" in ln or "error" in ln]
        if not any(symbol in ln for ln in diag):
            raise Gate(f"negative {symbol}: no diagnostic naming the package-private symbol")
        if not any(re.search(r"export|private|undeclared", ln) or
                   (symbol == "test_perform_action" and
                    f"'{symbol}' is not declared by 'si'" in ln) for ln in diag):
            raise Gate(f"negative {symbol}: the diagnostic is not a visibility rejection: {diag[:3]}")


# ---- odin tests --------------------------------------------------------------------------------------------

def build_tests(h, label, package, mode, inline):
    level = next((f[3:] for f in MODES[mode] if f.startswith("-o:")), "none")
    flags = ["-vet", *(f for f in MODES[mode] if not f.startswith("-o:"))]
    return h.build(label, package, test=True, mode=level,
                   defines=[*TEST_DEFINES, f"-define:ODIN_TEST_INLINE={inline}"], flags=flags)


def tests_mode(h, mode):
    n_state = h.coverage["state_tests"]
    state = build_tests(h, f"build-state-{mode}", "status_item/state", mode, "false")
    out, err = h.run(f"test-state-{mode}", [state.path], mode=mode)
    check_test_log(state.log.read_text() + out + err, n_state, f"test-state-{mode}")
    check_closure(h, state.deps, "state", f"test-state-{mode}")
    # The build (300 s ceiling) and the native execution (30 s watchdog) are separate steps.
    worker = build_tests(h, f"build-worker-{mode}", "status_item", mode, "false").path
    native = build_tests(h, f"build-native-{mode}", "status_item", mode, "true").path
    consumer = build_tests(h, f"build-consumer-{mode}", "status_item/consumer_test", mode, "true").path
    check_otool(h, consumer, f"consumer-{mode}", allow_appkit=True)
    with check_runner.exclusive("screen"):
        out, err = h.run(f"test-worker-{mode}", [worker, "-tests:status_item.worker_rejection"], mode=mode,
                         timeout=NATIVE_TIMEOUT)
        check_test_log(out + err, 1, f"test-worker-{mode}")
        for scenario in SCENARIOS:
            select = f"-tests:status_item.{scenario}"
            out, err = h.run(f"test-native-{scenario}-{mode}", [native, select], mode=mode, timeout=NATIVE_TIMEOUT)
            check_test_log(out + err, 1, f"test-native-{scenario}-{mode}")
            if scenario == "fresh_accessory":
                bundled_accessory(h, native, mode, select)
        out, err = h.run(f"test-consumer-{mode}", [consumer], mode=mode, timeout=NATIVE_TIMEOUT)
        check_test_log(out + err, 1, f"test-consumer-{mode}")
    h.coverage[f"native_scenarios_{mode}"] = len(SCENARIOS)


def gate_tests(h):
    check_runner.parallel([(f"tests-{m}", lambda m=m: tests_mode(h, m)) for m in MODES])


def bundled_accessory(h, exe, mode, select):
    """LSUIElement starts AppKit in accessory policy before the first pump."""
    import plistlib
    import shutil
    app = h.run_dir / f"Accessory {mode}.app"
    binary = app / "Contents/MacOS/Accessory"
    binary.parent.mkdir(parents=True)
    shutil.copyfile(exe, binary)  # the stored binary is read-only and codesign rewrites it
    binary.chmod(0o755)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": binary.name,
        "CFBundleIdentifier": "org.gekko.tests.accessory",
        "CFBundlePackageType": "APPL",
        "LSUIElement": True,
    }))
    h.run(f"sign-accessory-{mode}", ["codesign", "--force", "--sign", "-", app], mode=mode)
    name = f"test-bundled-accessory-{mode}"
    out, err = h.run(name, [binary, select], mode=mode, timeout=NATIVE_TIMEOUT)
    check_test_log(out + err, 1, name)


def gate_example(h):
    for mode in MODES:
        exe = fresh(h.run_dir / "bin" / f"example-{mode}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"example-build-{mode}", odin_build("status_item/example", mode, exe, dep), mode=mode)
        check_closure(h, dep, "example", f"example-{mode}")
        check_otool(h, exe, f"example-{mode}", allow_appkit=True)
        with check_runner.exclusive("screen"):
            out, err = h.run(f"example-smoke-{mode}", [exe, "--smoke"], mode=mode, timeout=NATIVE_TIMEOUT)
        m = re.search(r"^SMOKE ok=1 steps=(\d+) failures=0 updates=(\d+)$", out, re.M)
        if not m or int(m.group(1)) < 25 or int(m.group(2)) != 8 or "memory error" in err:
            raise Gate(f"example-smoke-{mode}: {out.strip()!r} {err.strip()[:200]!r}")
        mm = re.search(r"^MEDIA_SMOKE ok=1 steps=(\d+) failures=0$", out, re.M)
        if not mm or int(mm.group(1)) < 8:
            raise Gate(f"example-smoke-{mode}: the distinct media completion witness is missing: {out.strip()!r}")
        h.coverage[f"smoke_{mode}"] = m.group(0)
        h.coverage[f"media_smoke_{mode}"] = mm.group(0)


# ---- quint and replay ----------------------------------------------------------------------------------------

# Independently written expected (op, result) sequences of the directed scenarios.
def expected_sequences():
    cap = [("attach", 0)] * 16 + [("attach", 3), ("detach", 0), ("detach", 0), ("attach", 0), ("attach", 0)]
    rollback = [("attach", 0), ("send", 16), ("update", 2), ("prepfail", 8), ("dbegin", 0), ("dend", 0),
                ("poll", 5), ("detach", 1), ("detach", 0), ("send", 11), ("update", 1)]
    routes = [("attach", 0), ("attach", 0), ("send", 14), ("send", 12), ("send", 12), ("send", 12),
              ("capture", 0), ("update", 0), ("send", 11), ("capture", 0), ("detach", 0), ("send", 11),
              ("attach", 0), ("send", 11), ("send", 16)]
    fifo = ([("attach", 0)] + [("send", 16)] * 32 + [("send", 15), ("send", 14), ("take", 0), ("take", 0),
                                                    ("poll", 0), ("send", 16)] + [("poll", 0)] * 32 +
            [("poll", 5), ("send", 16), ("poll", 0)])
    callback = [("attach", 0), ("send", 16), ("dbegin", 0), ("dbegin", 6), ("pump", 6), ("poll", 5), ("update", 0),
                ("send", 16), ("hold", 0), ("update", 6), ("send", 10), ("release", 0), ("hold", 0), ("attach", 6),
                ("dbegin", 6), ("release", 0), ("detach", 0), ("attach", 0), ("dend", 0), ("dbegin", 5),
                ("send", 16), ("dbegin", 0), ("dend", 0)]
    reset = ([("attach", 0)] + [("send", 16)] * 32 + [("send", 15), ("update", 2), ("prepfail", 8), ("update", 0),
                                                     ("poll", 5), ("take", 0)])
    # media: 9 initial operations, 33 sends (captured token, 31 current, one overflow), three
    # failed replacements (bad pair, over budget, aborted valid) with a full queue, 8 final operations.
    failures = [("update", 2), ("update", 2), ("prepfail", 8)]
    media = ([("attach", 0), ("capture", 0), ("send", 16), ("send", 14)] + failures + [("poll", 0), ("poll", 5)] +
             [("send", 16)] * 32 + [("send", 15)] + failures +
             [("update", 0), ("send", 11), ("poll", 5), ("take", 0), ("send", 16), ("poll", 0), ("update", 0),
              ("detach", 0)])
    assert len(media) == 53
    popover = [
        ("attach", 0), ("press", 11), ("click", 20), ("press", 16), ("capture", 0), ("update", 0),
        ("press", 11), ("press", 14), ("press", 12), ("hold", 0), ("click", 10), ("dismiss", 6),
        ("release", 0), ("update", 2), ("press", 16), ("dismiss", 5), ("click", 20), ("dismiss", 0),
        ("click", 20), ("click", 21), ("update", 0), ("click", 20), ("click", 16), ("click", 20),
        ("update", 0), ("click", 22), ("click", 16), ("update", 0), ("click", 20), ("click", 14),
        ("click", 20), ("detach", 0), ("click", 11), ("attach", 0), ("press", 11), ("detach", 0),
    ]
    return {"capacity": cap, "rollback": rollback, "routes": routes, "fifo": fifo, "callback": callback,
            "reset": reset, "media": media, "popover": popover}


def load_trace(path):
    data = json.loads(Path(path).read_text(), object_pairs_hook=no_duplicate_keys)
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    return states


def quint_run(h, name, extra, outdir, seed):
    outdir.mkdir(parents=True, exist_ok=True)
    argv = ["quint", "run", "status_item/lifecycle.qnt", "--backend", "rust", "--invariant", "safe",
            "--init", "init", *extra, "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"]
    return h.run(name, argv, seed=seed)


def gate_quint(h):
    expected = expected_sequences()
    qdir = h.run_dir / "quint"
    traces = {"directed": [], "random": []}
    for name, budget, seed in DIRECTED:
        d = qdir / "directed" / name
        quint_run(h, f"quint-directed-{name}",
                  ["--step", name, "--max-samples", "1", "--n-traces", "1", "--max-steps", str(budget),
                   "--observation", f"{name}Done"], d, seed)
        files = sorted(d.glob("*.itf.json"))
        if len(files) != 1:
            raise Gate(f"directed {name}: expected exactly one trace, got {len(files)}")
        states = load_trace(files[0])
        want = expected[name]
        got = [(s["op"], itf_int(s["res"])) for s in states[1:]]
        if got != want:
            at = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
            raise Gate(f"directed {name}: operation/result sequence diverges from the independent expectation at "
                       f"step {at + 1}: got {got[at:at + 2]} want {want[at:at + 2]}")
        if itf_int(states[-1]["pc"]) != len(want):
            raise Gate(f"directed {name}: terminal pc {itf_int(states[-1]['pc'])} != {len(want)}")
        traces["directed"].append((name, str(files[0]), len(states)))
    for seed in RANDOM_SEEDS:
        d = qdir / "random" / str(seed)
        quint_run(h, f"quint-random-{seed}",
                  ["--step", "step", "--max-samples", str(RANDOM_SAMPLES), "--n-traces", str(RANDOM_TRACES),
                   "--max-steps", str(RANDOM_STEPS)], d, seed)
        files = sorted(d.glob("*.itf.json"))
        if len(files) < RANDOM_TRACES:
            raise Gate(f"random seed {seed}: {len(files)} traces, {RANDOM_TRACES} required")
        for f in files:
            states = load_trace(f)
            if len(states) != RANDOM_STEPS + 1:
                raise Gate(f"random trace {f}: {len(states)} states, init plus {RANDOM_STEPS} transitions required")
            traces["random"].append((str(seed), str(f), len(states)))
    if len(traces["random"]) < 100:
        raise Gate("fewer than 100 random traces")
    h.notes["random_seeds"] = RANDOM_SEEDS
    h.coverage["directed_traces"] = len(traces["directed"])
    h.coverage["random_traces"] = len(traces["random"])
    return traces


def parse_pairs(text):
    m = re.search(r"^PAIRS (.*)$", text, re.M)
    if not m:
        raise Gate("replay printed no PAIRS line")
    pairs = {}
    for item in m.group(1).split(";"):
        if item:
            k, v = item.rsplit("=", 1)
            pairs[k] = int(v)
    return pairs


def gate_replay(h, traces):
    required_pairs = {"attach:0", "attach:3", "attach:6", "update:0", "update:1", "update:2", "update:6",
                      "prepfail:8", "detach:0", "detach:1", "poll:0", "poll:5", "take:0", "dbegin:0", "dbegin:6",
                      "pump:6", "hold:0", "release:0", "capture:0", "send:10", "send:11", "send:12", "send:14",
                      "send:15", "send:16",
                      "click:10", "click:11", "click:14", "click:16", "click:20", "click:21", "click:22",
                      "press:11", "press:12", "press:14", "press:16", "dismiss:0", "dismiss:5", "dismiss:6"}
    for mode in MODES:
        exe = fresh(h.run_dir / "bin" / f"replay-{mode}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"replay-build-{mode}", odin_build("status_item/replay", mode, exe, dep), mode=mode)
        check_closure(h, dep, "replay", f"replay-{mode}")
        check_otool(h, exe, f"replay-{mode}", allow_appkit=False)
        directed = [p for _, p, _ in traces["directed"]]
        out, err = h.run(f"replay-directed-{mode}", [exe, *directed], mode=mode)
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+) updates=(\d+) ops=(\d+) pairs=(\d+)$", out, re.M)
        want_steps = sum(n - 1 for _, _, n in traces["directed"])
        if not m or int(m.group(1)) != len(directed) or int(m.group(2)) != want_steps or "memory error" in err:
            raise Gate(f"replay-directed-{mode}: {m.group(0) if m else None}, wanted {want_steps} steps")
        expected = expected_sequences()
        logs = re.findall(r"^TRACE (.+?) steps=(\d+) log=(.*)$", out, re.M)
        if len(logs) != len(directed):
            raise Gate(f"replay-directed-{mode}: missing per-trace logs")
        by_path = {p: name for name, p, _ in traces["directed"]}
        for path, steps, log in logs:
            ops = [tuple(x.split(":")[:2]) for x in log.split(",") if x]
            got = [(o, int(r)) for o, r in ops]
            if got != expected[by_path[path]]:
                raise Gate(f"replay-directed-{mode}: executed sequence of {by_path[path]} differs from the model's")
        pairs = parse_pairs(out)
        missing = required_pairs - set(pairs)
        if missing:
            raise Gate(f"replay-directed-{mode}: outcome pairs never executed: {sorted(missing)}")
        h.coverage[f"replay_directed_{mode}"] = m.group(0)
        rand = [p for _, p, _ in traces["random"]]
        out, err = h.run(f"replay-random-{mode}", [exe, *rand], mode=mode, seed=RANDOM_SEEDS[0])
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+) updates=(\d+) ops=(\d+) pairs=(\d+)$", out, re.M)
        if not m or int(m.group(1)) != len(rand) or int(m.group(2)) != len(rand) * RANDOM_STEPS or "memory error" in err:
            raise Gate(f"replay-random-{mode}: {m.group(0) if m else None}")
        if int(m.group(4)) < 8 or int(m.group(5)) < 12:
            raise Gate(f"replay-random-{mode}: random traces are trivial: {m.group(0)}")
        km = re.search(r"^KINDS (.*)$", out, re.M)
        if not km:
            raise Gate(f"replay-random-{mode}: no KINDS line")
        kinds = {k: int(v) for k, v in (item.split("=") for item in km.group(1).split(";") if item)}
        for opname in ("attach", "update", "prepfail"):
            for kind in range(7, 15):
                if kinds.get(f"{opname}:{kind}", 0) < 1:
                    raise Gate(f"replay-random-{mode}: random {opname} never used spec kind {kind}")
        h.coverage[f"replay_random_kinds_{mode}"] = kinds
        h.coverage[f"replay_random_{mode}"] = m.group(0)
    h.replay_exe = h.run_dir / "bin" / "replay-debug"
    replay_negatives(h, h.replay_exe, traces)


def replay_negatives(h, exe, traces):
    ndir = h.run_dir / "quint" / "negative"
    ndir.mkdir(exist_ok=True)
    name, base, _ = next(t for t in traces["directed"] if t[0] == "routes")
    text = Path(base).read_text()
    h.run("replay-negative-baseline", [exe, base])

    def variant(vname, mutate, needle, raw=None):
        d = json.loads(text)
        if raw is None:
            mutate(d)
        path = ndir / f"{vname}.itf.json"
        path.write_text(raw if raw is not None else json.dumps(d))
        out, err = h.run(f"replay-negative-{vname}", [exe, path], expect_fail=True)
        if h.last()["exit"] != 1:
            raise Gate(f"replay-negative-{vname}: expected a replay failure (exit 1), not a crash or usage error")
        if needle not in out + err:
            raise Gate(f"replay-negative-{vname}: expected diagnostic {needle!r}")

    variant("unknown-op", lambda d: d["states"][2].__setitem__("op", "bogus"), "step 2")
    # With vars present Raven checks row shape before dispatch. Without the
    # optional schema, the status-item comparator must reject the same edits.
    def edit_column(d, *, add, declared):
        if not declared:
            del d["vars"]
        row = d["states"][2]
        if add:
            row["extra"] = 1
        else:
            del row["res"]

    variant("schema-missing", lambda d: edit_column(d, add=False, declared=True), "invalid trace")
    variant("schema-extra", lambda d: edit_column(d, add=True, declared=True), "invalid trace")
    variant("missing-column", lambda d: edit_column(d, add=False, declared=False), "Missing_Field: res")
    variant("extra-column", lambda d: edit_column(d, add=True, declared=False), "Unexpected_Field: extra")
    variant("wrong-res", lambda d: d["states"][3].__setitem__("res", 99), "field res: expected 99")
    variant("wrong-live", lambda d: d["states"][1].__setitem__("live", [0] * 16), "field live")
    variant("bad-arg", lambda d: d["states"][3].__setitem__("a", 99), "bad argument a")
    variant("no-init", lambda d: d["states"].pop(0), "invalid row selector 0")
    variant("empty", lambda d: d.__setitem__("states", []), "missing states")
    variant("truncated", None, "", raw=text[: len(text) // 2])


# ---- baseline and controls -----------------------------------------------------------------------------------------

def stage_copy(h, case, subdirs):
    root = h.run_dir / "controls" / case
    (root / "status_item").mkdir(parents=True)
    for sub in subdirs:
        shutil.copytree(PKG / sub, root / "status_item" / sub, ignore=shutil.ignore_patterns("__pycache__"))
    return root


def replace_once(path, old, new):
    text = Path(path).read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path} occurs {text.count(old)} times, required exactly once")
    Path(path).write_text(text.replace(old, new))


STALE_ANCHOR = "!s.live || s.lifetime != t.lifetime || s.revision != t.revision"
LEAN_ANCHOR = "theorem publish_serial_gt (s : Slot) : s.serial < (publish s).serial := by\n  show s.serial < s.serial + 1"
ORACLE_ANCHOR = "if route.kind != .Action || route.id == 0 {"
TOOLTIP_ANCHOR = "MAX_TOOLTIP :: 16384 //"
ABORT_QUEUE_ANCHOR = "\tc^ = Candidate{valid = true, update = true, slot = h.slot, lifetime = s.lifetime, revision = s.serial + 1, plan = c.plan}"
SECOND_REP_ANCHOR = "img := make_pair_image(f.images, g.space)"


def control_lean(h):
    root = h.run_dir / "controls" / "lean"
    (root / "status_item").mkdir(parents=True)
    target = root / "status_item" / "Contract.lean"
    shutil.copyfile(PKG / "Contract.lean", target)
    replace_once(target, LEAN_ANCHOR,
                 "theorem publish_serial_gt (s : Slot) : (publish s).serial < s.serial := by\n  show s.serial + 1 < s.serial")
    lines = target.read_text().splitlines()
    line_no = next(i for i, ln in enumerate(lines, 1) if ln.startswith("theorem publish_serial_gt"))
    olean = root / "olean"
    olean.mkdir()
    out, err = h.run("control-lean-false-conclusion",
                     ["bin/raven", "lean", "prove", target], expect_fail=True,
                     env=dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=str(root)))
    text = out + err
    hits = [int(m.group(1)) for m in re.finditer(r"Contract\.lean:(\d+):\d+", text)]
    if not any(line_no <= n <= line_no + 3 for n in hits):
        raise Gate(f"control lean: no diagnostic at the mutated theorem publish_serial_gt (line {line_no}): "
                   f"{sorted(set(hits))}")
    h.coverage["controls"].append("lean-false-theorem")


def control_oracle(h, corpus, lean_lines):
    root = stage_copy(h, "oracle", ["state", "oracle"])
    state = root / "status_item" / "state" / "state.odin"
    exe = fresh(root / "oracle-mutant")
    dep = Path(str(exe) + ".deps.json")
    pristine = root / "oracle-pristine"
    h.run("control-oracle-build-baseline", odin_build(root / "status_item" / "oracle", "debug", pristine, dep))
    srcs = json.loads(dep.read_text())["source_files"]
    if not all(Path(os.path.realpath(s)).is_relative_to(Path(os.path.realpath(root))) for s in srcs
               if "/status_item/" in os.path.realpath(s)):
        raise Gate("control oracle: the compiler did not select the staged copy")
    out, _ = h.run("control-oracle-run-baseline", [pristine, corpus])
    base_lines = out.split("\n")
    if base_lines and base_lines[-1] == "":
        base_lines.pop()
    compare_lines("control-oracle-baseline", base_lines, lean_lines)
    replace_once(state, ORACLE_ANCHOR, "if route.kind != .Action {")
    h.run("control-oracle-build-mutant", odin_build(root / "status_item" / "oracle", "debug", exe, dep))
    out, _ = h.run("control-oracle-run-mutant", [exe, corpus])
    got = out.split("\n")
    if got and got[-1] == "":
        got.pop()
    try:
        compare_lines("control-oracle-mutant", got, lean_lines)
    except Gate as e:
        if "kind send" not in str(e):
            raise Gate(f"control oracle: divergence not identified as a send case: {e}")
    else:
        raise Gate("control oracle: the flipped decision still matches Lean")
    h.coverage["controls"].append("oracle-decision-flip")


def control_itf(h, traces):
    _, base, _ = next(t for t in traces["directed"] if t[0] == "routes")
    data = json.loads(Path(base).read_text())
    idx = next(i for i, s in enumerate(data["states"]) if i > 0 and s["op"] == "send" and itf_int(s["res"]) == 16)
    wrong = 7
    data["states"][idx]["res"] = wrong
    cdir = h.run_dir / "controls" / "itf"
    cdir.mkdir(parents=True)
    path = cdir / "mutated.itf.json"
    path.write_text(json.dumps(data))
    out, err = h.run("control-itf-post-state", [h.replay_exe, path], expect_fail=True)
    if h.last()["exit"] != 1 or f"field res: expected {wrong} actual 16" not in out + err or f"step {idx}" not in out + err:
        raise Gate(f"control itf: the replay did not name field res at step {idx}")
    h.coverage.setdefault("input_tests", []).append("itf-post-state")


def control_stale(h, traces):
    root = h.run_dir / "controls" / "stale"
    (root / "status_item").mkdir(parents=True)
    for sub in ("state", "replay"):
        shutil.copytree(PKG / sub, root / "status_item" / sub, ignore=shutil.ignore_patterns("__pycache__"))
    (root / "vendor" / "raven").mkdir(parents=True)
    (root / "vendor" / "raven" / "quint-odin").symlink_to(REPO / "vendor" / "raven" / "quint-odin")
    guard = root / "status_item" / "state" / "state.odin"
    routes = next(t for t in traces["directed"] if t[0] == "routes")[1]

    def build(label):
        exe = fresh(root / f"replay-{label}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"control-stale-build-{label}", odin_build(root / "status_item" / "replay", "debug", exe, dep))
        real_root = Path(os.path.realpath(root))
        files = {Path(os.path.realpath(s)) for s in json.loads(dep.read_text())["source_files"]}
        if real_root / "status_item" / "state" / "state.odin" not in files or \
                real_root / "status_item" / "replay" / "main.odin" not in files:
            raise Gate("control stale: the staged guard file and replay sources were not selected")
        for rel in ("state/state.odin", "replay/main.odin"):
            if (REPO / "status_item" / rel).resolve() in files:
                raise Gate(f"control stale: the checkout {rel} leaked into the staged build")
        return exe, files

    pristine, _ = build("pristine")
    digest_before = sha256(guard)
    out, _ = h.run("control-stale-replay-baseline", [pristine, routes])
    if "REPLAY traces=1" not in out:
        raise Gate("control stale: the pristine staged replay did not pass the routes trace")
    replace_once(guard, STALE_ANCHOR,
                 "!s.live || s.lifetime != t.lifetime")
    if sha256(guard) == digest_before:
        raise Gate("control stale: the staged guard file did not change")
    mutant, _ = build("mutant")
    out, err = h.run("control-stale-replay-mutant", [mutant, routes], expect_fail=True)
    if h.last()["exit"] != 1 or "field res: expected 11 actual 16" not in out + err or "step 9" not in out + err:
        raise Gate("control stale: the replay did not catch the stale same-lifetime revision row (step 9)")
    h.coverage["controls"].append("stale-token-guard")


def stage_tree(h, case, dirs=(), files=()):
    """A private copy of selected parts of the package. Returns the root and the source digests."""
    root = h.run_dir / "controls" / case
    (root / "status_item").mkdir(parents=True)
    for sub in dirs:
        shutil.copytree(PKG / sub, root / "status_item" / sub, ignore=shutil.ignore_patterns("__pycache__"))
    for name in files:
        shutil.copyfile(PKG / name, root / "status_item" / name)
    digests = {}
    for path in sorted((root / "status_item").rglob("*")):
        if path.is_file():
            rel = path.relative_to(root / "status_item")
            if sha256(path) != sha256(PKG / rel):
                raise Gate(f"control {case}: the staged copy of {rel} differs from the source")
            digests[str(rel)] = sha256(path)
    return root, digests


def mutate_once(root, digests, rel, old, new, case):
    """Exactly one replacement in one staged file; every other staged file keeps its digest."""
    target = root / "status_item" / rel
    replace_once(target, old, new)
    if sha256(target) == digests[rel] or sha256(target) == sha256(PKG / rel):
        raise Gate(f"control {case}: the staged {rel} did not change")
    for other, digest in digests.items():
        if other != rel and sha256(root / "status_item" / other) != digest:
            raise Gate(f"control {case}: {other} changed besides the mutated {rel}")
    if sha256(PKG / rel) != digests[rel]:
        raise Gate(f"control {case}: the original {rel} changed")


def assert_staged(dep, root, case):
    """The compiler read the staged copies by canonical path and no original equivalent."""
    real_root = Path(os.path.realpath(root))
    original = Path(os.path.realpath(PKG))
    files = {Path(os.path.realpath(s)) for s in json.loads(Path(dep).read_text())["source_files"]}
    local = [f for f in files if "/status_item/" in str(f)]
    if not local or not all(f.is_relative_to(real_root) for f in local):
        raise Gate(f"control {case}: the compiler did not select only the staged copy")
    if any(f.is_relative_to(original) for f in files):
        raise Gate(f"control {case}: an original source leaked into the staged build")


def run_lines(h, name, exe, corpus):
    out, err = h.run(name, [exe, corpus])
    lines = out.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def control_oracle_media(h, corpus, lean_lines, case, old, new, want_grp):
    """A single-change production mutant must diverge from Lean on the intended media group, after
    the staged pristine build agreed with Lean on identical inputs."""
    root, digests = stage_tree(h, case, ["state", "oracle"])
    dep = Path(str(root / "pristine") + ".deps.json")
    pristine = fresh(root / "pristine")
    h.run(f"control-{case}-build-baseline", odin_build(root / "status_item" / "oracle", "debug", pristine, dep))
    assert_staged(dep, root, case)
    compare_lines(f"control-{case}-baseline", run_lines(h, f"control-{case}-run-baseline", pristine, corpus), lean_lines)
    mutate_once(root, digests, "state/state.odin", old, new, case)
    mutant = fresh(root / "mutant")
    dep = Path(str(mutant) + ".deps.json")
    h.run(f"control-{case}-build-mutant", odin_build(root / "status_item" / "oracle", "debug", mutant, dep))
    assert_staged(dep, root, case)
    got = run_lines(h, f"control-{case}-run-mutant", mutant, corpus)
    try:
        compare_lines(f"control-{case}-mutant", got, lean_lines)
    except Gate as e:
        if "kind media" not in str(e) or f"grp={want_grp} " not in str(e):
            raise Gate(f"control {case}: the divergence is not a media group {want_grp} case: {e}")
    else:
        raise Gate(f"control {case}: the mutant still matches Lean")
    h.coverage["controls"].append(case)


def control_tooltip(h):
    case = "media-tooltip-limit"
    root, digests = stage_tree(h, case, ["state"])
    dep = Path(str(root / "pristine") + ".deps.json")
    pristine = fresh(root / "pristine")
    out, err = h.run(f"control-{case}-baseline",
                     odin_test(root / "status_item" / "state", "debug", pristine, dep,
                               ["-define:ODIN_TEST_INLINE=false"]))
    check_test_log(out + err, h.coverage["state_tests"], f"control-{case}-baseline")
    assert_staged(dep, root, case)
    mutate_once(root, digests, "state/state.odin", TOOLTIP_ANCHOR, "MAX_TOOLTIP :: 16385 //", case)
    mutant = fresh(root / "mutant")
    dep = Path(str(mutant) + ".deps.json")
    out, err = h.run(f"control-{case}-mutant",
                     odin_test(root / "status_item" / "state", "debug", mutant, dep,
                               ["-define:ODIN_TEST_INLINE=false"]), expect_fail=True)
    text = out + err
    if h.last()["exit"] != 1 or "Finished" not in text or "tooltip of 16385 bytes" not in text:
        raise Gate(f"control {case}: no normal test failure naming the 16385-byte tooltip")
    if re.search(r"(?i)memory leak|bad free|segmentation|signal", text):
        raise Gate(f"control {case}: unrelated failure in the mutant run")
    assert_staged(dep, root, case)
    h.coverage["controls"].append(case)


def control_abort_queue(h, traces):
    case = "media-abort-loses-queue"
    root, digests = stage_tree(h, case, ["state", "replay"])
    (root / "vendor" / "raven").mkdir(parents=True)
    (root / "vendor" / "raven" / "quint-odin").symlink_to(REPO / "vendor" / "raven" / "quint-odin")
    media = next(t for t in traces["directed"] if t[0] == "media")[1]

    def build(label):
        exe = fresh(root / f"replay-{label}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"control-{case}-build-{label}", odin_build(root / "status_item" / "replay", "debug", exe, dep))
        assert_staged(dep, root, case)
        return exe

    pristine = build("pristine")
    out, _ = h.run(f"control-{case}-baseline", [pristine, media])
    if "REPLAY traces=1" not in out:
        raise Gate(f"control {case}: the pristine staged replay did not pass the media trace")
    # A successful prepare discards the pending events before the commit decision.
    mutate_once(root, digests, "state/state.odin",
                ABORT_QUEUE_ANCHOR,
                "\tslot_clear_events(s)\n\tc^ = Candidate{valid = true, update = true, slot = h.slot, lifetime = s.lifetime, revision = s.serial + 1, plan = c.plan}",
                case)
    mutant = build("mutant")
    out, err = h.run(f"control-{case}-mutant", [mutant, media], expect_fail=True)
    text = out + err
    if h.last()["exit"] != 1 or "step 7" not in text or "field q" not in text:
        raise Gate(f"control {case}: the replay did not catch the lost queue at the aborted replacement (step 7)")
    h.coverage["controls"].append(case)


def control_second_rep(h):
    case = "media-second-rep"
    root, digests = stage_tree(h, case, ["state"], ["native.odin", "native_test.odin", "popover.odin", "status_item.odin"])
    defines = ["-define:ODIN_TEST_INLINE=true"]
    select = "-tests:status_item.media_content"

    def build(label):
        exe = fresh(root / f"native-{label}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"control-{case}-build-{label}", odin_test_exe(root / "status_item", "debug", exe, dep, defines))
        assert_staged(dep, root, case)
        return exe

    pristine = build("pristine")
    with check_runner.exclusive("screen"):
        out, err = h.run(f"control-{case}-baseline", [pristine, select], timeout=NATIVE_TIMEOUT)
    check_test_log(out + err, 1, f"control-{case}-baseline")
    mutate_once(root, digests, "native.odin", SECOND_REP_ANCHOR, "img := make_image(f.images.one, g.space)", case)
    mutant = build("mutant")
    with check_runner.exclusive("screen"):
        out, err = h.run(f"control-{case}-mutant", [mutant, select], expect_fail=True, timeout=NATIVE_TIMEOUT)
    text = out + err
    if "Finished 1 test" not in text:
        raise Gate(f"control {case}: the selected test did not run")
    if h.last()["exit"] != 1 or not re.search(r"\[\d+\]: 1 representations, want 2", text):
        raise Gate(f"control {case}: the native row two-representation assertion did not fail")
    if "[-1]: 1 representations" in text:
        raise Gate(f"control {case}: the button strip lost a representation; the mutation is not row-only")
    if re.search(r"(?i)memory leak|bad free|segmentation", text):
        raise Gate(f"control {case}: unrelated failure in the mutant run")
    h.coverage["controls"].append(case)


MEDIA_MUTANTS = (
    ("media-pair-geometry",
          "if u64(p.two.width) != 2 * u64(p.one.width) || u64(p.two.height) != 2 * u64(p.one.height) {",
          "if u64(p.two.width) != 2 * u64(p.one.width) {", 3),
    ("media-late-row-debit", "if !cost_ok || !debit(remaining, cost) {",
          "if !cost_ok || !debit(remaining, cost * 0) {", 15),
)


POPOVER_MUTANTS = (
    ("popover-keep-open", "state/popover.odin", "s.open = s.routes[row].keep_open", "s.open = false", 4),
    ("popover-open-update", "state/state.odin", "s.open = c.update && s.open && s.popover", "s.open = false", 6),
)


def control_popover(h, traces, case, rel, old, new, step):
    root, digests = stage_tree(h, case, ["state", "replay"])
    (root / "vendor" / "raven").mkdir(parents=True)
    (root / "vendor" / "raven" / "quint-odin").symlink_to(REPO / "vendor" / "raven" / "quint-odin")
    trace = next(t for t in traces["directed"] if t[0] == "popover")[1]

    def build(label):
        exe = fresh(root / f"replay-{label}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"control-{case}-build-{label}", odin_build(root / "status_item" / "replay", "debug", exe, dep))
        assert_staged(dep, root, case)
        return exe

    pristine = build("pristine")
    out, _ = h.run(f"control-{case}-baseline", [pristine, trace])
    if "REPLAY traces=1" not in out:
        raise Gate(f"control {case}: staged pristine replay did not pass")
    mutate_once(root, digests, rel, old, new, case)
    mutant = build("mutant")
    out, err = h.run(f"control-{case}-mutant", [mutant, trace], expect_fail=True)
    if h.last()["exit"] != 1 or f"step {step}" not in out + err or "field opn" not in out + err:
        raise Gate(f"control {case}: replay did not detect the open state at step {step}")
    h.coverage["controls"].append(case)


def gate_controls(h, corpus, lean_lines, traces):
    def media(case, old, new, group):
        return case, lambda: control_oracle_media(h, corpus, lean_lines, case, old, new, group)

    def popover(case, *args):
        return case, lambda: control_popover(h, traces, case, *args)

    jobs = [
        ("lean-false-theorem", lambda: control_lean(h)),
        ("oracle-decision-flip", lambda: control_oracle(h, corpus, lean_lines)),
        ("stale-token-guard", lambda: control_stale(h, traces)),
        # Media single-change controls, each after its staged pristine success on identical inputs.
        *[media(*case) for case in MEDIA_MUTANTS],
        ("media-tooltip-limit", lambda: control_tooltip(h)),
        ("media-abort-loses-queue", lambda: control_abort_queue(h, traces)),
        ("media-second-rep", lambda: control_second_rep(h)),
        *[popover(*case) for case in POPOVER_MUTANTS],
    ]
    h.coverage["controls"] = []
    check_runner.parallel(jobs)
    order = [name for name, _ in jobs]
    ran = h.coverage["controls"]
    h.coverage["controls"] = sorted(ran, key=lambda name: order.index(name) if name in order else len(order))
    if len(ran) != len(jobs):
        raise Gate(f"expected {len(jobs)} source controls, ran {h.coverage['controls']}")


def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        pinned = {str(p.relative_to(REPO)): sha256(p) for p in PKG.rglob("*")
                  if p.is_file() and p.suffix in (".odin", ".lean", ".qnt", ".py", ".md")}
        h.notes["source_inventory_before"] = dict(pinned)
        gate_tools(h)
        check_hygiene(h)
        rows = corpus_rows()
        odin_root(h)

        def lean_and_oracle():
            corpus, lean_lines, _ = gate_lean(h, rows)
            gate_oracle(h, corpus, lean_lines)
            return corpus, lean_lines

        (corpus, lean_lines), traces, _ = check_runner.parallel(
            [("lean", lean_and_oracle), ("quint", lambda: gate_quint(h)), ("builds", lambda: gate_builds(h))])
        check_runner.parallel([("tests", lambda: gate_tests(h)), ("example", lambda: gate_example(h)),
                               ("replay", lambda: gate_replay(h, traces))])
        control_itf(h, traces)
        anchors = [
            fault_controls.Anchor("stale-token-guard", "status_item/state/state.odin", STALE_ANCHOR),
            fault_controls.Anchor("lean-false-theorem", "status_item/Contract.lean", LEAN_ANCHOR),
            fault_controls.Anchor("oracle-decision-flip", "status_item/state/state.odin", ORACLE_ANCHOR),
            fault_controls.Anchor("media-tooltip-limit", "status_item/state/state.odin", TOOLTIP_ANCHOR),
            fault_controls.Anchor("media-abort-loses-queue", "status_item/state/state.odin", ABORT_QUEUE_ANCHOR),
            fault_controls.Anchor("media-second-rep", "status_item/native.odin", SECOND_REP_ANCHOR),
            *[fault_controls.Anchor(name, "status_item/state/state.odin", old)
              for name, old, _, _ in MEDIA_MUTANTS],
            *[fault_controls.Anchor(name, "status_item/" + rel, old)
              for name, rel, old, _, _ in POPOVER_MUTANTS],
        ]
        fault_controls.gate("test:status-item", h.coverage["state_tests"], anchors,
                            lambda: gate_controls(h, corpus, lean_lines, traces), root=REPO)
        for rel, digest in pinned.items():
            p = REPO / rel
            if not p.is_file() or sha256(p) != digest:
                raise Gate(f"{rel} changed while the gate ran (controls must stay in private copies)")
        h.coverage["pinned_sources"] = len(pinned)
        h.notes["source_inventory_after"] = {rel: sha256(REPO / rel) for rel in pinned}
        if h.notes["source_inventory_after"] != h.notes["source_inventory_before"]:
            raise Gate("the source inventory differs before and after the run")
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on anything unexpected
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            ok, error = h.finish(ok, error)
            if error:
                print(f"FAIL: {error}", file=sys.stderr)
            print(f"evidence: {h.run_dir}")
            print(f"summary: {raven_output.home() / 'status-item-check.log'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
