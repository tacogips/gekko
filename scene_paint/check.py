#!/usr/bin/env python3
"""Fail-closed verification gate for the Gekko scene_paint package.

Run from the repository root:

    mise exec -- python -B scene_paint/check.py

The coordinator supplies .raven/raven (mise run build:raven). This script never recurses into
`mise run test`, never writes to git and never edits a source file: every mutation is applied to a
private copy under the evidence directory.

Gates, in order (a missing check is a failure, never a skip):
  tools and source hygiene -> Lean proof (warning and axiom audit) + published olean + executable
  oracle rows -> Quint typecheck, standalone directed (`quint test`) and random (`quint run`)
  Rust-backend ITF traces -> production object builds, consumer, probes, dependency closure ->
  per mode (debug `-debug -o:none`, speed `-o:speed`) with -vet, Metal validation, memory tracking
  with bad memory fatal and one test thread: unit tests with the oracle and real pixel evidence,
  replay of every trace (+ strict negative fixtures), smoke window, benchmark -> a clean unmodified
  baseline, then targeted negative controls on private copies, each of which must fail with its
  intended diagnostic.

Evidence (complete logs, binaries, oracle rows, ITF traces, pixel evidence, mutation copies and
manifest.json) stays in a unique `.raven/scene-paint-check.<id>/` directory. `.raven/scene-paint-check.log`
(`.raven/scene-paint-smoke.log` for `--smoke`)
is written first (running), indexes every command log and is finalized with the same run identity,
the final exit status and a completion marker only after every launched process exited. A missing
or incomplete record is missing evidence. Scratch space lives under
`$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*` and only that run directory is removed on exit.
"""

import errno
import contextlib
import hashlib
import json
import os
import platform
import re
import signal
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
import check_modes  # noqa: E402
import check_runner  # noqa: E402

PKG = "scene_paint"
PKG_NAME = "gekko_scene_paint"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
HOOKS = "-define:SCENE_PAINT_TEST_HOOKS=true"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
TEST_DEFINES = [
    HOOKS,
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
RANDOM_TRACES = 100
RANDOM_STEPS = 60
RANDOM_SEED = 12345
DIRECTED_SEED = 12345
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")
LOG_INDEX = Path(".raven/scene-paint-check.log")
# The visible smoke publishes apart: the two tasks of the suite may run at the same time.
SMOKE_INDEX = Path(".raven/scene-paint-smoke.log")

PRODUCTION_FILES = ["decide.odin", "hooks.odin", "paint.odin", "native.odin", "host.odin"]
# Reviewed direct imports of the production files (the closure is also checked from the compiler's
# dependency export).
PRODUCTION_IMPORTS = {
    "scene_paint/decide.odin": {"base:intrinsics", "core:math", "../metal", "../ui"},
    "scene_paint/hooks.odin": set(),
    "scene_paint/paint.odin": {"base:runtime", "core:mem", "core:strings", "../bridge", "../metal", "../text",
                               "../ui", "../window", "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "scene_paint/native.odin": {"../metal", "../window", "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "scene_paint/host.odin": {"../metal", "../window", "core:sys/darwin/Foundation"},
}
FORBIDDEN_PRODUCTION_IMPORT = re.compile(r"gputest|/gpu\b|images|emaki|bukko|pdf|quint|raven|AppKit|MetalKit", re.I)
PUBLIC_API = ["init", "destroy", "draw", "capture", "release", "hooks"]
PUBLIC_TYPES = ["Painter", "Label", "Scene", "Config", "Error", "Format", "Pixels", "Host"]
PRIVATE_HELPERS = {
    "decide.odin": ["first_failure", "layout_for", "capture_axis", "list_fits", "generation_decide",
                    "plan_storage", "clip_rect", "pen_ok"],
    "paint.odin": ["admit", "stage_labels", "commit_stage", "key_equal", "bind_draw", "unbind"],
    "native.odin": ["native_check", "extent_check"],
}
REQUIRED_TESTS = [
    "oracle_layout", "oracle_capacity", "oracle_generation", "oracle_clip", "oracle_admission",
    "lifecycle_resize_failure_preserves_publication", "cache_key_tint_change_misses",
    "leak_no_residue_after_destroy", "stale_generation_rejected",
    "pixels_labels_pairs_1x", "pixels_labels_pairs_2x", "pixels_label_order", "pixels_clear_and_fills",
    "pixels_draw_equals_capture", "pixels_non_latin_ink", "pixels_clip_fractional_edges",
    "batch_boundary_quads", "batch_boundary_labels", "native_check_rows", "alloc_warm_paths_tracked",
    "stability_repeat_100", "stability_independent_inputs", "stability_resize_roundtrip",
    "stability_staged_vs_committed", "hit_edges_before_after_paint", "hit_vs_pixel_coverage",
    "cache_lookup_is_linear_at_2048", "cache_lookup_is_linear_at_1024",
    "cache_colliding_keys_keep_pixels_and_ownership", "cache_fixture_setup_failures_are_explicit",
]
# The offscreen bench fixture's own tests. It is built as the program is, without hooks.
SETUP_TESTS = ["main.partial_setup_releases_the_renderer_once", "main.complete_setup_releases_the_renderer_once",
               "main.each_fixture_keeps_its_own_device_identity"]
SETUP_DEFINES = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
# Independent jobs of one step that may run at once.
WIDTH = 2
# Directed Quint runs and coverage; the Odin replay and painter.qnt must agree.
DIRECTED = [
    "failedAndDoubleInitTest", "emptyAndAtLimitTest", "staleEqualityAndMaxGenerationTest",
    "resizeFailureThenRetryTest", "modeConflictTest", "abandonThenReuseTest",
    "twoSubmissionsThenDrainTest", "coldFailuresThenOppositeModeTest",
    "outputHeldAcrossDestroyAndReinitTest", "captureLimitsTest", "warmCaptureFaultsTest",
    "warmDrawFaultsTest", "endsLiveWithOutputTest", "endsWithPendingDrawTest",
]
BASE_TRACE = "twoSubmissionsThenDrainTest"
REQUIRED_OPS = {"paint_init", "draw", "capture", "submit", "abandon", "drain", "release", "destroy",
                "draw_fault", "capture_fault", "paint_init_fault"}


class Gate(Exception):
    pass


def stdout_is_index(index):
    """True when this process's stdout already is the index file (shell redirection)."""
    try:
        return index.exists() and os.path.samefile(sys.stdout.fileno(), index)
    except (OSError, ValueError, AttributeError):
        return False


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def child_exited(pid):
    result = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
    return (result is not None and result.si_pid == pid and
            result.si_code in (os.CLD_EXITED, os.CLD_KILLED, os.CLD_DUMPED))


def kill_owned_group(pid):
    """Signal the group; tolerate Darwin EPERM only when no live member remains."""
    try:
        os.killpg(pid, signal.SIGKILL)
    except OSError as error:
        if (sys.platform != "darwin" or error.errno != errno.EPERM):
            raise
        try:
            if not child_exited(pid):
                raise error
            result = subprocess.run(
                ["/bin/ps", "-axo", "pgid=,pid=,state="],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=2, check=True,
                text=True,
            )
            if not result.stdout.strip():
                raise error
            members = []
            for line in result.stdout.splitlines():
                fields = line.split()
                if (len(fields) != 3 or not fields[0].isdigit() or
                        not fields[1].isdigit()):
                    raise error
                if int(fields[0]) == pid:
                    members.append((int(fields[1]), fields[2]))
            if len(members) > 1 or any(member_pid != pid or not state.startswith("Z") for member_pid, state in members):
                raise error
        except (OSError, subprocess.SubprocessError, UnicodeError, ValueError) as inspection_error:
            if inspection_error is error:
                raise
            raise error from inspection_error


class ContractInterrupted(Exception):
    def __init__(self, signum, stdout, stderr, returncode=None):
        self.signum, self.stdout, self.stderr = signum, stdout, stderr
        self.returncode = returncode


def cleanup_owned_session(leader):
    """Stop remaining members while the unreaped leader reserves the session ID."""
    if leader == os.getsid(0):
        raise OSError("refusing to clean our own session")
    deadline = time.monotonic() + 5
    while True:
        try:
            result = subprocess.run(["/bin/ps", "-axo", "pid="], stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True, timeout=2, check=True)
        except (subprocess.SubprocessError, UnicodeError) as exc:
            raise OSError("cannot inspect owned session") from exc
        fields = result.stdout.split()
        if not fields or any(not field.isdigit() for field in fields):
            raise OSError("invalid process listing")
        survivors = []
        for field in fields:
            pid = int(field)
            if pid == leader or pid <= 1:
                continue
            try:
                if os.getsid(pid) == leader:
                    survivors.append(pid)
            except ProcessLookupError:
                continue
        if not survivors:
            return
        for pid in survivors:
            try:
                if os.getsid(pid) == leader:
                    os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        if time.monotonic() >= deadline:
            raise OSError("owned session members did not disappear")
        time.sleep(0.05)


def run_contract_suite(argv, cwd, env, timeout):
    """Keep the suite leader unreaped until its entire process group is stopped."""
    with tempfile.TemporaryFile(dir=env.get("TMPDIR")) as out, tempfile.TemporaryFile(dir=env.get("TMPDIR")) as err:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                stdout=out, stderr=err, start_new_session=True)
        expired = False
        received = None
        cleanup_error = None
        previous = {}
        def interrupt(signum, _frame):
            nonlocal received
            if received is None:
                received = signum
        try:
            for signum in (signal.SIGINT, signal.SIGTERM):
                previous[signum] = signal.signal(signum, interrupt)
            deadline = time.monotonic() + timeout
            while not child_exited(proc.pid):
                if received is not None:
                    break
                if time.monotonic() >= deadline:
                    expired = True
                    break
                time.sleep(0.05)
        finally:
            try:
                if expired or received is not None:
                    try:
                        os.kill(proc.pid, signal.SIGTERM)
                        # A stopped leader cannot process termination until resumed.
                        os.kill(proc.pid, signal.SIGCONT)
                    except ProcessLookupError:
                        pass
                    except OSError as exc:
                        cleanup_error = exc
                    # Allow nested owned helpers to finish their bounded cleanup.
                    deadline = time.monotonic() + 45
                    while not child_exited(proc.pid) and time.monotonic() < deadline:
                        time.sleep(0.05)
                try:
                    kill_owned_group(proc.pid)
                except ProcessLookupError:
                    pass
                except OSError as exc:
                    if cleanup_error is None:
                        cleanup_error = exc
                try:
                    if not child_exited(proc.pid):
                        proc.kill()
                    deadline = time.monotonic() + 5
                    while not child_exited(proc.pid):
                        if time.monotonic() >= deadline:
                            raise OSError("suite leader did not exit")
                        time.sleep(0.05)
                    cleanup_owned_session(proc.pid)
                except OSError as exc:
                    if cleanup_error is None:
                        cleanup_error = exc
            finally:
                try:
                    proc.kill() if not child_exited(proc.pid) else None
                except ProcessLookupError:
                    pass
                finally:
                    proc.wait()
                    for signum, handler in previous.items():
                        signal.signal(signum, handler)
        out.seek(0)
        err.seek(0)
        stdout, stderr = out.read(), err.read()
        if cleanup_error is not None:
            cleanup_error.stdout, cleanup_error.stderr = stdout, stderr
            cleanup_error.returncode = proc.returncode
            raise cleanup_error
        if expired:
            error = subprocess.TimeoutExpired(argv, timeout, output=stdout, stderr=stderr)
            error.returncode = proc.returncode
            raise error
        if received is not None:
            raise ContractInterrupted(received, stdout, stderr, proc.returncode)
        return subprocess.CompletedProcess(argv, proc.returncode, stdout, stderr)


class Harness:
    def __init__(self, log_index):
        self.started = time.time()
        os.chdir(REPO)
        Path(".raven").mkdir(exist_ok=True)
        self.previous_record = None
        if log_index.exists():
            self.previous_record = log_index.read_text()
        # Raven resolves Lean through mise; a bare `lean` may be an elan shim without a toolchain.
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{lean_root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        self.evidence = Path(tempfile.mkdtemp(prefix="scene-paint-check.", dir=".raven")).resolve()
        self.run_id = self.evidence.name
        self.manifest = self.evidence / "manifest.json"
        self.index = log_index.resolve()
        # When the caller redirected stdout into the index file (`... > .raven/scene-paint-check.log`),
        # a second descriptor that truncates and appends would overwrite the bytes the shell's own
        # descriptor writes. The index is then written only through stdout; otherwise directly.
        # Either way a clean copy lives in the evidence directory.
        self.index_is_stdout = stdout_is_index(log_index)
        self.index_copy = self.evidence / "index.log"
        self.note_index(f"RUN {self.run_id}", fresh=True)
        self.note_index(f"DIR {self.evidence}")
        self.note_index(f"MANIFEST {self.manifest}")
        self.note_index(f"STARTED {self.started}")
        self.note_index("STATUS running")
        if self.previous_record is not None:
            (self.evidence / "previous-index.log").write_text(self.previous_record)
        for tool in ("odin", "quint", "lean", "otool", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        scratch_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not scratch_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(
            os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
            MTL_DEBUG_LAYER="1", ODIN_TEST_FAIL_ON_BAD_MEMORY="true",
        )
        for sub in ("logs", "bin", "lean", "quint", "neg", "mut", "pixels", "bench"):
            (self.evidence / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0
        self.odin_root = None
        self.test_count = 0
        self.lock = threading.RLock()
        os.environ.update(TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])

    def number(self, name):
        with self.lock:
            self.counter += 1
            return self.evidence / "logs" / f"{self.counter:03d}-{name}.log"

    def record(self, name, argv, log, rc, text, mode=None, expect_fail=False):
        log.write_text("$ " + " ".join(argv) + "\n" + text + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "mode": mode, "seed": None, "log": str(log),
                                  "exit": rc, "expected_failure": expect_fail})
            self.note_index(f"LOG {name} exit={rc} expected_failure={expect_fail} {log}")

    def build(self, name, package, **options):
        """A test binary from the shared helper; control copies pass scratch."""
        log = self.number(name)
        argv = ["odin_binary", str(package), *(f"{k}={v}" for k, v in options.items())]
        try:
            binary = check_runner.odin_binary(package, **options)
        except (check_runner.CompileError, ValueError) as e:
            self.record(name, argv, log, 1, str(e))
            raise Gate(f"{name}: build failed, log {log}")
        self.record(name, argv, log, 0, binary.log.read_text() + ("reused\n" if binary.reused else ""))
        return binary

    def tests(self, name, binary, names=None, count=None, env=None, expect_fail=False):
        log = self.number(name)
        # The Metal banner names the process, so run a copy that carries this step's name.
        exe = fresh(self.evidence / "bin" / name)
        shutil.copyfile(binary.path, exe)
        exe.chmod(0o755)
        binary = binary._replace(path=exe)
        argv = [str(exe), *([] if names is None else ["-tests:" + ",".join(names)])]
        try:
            out = check_runner.run_tests(binary, names, count=count, env=env or self.env, timeout=3600,
                                         expect_fail=expect_fail)
        except check_runner.SelectionError as e:
            self.record(name, argv, log, 1, str(e), expect_fail=expect_fail)
            raise Gate(f"{name}: {str(e).splitlines()[0]}, log {log}")
        out = binary.log.read_text() + out
        self.record(name, argv, log, int(expect_fail), out, expect_fail=expect_fail)
        return out

    def note_index(self, line, fresh=False):
        with open(self.index_copy, "w" if fresh else "a") as f:
            f.write(line + "\n")
            f.flush()
            os.fsync(f.fileno())
        if self.index_is_stdout:
            print(line, flush=True)
            try:
                os.fsync(sys.stdout.fileno())
            except OSError:
                pass
            return
        with open(self.index, "w" if fresh else "a") as f:
            f.write(line + "\n")
            f.flush()
            os.fsync(f.fileno())

    # ---- command runner -------------------------------------------------------------------
    def run(self, name, argv, mode=None, seed=None, expect_fail=False, env=None, timeout=3600,
            stdout_to=None, cwd=None):
        # The launcher tests call this unbound on a plain namespace, so no other method is used.
        lock = getattr(self, "lock", None) or contextlib.nullcontext()
        with lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        began = time.time()
        actual_returncode = None
        cleanup_failed = False
        interrupted = None
        timed_out = False
        try:
            if name == "background-smoke-contract":
                done = run_contract_suite(argv, cwd or REPO, env or self.env, timeout)
            else:
                done = subprocess.run(argv, cwd=cwd or REPO, env=env or self.env, capture_output=True,
                                      timeout=timeout)
            rc = done.returncode
            actual_returncode = rc
            out = done.stdout.decode("utf-8", "replace")
            err = done.stderr.decode("utf-8", "replace")
            if stdout_to is not None:
                Path(stdout_to).write_text(out)
                combined = err
            else:
                combined = out + err
        except OSError as exc:
            if not hasattr(exc, "returncode"):
                raise
            cleanup_failed = True
            rc = exc.returncode
            actual_returncode = exc.returncode
            combined = (exc.stdout + exc.stderr).decode("utf-8", "replace") + f"\ncleanup error: {exc}\n"
        except ContractInterrupted as exc:
            interrupted = 128 + exc.signum
            actual_returncode = exc.returncode
            rc = 128 + exc.signum
            combined = (exc.stdout + exc.stderr).decode("utf-8", "replace") + "\ninterrupted\n"
        except subprocess.TimeoutExpired as exc:
            timed_out = True
            def decode_partial(value):
                return value.decode("utf-8", "replace") if isinstance(value, bytes) else (value or "")
            actual_returncode = getattr(exc, "returncode", None)
            rc = 124
            combined = decode_partial(exc.stdout) + decode_partial(exc.stderr) + f"\ntimeout after {timeout}s\n"
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + "\n")
            f.write(f"# mode={mode} seed={seed} expect_fail={expect_fail}\n")
            f.write(combined)
            f.write(f"\n--- PROCESS EXIT {actual_returncode} ---\n")
            f.write(f"--- EXIT {rc} ---\n")
        record = {"name": name, "argv": argv, "mode": mode, "seed": seed, "log": str(log), "exit": rc,
                  "process_exit": actual_returncode, "expected_failure": expect_fail, "seconds": round(time.time() - began, 2)}
        with lock:
            self.commands.append(record)
            self.note_index(f"LOG {name} exit={rc} expected_failure={expect_fail} {log}")
        if cleanup_failed:
            raise Gate(f"{name}: cleanup error, log {log}")
        if interrupted is not None:
            raise SystemExit(interrupted)
        if timed_out or rc == 124:
            raise Gate(f"{name}: timeout, log {log}")
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        if not log.read_text().rstrip().endswith(f"--- EXIT {rc} ---"):
            raise Gate(f"{name}: incomplete log {log}")
        return combined

    def finish(self, ok, error, exit_status=None):
        status = (0 if ok else 1) if exit_status is None else exit_status
        manifest = {
            "run": self.run_id, "overall_exit": status, "error": error, "started": self.started,
            "finished": time.time(), "evidence": str(self.evidence), "versions": self.notes.get("versions", {}),
            "seed": RANDOM_SEED, "coverage": self.coverage, "notes": self.notes, "commands": self.commands,
            "log_index": str(self.index), "complete": True,
            "device_memory_architecture": self.notes.get("device_memory_architecture"),
            "unexercised_hardware_paths": self.notes.get("unexercised_hardware_paths"),
        }
        self.manifest.write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)
        self.note_index(f"STATUS finished run={self.run_id} exit={status}")
        self.note_index(f"COMPLETE run={self.run_id} exit={status} commands={len(self.commands)}")


# ---- hygiene ---------------------------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def test_names(text):
    return re.findall(r"^[ \t]*@\(test\)\s*\n[ \t]*(\w+)\s*::\s*proc", text, re.M)


def check_hygiene(h):
    base = REPO / PKG
    for rel, allowed in PRODUCTION_IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
        for imp in got:
            if FORBIDDEN_PRODUCTION_IMPORT.search(imp):
                raise Gate(f"{rel}: forbidden production import {imp}")
    for path in base.glob("*.odin"):
        if path.name in PRODUCTION_FILES or path.name.endswith("_test.odin"):
            continue
        raise Gate(f"unreviewed non-test odin file in the package: {path.name}")
    tests = sorted(base.glob("*_test.odin"))
    if not tests:
        raise Gate("no scene_paint/*_test.odin files")
    names = []
    for path in tests:
        text = path.read_text()
        if not re.search(r"^#\+test\s*$", text, re.M):
            raise Gate(f"{path.name}: missing the #+test tag")
        found = test_names(text)
        if len(found) != len(re.findall(r"^[ \t]*@\(test\)\s*$", text, re.M)):
            raise Gate(f"{path.name}: an @(test) attribute is not directly followed by a proc")
        names += found
    if len(set(names)) != len(names):
        raise Gate(f"duplicate test names: {sorted(n for n in set(names) if names.count(n) > 1)}")
    missing = [n for n in REQUIRED_TESTS if n not in names]
    if missing:
        raise Gate(f"required tests missing: {missing}")
    h.test_count = len(names)
    h.coverage["test_count"] = len(names)
    prod = {n: (base / n).read_text() for n in PRODUCTION_FILES}
    api_text = prod["paint.odin"] + prod["native.odin"] + prod["host.odin"]
    for name in PUBLIC_API:
        if not re.search(rf"^{name} ::\s*proc", api_text, re.M):
            raise Gate(f"public operation {name} is missing")
        if re.search(rf"^@\(private[^\n]*\)\s*\n{name} ::", api_text, re.M):
            raise Gate(f"{name} must be public")
    for name in PUBLIC_TYPES:
        if not re.search(rf"^{name} ::", api_text + prod["decide.odin"], re.M):
            raise Gate(f"public type {name} is missing")
    for rel, helpers in PRIVATE_HELPERS.items():
        text = prod[rel]
        for name in helpers:
            if not re.search(rf"^@\(private[^\n]*\)\s*\n{name} ::", text, re.M):
                raise Gate(f"{name} in {rel} must be exactly one @(private) helper")
    hooks = prod["hooks.odin"]
    if not re.search(r"@\(private\)\s*\nSCENE_PAINT_TEST_HOOKS :: #config\(SCENE_PAINT_TEST_HOOKS, false\)", hooks):
        raise Gate("the private hook switch must default to false")
    for rel in ("paint.odin", "native.odin", "host.odin", "decide.odin"):
        if "when SCENE_PAINT_TEST_HOOKS" in prod[rel]:
            raise Gate(f"{rel} must not branch on the hook switch itself; hooks.odin owns it")
    if "unsafe" in "".join(prod.values()):
        raise Gate("unreviewed unsafe marker in production")
    h.coverage["hygiene_files"] = len(PRODUCTION_IMPORTS) + len(tests)


# ---- ITF helpers -----------------------------------------------------------------------------

def load_states(path):
    return json.loads(Path(path).read_text())["states"]


def itf_str(v):
    if isinstance(v, dict):
        if "tag" in v:
            return v["tag"]
        if "#bigint" in v:
            return v["#bigint"]
    return str(v)


def itf_bump(v):
    if isinstance(v, dict) and "#bigint" in v:
        return {"#bigint": str(int(v["#bigint"]) + 1)}
    if isinstance(v, int):
        return v + 1
    raise Gate(f"cannot corrupt ITF value {v!r}")


def check_directed_set(directory):
    directory = Path(directory)
    files = {p.name[: -len(".itf.json")]: p for p in directory.glob("*.itf.json")}
    for name in DIRECTED:
        if name not in files:
            raise Gate(f"missing trace {name}")
    if set(files) != set(DIRECTED):
        raise Gate(f"unexpected directed traces: {sorted(set(files) - set(DIRECTED))}")
    total = 0
    for name, path in files.items():
        states = load_states(path)
        if len(states) < 2:
            raise Gate(f"{name}: trivial trace ({len(states)} states)")
        total += len(states)
    return sorted(str(p) for p in files.values()), total


def check_random_set(files):
    if len(files) != RANDOM_TRACES:
        raise Gate(f"random: {len(files)} traces, required exactly {RANDOM_TRACES}")
    ops, total, long_traces = set(), 0, 0
    for f in files:
        states = load_states(f)
        if len(states) < 2:
            raise Gate(f"{f}: malformed trace")
        if len(states) >= 10:
            long_traces += 1
        total += len(states)
        for s in states:
            if isinstance(s, dict) and "op" in s:
                ops.add(itf_str(s["op"]))
    if long_traces < RANDOM_TRACES // 2 or not REQUIRED_OPS <= ops:
        raise Gate(f"random traces are trivial: long {long_traces}, ops {sorted(ops)}")
    return total


# ---- Odin helpers ------------------------------------------------------------------------------

def odin_root(h):
    if h.odin_root is None:
        h.odin_root = Path(os.path.realpath(h.run("odin-root", ["odin", "root"]).strip()))
    return h.odin_root


# Window composition and in-flight frame retirement are mandatory in every build.
SCENE_PACKAGES = {"scene_paint", "metal", "ui", "bridge", "text", "window",
                  "window/backdrop", "window/retirement"}
CLOSURES = {
    "package": SCENE_PACKAGES,
    "consumer": SCENE_PACKAGES | {"scene_paint/consumer"},
    "smoke": SCENE_PACKAGES | {"scene_paint/smoke"},
    "bench": SCENE_PACKAGES | {"scene_paint/bench"},
    "replay": SCENE_PACKAGES | {"scene_paint/replay", "vendor/raven/quint-odin"},
    # odin test enables dependency tests too. Text tests import paths and backdrop tests import ime.
    "test": SCENE_PACKAGES | {"paths", "ime"},
}


def check_closure(h, depfile, kind, label):
    if not Path(depfile).is_file():
        raise Gate(f"{label}: no dependency export {depfile}")
    sources = json.loads(Path(depfile).read_text())["source_files"]
    repo_real = Path(os.path.realpath(REPO))
    root = odin_root(h)
    dirs, test_files = set(), []
    for src in sources:
        real = Path(os.path.realpath(src))
        if real.is_relative_to(repo_real):
            rel = real.relative_to(repo_real)
            if str(rel).startswith((".raven/", "apps/", "gputest/", "gpu/", "surface/")):
                raise Gate(f"{label}: unexpected source {rel}")
            dirs.add(str(rel.parent))
            if rel.name.endswith("_test.odin"):
                if kind != "test":
                    raise Gate(f"{label}: dependency includes a test source: {rel}")
                header = real.read_text().splitlines()
                if "#+test" not in header[:3]:
                    raise Gate(f"{label}: missing test build constraint: {rel}")
                if rel.parent == Path("scene_paint"):
                    test_files.append(str(rel))
        elif not real.is_relative_to(root):
            raise Gate(f"{label}: unexpected external source {real}")
    want = CLOSURES[kind]
    if not want <= dirs:
        raise Gate(f"{label}: local closure {sorted(dirs)} lacks {sorted(want - dirs)}")
    if dirs - want:
        raise Gate(f"{label}: unexpected packages {sorted(dirs - want)}")
    if kind == "test" and not test_files:
        raise Gate(f"{label}: no scene_paint tests in compiler inputs")
    h.notes.setdefault("closures", {})[label] = sorted(dirs)


def odin_cmd(verb, pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", verb, str(pkg), "-vet", *MODES[mode], *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def check_otool(h, binary, label, allow_appkit):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if not libs or bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    h.notes.setdefault("linked_libraries", {})[label] = libs
    h.notes.setdefault("links_appkit", {})[label] = any("AppKit" in lib for lib in libs)


def fresh(path):
    path = Path(path)
    for stale in (path, path.with_suffix(".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


APPLE_LOG_PREFIX = r"[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3} "


def banner_pattern(process):
    return re.compile(r"(?m)^(?:" + APPLE_LOG_PREFIX + re.escape(process) +
                      r"\[[0-9]+:[0-9]+\] )?Metal API Validation Enabled[ \t]*\r?$")


BANNER = banner_pattern("smoke")


def scrub_banner(text):
    return BANNER.sub("", text)


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected or int(m.group(1)) == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    scan = banner_pattern(label).sub("", log)
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation|mtldebug|skipp|leaked", scan):
        raise Gate(f"{label}: memory, validation or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed", log):
        raise Gate(f"{label}: failing tests")
    if "successful" not in log:
        raise Gate(f"{label}: no success marker")


# ---- gates -------------------------------------------------------------------------------------

def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = REPO / ".raven" / "raven"
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing .raven/raven: run `mise run build:raven` first")
    if not (REPO / "vendor/raven/quint-odin/replay.odin").is_file():
        raise Gate("missing pinned vendor/raven sources")
    versions = {"odin": version.strip(), "platform": platform.platform(), "machine": platform.machine()}
    versions["quint"] = h.run("quint-version", ["quint", "--version"]).strip()
    versions["lean"] = h.run("lean-version", ["lean", "--version"]).strip()
    versions["sw_vers"] = h.run("sw-vers", ["sw_vers"]).strip().replace("\n", "; ")
    h.notes["versions"] = versions
    h.notes["seeds"] = {"quint_directed": DIRECTED_SEED, "quint_random": RANDOM_SEED}


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    olean.mkdir()
    source = REPO / PKG / "Contract.lean"
    digest = sha256(source)
    text = source.read_text()
    if re.search(r"\bsorry\b|\baxiom\b|\bunsafe\b|\bimplemented_by\b|\bextern\b", text):
        raise Gate("Contract.lean contains sorry, axiom, unsafe or an external implementation")
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    out = h.run("lean-prove", [".raven/raven", "lean", "prove", f"{PKG}/Contract.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    if re.search(r"(?i)warning", out):
        raise Gate("Lean proof emitted warnings")
    declared = re.findall(r"^theorem (\w+)", text, re.M)
    if int(m.group(2)) < len(declared):
        raise Gate(f"audit counted {m.group(2)} theorems but {len(declared)} are declared")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.notes["theorems"] = declared
    h.run("lean-olean", [".raven/raven", "lean", "olean", f"{PKG}/Contract.lean"], env=env)
    if not (olean / PKG / "Contract.olean").is_file():
        raise Gate("the audited Contract.olean was not published")
    oracle = lean_dir / "oracle.txt"
    h.run("lean-driver", ["lean", "-DwarningAsError=true", "--run", f"{PKG}/ContractDriver.lean"],
          env=env, stdout_to=oracle)
    if sha256(source) != digest:
        raise Gate("Contract.lean changed during proof")
    counts = json.loads((REPO / PKG / "oracle_counts.json").read_text())
    check_oracle_shape(oracle, counts)
    h.coverage["oracle_rows"] = sum(counts.values())
    return oracle


def check_oracle_shape(oracle, counts_expected):
    """Structure only: no Python reimplementation of any decision."""
    seen, counts = set(), {k: 0 for k in counts_expected}
    text = Path(oracle).read_text()
    if not text.strip():
        raise Gate("empty oracle")
    for line in text.splitlines():
        m = re.fullmatch(r"ROW (\w+) (.+?) \| ((?:\w+=-?\d+ ?)+)", line)
        if not m or m.group(1) not in counts:
            raise Gate(f"malformed oracle row {line!r}")
        key = (m.group(1), m.group(2))
        if key in seen:
            raise Gate(f"duplicate oracle key {key}")
        seen.add(key)
        counts[m.group(1)] += 1
    if counts != counts_expected:
        raise Gate(f"oracle row counts {counts} != {counts_expected}")


def gate_quint(h):
    spec = f"{PKG}/painter.qnt"
    h.run("quint-typecheck", [".raven/raven", "quint", "check", spec])
    qdir = h.evidence / "quint"
    ddir = qdir / "directed"
    ddir.mkdir()
    h.run("quint-test-directed", ["quint", "test", spec, "--backend", "rust", "--seed", str(DIRECTED_SEED),
                                  "--max-samples", "1", "--out-itf", f"{ddir}/{{test}}.itf.json"],
          seed=DIRECTED_SEED)
    directed_files, directed_states = check_directed_set(ddir)
    rdir = qdir / "random"
    rdir.mkdir()
    h.run("quint-run-random", ["quint", "run", spec, "--backend", "rust", "--invariant", "safe",
                               "--max-samples", str(RANDOM_TRACES), "--n-traces", str(RANDOM_TRACES),
                               "--max-steps", str(RANDOM_STEPS), "--seed", str(RANDOM_SEED),
                               "--out-itf", f"{rdir}/{{seq}}.itf.json"], seed=RANDOM_SEED)
    random_files = sorted(str(p) for p in rdir.glob("*.itf.json"))
    random_states = check_random_set(random_files)
    h.coverage.update(directed_traces=len(directed_files), directed_states=directed_states,
                      random_traces=len(random_files), random_states=random_states)
    return {"directed": (directed_files, directed_states), "random": (random_files, random_states)}


def build_obj(h, mode, label, pkg, kind, extra=()):
    obj = fresh(h.evidence / "bin" / f"{label}-{mode}.o")
    dep = obj.with_suffix(".deps.json")
    h.run(f"build-{label}-{mode}", odin_cmd("build", pkg, mode, obj, dep, ["-build-mode:obj", "-no-entry-point", *extra]),
          mode=mode)
    check_closure(h, dep, kind, f"{label}-{mode}")


def build_exe(h, mode, label, pkg, kind, extra=()):
    exe = fresh(h.evidence / "bin" / f"{label}-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"build-{label}-{mode}", odin_cmd("build", pkg, mode, exe, dep, list(extra)), mode=mode)
    check_closure(h, dep, kind, f"{label}-{mode}")
    return exe


def gate_builds(h):
    for mode in MODES:
        build_obj(h, mode, "package", PKG, "package")
        # The hook build is a test build only: it must still be exactly the same closure.
        build_obj(h, mode, "package-hooks", PKG, "package", [HOOKS])
        exe = build_exe(h, mode, "consumer", f"{PKG}/consumer", "consumer")
        check_otool(h, exe, f"consumer-{mode}", True)
        test = fresh(h.evidence / "bin" / f"consumer-test-{mode}")
        log = h.run(f"consumer-test-{mode}", odin_cmd(
            "test", f"{PKG}/consumer", mode, test,
            extra=["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                   "-define:ODIN_TEST_THREADS=1"]), mode=mode)
        check_test_log(log, 1, f"consumer-test-{mode}")
        out = h.run(f"consumer-run-{mode}", [exe], mode=mode)
        m = re.search(r"^CONSUMER ok checks=(\d+)$", out, re.M)
        if not m or int(m.group(1)) == 0:
            raise Gate(f"consumer-{mode}: {m.group(0) if m else 'no CONSUMER line'}")
        h.coverage[f"consumer_checks_{mode}"] = int(m.group(1))
        if re.search(r"(?i)failed assertion|validation|mtldebug", banner_pattern(f"consumer-{mode}").sub("", out)):
            raise Gate(f"consumer-{mode}: Metal validation diagnostics")
    # Consumer source must not import native types.
    for path in (REPO / PKG / "consumer").glob("*.odin"):
        for imp in imports_of(path.read_text()):
            if re.search(r"metal|gpu|AppKit|MetalKit|darwin|Foundation", imp, re.I) and not path.name.endswith("_test.odin"):
                raise Gate(f"consumer imports native package {imp}")
    deps_args = ["--require", "ui", "--require", "bridge", "--require", "text", "--require", "metal",
                 "--require", "window", "--forbid", "gputest", "--forbid", "gpu", "--forbid", "surface",
                 "--forbid", "images"]
    h.run("deps-scene_paint", [sys.executable, "-B", DEPS, PKG, *deps_args])
    h.run("deps-consumer", [sys.executable, "-B", DEPS, f"{PKG}/consumer", "--require", PKG, *deps_args])
    # Reverse edges: no dependency reaches scene_paint.
    for pkg in ("ui", "bridge", "metal", "text", "window"):
        dep = fresh(h.evidence / "bin" / f"reverse-{pkg}.o").with_suffix(".deps.json")
        h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                 f"-out:{h.evidence}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                 f"-export-dependencies-file:{dep}"])
        sources = json.loads(dep.read_text())["source_files"]
        if any("/scene_paint/" in os.path.realpath(s) for s in sources):
            raise Gate(f"{pkg} reaches scene_paint (reverse edge)")
    gate_probes(h)


def gate_probes(h):
    probes = REPO / PKG / "probes"
    expect = json.loads((probes / "expect.json").read_text())
    ok = probes / "ok.odin"
    if not ok.is_file():
        raise Gate("probes/ok.odin is missing")
    names = sorted(k for k in expect if k.endswith(".odin") and k != "ok.odin")
    on_disk = sorted(p.name for p in probes.glob("fail_*.odin"))
    if names != on_disk:
        raise Gate(f"probe files {on_disk} differ from expect.json {names}")
    # Each probe is checked alone (`-file`) without the hook define. The compiling probe proves the
    # import is otherwise valid, so each failure is attributable to its one private symbol.
    for name in ["ok.odin", *names]:
        failing = name != "ok.odin"
        out = h.run(f"probe-{Path(name).stem}",
                    ["odin", "check", probes / name, "-file", "-vet"], expect_fail=failing)
        if failing:
            spec = expect[name]
            if f"{PKG}/probes/{name}" not in out and name not in out:
                raise Gate(f"probe {name}: the diagnostic does not come from the probe file")
            if not re.search(spec["diag_regex"], out, re.I | re.S):
                raise Gate(f"probe {name}: no diagnostic naming {spec['symbol']} (saw {out[:300]!r})")
    h.coverage["probes"] = 1 + len(names)


def build_tests(h, label, mode, package=PKG, scratch=None):
    """MODES carries -o:; the helper takes it as the mode and the rest as flags."""
    level = next(f[3:] for f in MODES[mode] if f.startswith("-o:")) if any(
        f.startswith("-o:") for f in MODES[mode]) else "none"
    flags = ["-vet", *(f for f in MODES[mode] if not f.startswith("-o:"))]
    return h.build(label, package, test=True, mode=level, defines=TEST_DEFINES, flags=flags, scratch=scratch)


def test_env(h, oracle, evidence=None):
    env = dict(h.env, SCENE_PAINT_ORACLE=str(oracle))
    if evidence is not None:
        env["SCENE_PAINT_EVIDENCE"] = str(evidence)
    return env


def check_pixel_evidence(h, directory, mode):
    """Evidence must be real raw pixel pairs with metadata; the hash is recomputed from the raw file."""
    directory = Path(directory)
    records = sorted(directory.glob("*.json"))
    if len(records) < 8:
        raise Gate(f"pixel evidence ({mode}): only {len(records)} records")
    raw_total = 0
    differing_pairs, distinct_hashes = 0, set()
    for rec in records:
        data = json.loads(rec.read_text())
        for field in ("schema", "test", "tag", "width", "height", "stride", "a", "b", "masks", "samples",
                      "diff_in_mask", "diff_out_mask"):
            if field not in data:
                raise Gate(f"{rec.name}: missing evidence field {field}")
        if data["schema"] != "scene-paint-pixel-evidence-1":
            raise Gate(f"{rec.name}: unknown evidence schema")
        for side in ("a", "b"):
            img = data[side]
            raw = directory / img["file"]
            if not raw.is_file():
                raise Gate(f"{rec.name}: raw image {img['file']} is missing")
            body = raw.read_bytes()
            if len(body) != img["width"] * 4 * img["height"]:
                raise Gate(f"{rec.name}: raw image {img['file']} has the wrong size")
            digest = 0xcbf29ce484222325
            for byte in body:
                digest = ((digest ^ byte) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
            if f"{digest:016x}" != img["fnv64"]:
                raise Gate(f"{rec.name}: hash of {img['file']} does not match its raw bytes")
            raw_total += 1
            distinct_hashes.add(img["fnv64"])
        if data["a"]["fnv64"] != data["b"]["fnv64"]:
            differing_pairs += 1
    # Real composed output must show ink: paired comparisons that all hash equal, or a handful of
    # distinct images, mean the tests compared blank or identical frames.
    if differing_pairs < 4 or len(distinct_hashes) < 8:
        raise Gate(f"pixel evidence ({mode}): {differing_pairs} differing pairs, {len(distinct_hashes)} distinct images")
    h.coverage[f"pixel_differing_pairs_{mode}"] = differing_pairs
    h.coverage[f"pixel_records_{mode}"] = len(records)
    h.coverage[f"pixel_images_{mode}"] = raw_total


def check_replay_paths(out, files, label):
    # A volume or checkout name can contain spaces. Match the complete path,
    # including multiplicity, so duplicate successes cannot hide a missing trace.
    paths = re.findall(r"^REPLAY trace=([^\r\n]+) steps=[0-9]+ ok$", out, re.M)
    if sorted(paths) != sorted(files):
        raise Gate(f"{label}: replay paths differ from inputs ({len(paths)} ok lines for {len(files)} traces)")


def tests_and_replay_mode(h, mode, oracle, traces):
    pix = h.evidence / "pixels" / mode
    pix.mkdir()
    binary = build_tests(h, f"build-unit-{mode}", mode)
    log = h.tests(f"unit-{mode}", binary, count=h.test_count, env=test_env(h, oracle, pix))
    dep = binary.deps
    check_test_log(log, h.test_count, f"unit-{mode}")
    check_closure(h, dep, "test", f"test-{mode}")
    h.coverage[f"tests_{mode}"] = h.test_count
    check_pixel_evidence(h, pix, mode)
    exe = fresh(h.evidence / "bin" / f"replay-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"replay-build-{mode}", odin_cmd("build", f"{PKG}/replay", mode, exe, dep, [HOOKS]), mode=mode)
    check_closure(h, dep, "replay", f"replay-{mode}")
    check_otool(h, exe, f"replay-{mode}", True)
    for kind, (files, states) in traces.items():
        out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode,
                    seed=RANDOM_SEED if kind == "random" else DIRECTED_SEED)
        m = re.search(r"^REPLAY_SUMMARY traces=(\d+) steps=(\d+)", out, re.M)
        if not m or int(m.group(1)) != len(files) or int(m.group(2)) != states:
            raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {states} steps, "
                       f"got {m.group(0) if m else None}")
        am = re.search(r"actions=\{([^}]*)\}", out)
        seen_ops = {kv.split("=")[0] for kv in am.group(1).split(",") if kv} if am else set()
        if kind == "directed" and not REQUIRED_OPS <= seen_ops:
            raise Gate(f"replay-{kind}-{mode}: actions never replayed: {sorted(REQUIRED_OPS - seen_ops)}")
        check_replay_paths(out, files, f"replay-{kind}-{mode}")
        if re.search(r"(?i)failed assertion|validation|mtldebug|leak|bad free", banner_pattern(exe.name).sub("", out)):
            raise Gate(f"replay-{kind}-{mode}: validation or memory diagnostics")
        h.coverage[f"replayed_{kind}_{mode}"] = states
    replay_negatives(h, exe, traces["directed"][0], mode)
    drain_fault_controls(h, "replay-teardown", [exe, traces["directed"][0][0]], mode)
    h.notes.setdefault("replay_exe", {})[mode] = str(exe)


def gate_setup_tests(h):
    """Partial and complete setup of the offscreen bench fixture: one test binary per mode."""
    for mode in MODES:
        level = next((f[3:] for f in MODES[mode] if f.startswith("-o:")), "none")
        flags = ["-vet", *(f for f in MODES[mode] if not f.startswith("-o:"))]
        binary = h.build(f"build-setup-{mode}", f"{PKG}/bench", test=True, mode=level, defines=SETUP_DEFINES,
                         flags=flags)
        log = h.tests(f"setup-{mode}", binary, SETUP_TESTS)
        check_test_log(log, len(SETUP_TESTS), f"setup-{mode}")
        h.coverage[f"setup_tests_{mode}"] = len(SETUP_TESTS)


def gate_tests_and_replay(h, oracle, traces):
    check_runner.parallel([(f"tests-{m}", lambda m=m: tests_and_replay_mode(h, m, oracle, traces)) for m in MODES],
                          width=WIDTH)


def drain_fault_controls(h, name, argv, mode):
    """A tool that cannot prove its final drain must fail while it still owns the renderer."""
    for fault in ("no_fence", "failed_fence"):
        out = h.run(f"{name}-{fault}-{mode}", argv, mode=mode, expect_fail=True,
                    env=dict(h.env, GEKKO_DRAIN_FAULT=fault))
        if "renderer teardown failed: native references retained" not in out:
            raise Gate(f"{name}-{fault}-{mode}: no teardown diagnostic")


def replay_negatives(h, exe, directed_files, mode):
    base = next(p for p in directed_files if p.endswith(f"{BASE_TRACE}.itf.json"))
    ndir = h.evidence / "quint" / f"negative-{mode}"
    ndir.mkdir(exist_ok=True)

    def variant(name, mutate, expect):
        data = json.loads(Path(base).read_text())
        mutate(data)
        path = ndir / f"{name}.itf.json"
        path.write_text(json.dumps(data))
        # Valid rejection traces stay distinct from these malformed fixtures: the replay must exit
        # nonzero here, and name the intended field.
        out = h.run(f"replay-negative-{name}-{mode}", [exe, path], mode=mode, expect_fail=True)
        if expect not in out:
            raise Gate(f"replay-negative-{name}-{mode}: expected diagnostic {expect!r}")
        h.run(f"replay-negative-mode-{name}-{mode}", [exe, "--negative", path], mode=mode)

    def bump_last(field):
        def f(d):
            for s in reversed(d["states"]):
                if field in s:
                    s[field] = itf_bump(s[field])
                    return
            raise Gate(f"no state with {field}")
        return f

    variant("unknown-op", lambda d: d["states"][2].__setitem__("op", "bogus"), "bogus")
    variant("empty", lambda d: d.__setitem__("states", []), "missing states")
    variant("bad-hits", bump_last("hits"), "field hits")
    variant("bad-generation", bump_last("gen"), "field gen")
    def missing_field(d):
        # Use schema-free ITF to exercise the painter's own column checks.
        del d["vars"]
        del d["states"][-1]["ukeys"]

    variant("missing-field", missing_field, "malformed")
    bad = ndir / "malformed.itf.json"
    bad.write_text('{"states": [')
    h.run(f"replay-negative-malformed-{mode}", [exe, bad], mode=mode, expect_fail=True)


def machine_identity(h):
    """Real hardware model, CPU architecture and OS build; never a placeholder."""
    model = subprocess.run(["sysctl", "-n", "hw.model"], capture_output=True, text=True)
    name = model.stdout.strip() if model.returncode == 0 else ""
    if not name:
        raise Gate("cannot determine the machine model (sysctl -n hw.model)")
    ident = f"{name} {platform.machine()} macOS {platform.mac_ver()[0]}"
    h.notes["machine"] = ident
    return ident


def run_smoke(h, exe, mode, timeout=120):
    """Run the helper in an owned process group and validate its published evidence."""
    import signal
    name = f"smoke-run-{mode}"
    root = h.evidence / name
    h.counter += 1
    log = h.evidence / "logs" / f"{h.counter:03d}-{name}.log"
    argv = [sys.executable, "-B", f"{PKG}/background_smoke.py", str(exe), str(root)]
    began = time.time()
    timed_out = False
    rc = None
    failure = None
    with log.open("wb") as output:
        output.write(("$ " + " ".join(argv) + "\n").encode())
        output.flush()
        previous = {}
        received = None
        proc = None

        def cancel(signum, _frame):
            nonlocal received
            if received is None:
                received = signum

        try:
            for signum in (signal.SIGINT, signal.SIGTERM):
                previous[signum] = signal.signal(signum, cancel)
            proc = subprocess.Popen(argv, cwd=REPO, env=h.env, stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.STDOUT, process_group=0)
            deadline = time.monotonic() + timeout
            while received is None:
                if child_exited(proc.pid):
                    break
                if time.monotonic() >= deadline:
                    timed_out = True
                    break
                time.sleep(0.05)
            if received is not None or timed_out:
                try:
                    os.kill(proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    # Observe termination without releasing the group leader's PID.
                    os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
                    time.sleep(min(0.05, max(0, deadline - time.monotonic())))
                try:
                    kill_owned_group(proc.pid)
                except ProcessLookupError:
                    pass
                rc = proc.wait()
                # The native supervisor owns its own cleanup after socket closure.
                time.sleep(5)
            else:
                # The leader may have exited abruptly while its launcher remains.
                # Retain its PID until the entire local group has been signaled.
                try:
                    kill_owned_group(proc.pid)
                except ProcessLookupError:
                    pass
                rc = proc.wait()
                # A disconnected native supervisor independently kills and reaps
                # its child; do not finalize the gate before its cleanup window.
                time.sleep(5)
        except BaseException as exc:
            failure = exc
            if proc is not None and rc is None:
                try:
                    kill_owned_group(proc.pid)
                except OSError as cleanup_error:
                    output.write(f"\n--- cleanup signaling error: {cleanup_error} ---\n".encode())
                try:
                    rc = proc.wait(timeout=2)
                except (subprocess.TimeoutExpired, OSError) as wait_error:
                    output.write(f"\n--- cleanup wait error: {wait_error} ---\n".encode())
                    try:
                        proc.kill()
                    except OSError as cleanup_error:
                        output.write(f"\n--- cleanup kill error: {cleanup_error} ---\n".encode())
                    try:
                        rc = proc.wait()
                    except OSError as cleanup_error:
                        output.write(f"\n--- final wait error: {cleanup_error} ---\n".encode())
                finally:
                    time.sleep(5)  # Native supervisor reaps after disconnect.
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
            output.write(f"\n--- EXIT {rc} timeout={timed_out} ---\n".encode())
    record = {"name": name, "argv": argv, "mode": mode, "log": str(log), "exit": rc,
              "timeout": timed_out, "interruption": received,
              "result": str(root / "result.json"), "launcher_log": str(root / "launcher.log"),
              "preparation_log": str(root / "preparation.log"),
              "stdout": str(root / "stdout.bin"), "stderr": str(root / "stderr.bin"),
              "seconds": round(time.time()-began, 2)}
    h.commands.append(record)
    h.note_index(f"LOG {name} exit={rc} timeout={timed_out} {log} result={root / 'result.json'} launcher={root / 'launcher.log'} preparation={root / 'preparation.log'} stdout={root / 'stdout.bin'} stderr={root / 'stderr.bin'}")
    primary = ('interrupted' if received is not None or isinstance(failure, (KeyboardInterrupt, SystemExit))
               else 'gate timeout' if timed_out else 'spawn or execution error' if failure else None)
    evidence_error = None
    try:
        result = json.loads((root / "result.json").read_text())
        if (type(result['helper_exit']) is not int or result['helper_exit'] != rc or result['launcher_log'] != 'launcher.log'
                or type(result['launcher_truncated']) is not bool
                or not (root / 'launcher.log').is_file()
                or result['preparation_log'] != 'preparation.log'
                or not (root / 'preparation.log').is_file()
                or (result['open_exit'] is not None and type(result['open_exit']) is not int)):
            raise ValueError(f"malformed result: {result}")
        streams = []
        for stream_name in ('stdout', 'stderr'):
            info = result['streams'][stream_name]
            if info['path'] != stream_name + '.bin' or type(info['complete']) is not bool:
                raise ValueError(f"incomplete {stream_name}")
            data = (root / info['path']).read_bytes()
            if type(info['bytes']) is not int or len(data) != info['bytes']:
                raise ValueError(f"invalid {stream_name} size")
            streams.append(data.decode('utf-8', 'replace'))
        footer = f"\n--- EXIT {rc} timeout={timed_out} ---\n".encode()
        if not log.read_bytes().endswith(footer):
            raise ValueError('incomplete command log')
        reason, kind, value = result['reason'], result['wait_kind'], result['wait_value']
        if reason is None:
            raise ValueError(f"missing native terminal result; helper error: {result['error']}")
        if (reason is not None and type(reason) is not int) or (kind is not None and type(kind) is not int):
            raise ValueError('invalid terminal status types')
        valid_wait = (type(value) is int and ((kind == 1 and 0 <= value <= 255) or (kind == 2 and 1 <= value < 32)))
        if result['error'] is not None and not isinstance(result['error'], str):
            raise ValueError('invalid error type')
        if reason not in (None, 0, 1, 2):
            raise ValueError('invalid terminal reason')
        if reason in (0, 1) and not valid_wait:
            raise ValueError('invalid wait status')
        if reason is None and (kind is not None or value is not None):
            raise ValueError('wait status without terminal result')
        if reason == 2 and not (valid_wait or (type(kind) is int and kind == 0 and type(value) is int and value == 0)):
            raise ValueError('invalid supervisor failure wait status')
        if reason == 0 and not all(result['streams'][name]['complete'] for name in ('stdout', 'stderr')):
            raise ValueError('incomplete completed result')
        expected_rc = (1 if result['error'] is not None or reason in (None, 2) else
                       124 if reason == 1 else value if kind == 1 else 128 + value)
        if rc != expected_rc:
            raise ValueError('helper exit does not match terminal status')
        if result['error'] is not None or result['open_exit'] != 0 or result['launcher_truncated'] or reason == 2:
            outcome = 'infrastructure failure'
        elif reason == 1:
            outcome = 'supervisor timeout'
        elif reason == 0 and kind == 2:
            outcome = f'child signal {value}'
        elif reason == 0 and kind == 1 and type(value) is int and 0 <= value <= 255:
            outcome = 'success' if value == 0 else f'child exit {value}'
        else:
            raise ValueError('invalid terminal status')
        if outcome == 'success' and not primary:
            out, err = streams
            marker = re.search(r"^SMOKE_FIRST_SUBMITTED pid=[1-9]\d*$", out, re.M)
            banner = any(BANNER.search(stream) for stream in streams)
            diagnostics = any(re.search(r"(?i)failed assertion|validation|mtldebug", BANNER.sub("", stream))
                              for stream in streams)
            summary = re.search(r"^SMOKE ok frames=(\d+) submitted=(\d+) pid_samples=(\d+)", out, re.M)
            if not marker or not banner or diagnostics or not summary or int(summary.group(2)) < 3 or int(summary.group(3)) < 2:
                outcome = 'smoke assertion failure'
        record['evidence_valid'] = True
        record['outcome'] = primary or outcome
        if primary:
            outcome = primary
        h.note_index(f"OUTCOME {name} {outcome} exit={rc} log={log}")
        if primary:
            if failure is not None:
                raise failure
            if received is not None:
                if received == signal.SIGINT:
                    raise KeyboardInterrupt
                raise SystemExit(128 + received)
            raise Gate(f'{name}: {primary}; helper exit {rc}; log {log}')
        if outcome != 'success' or rc != 0:
            raise Gate(f"{mode}: {outcome}; helper exit {rc}; log {log}")
        return streams
    except (OSError, ValueError, KeyError, TypeError) as exc:
        evidence_error = exc
        record['evidence_valid'] = False
        record['evidence_error'] = str(exc)
        record['outcome'] = primary or 'missing or invalid evidence'
        h.note_index(f"OUTCOME {name} {record['outcome']} evidence_valid=false exit={rc} log={log}")
    if received is not None:
        if received == signal.SIGINT:
            raise KeyboardInterrupt
        raise SystemExit(128 + received)
    if failure is not None:
        raise failure
    if timed_out:
        raise Gate(f"{name}: gate timeout; helper exit {rc}; evidence: {evidence_error}; log {log}")
    raise Gate(f"{mode}: missing or invalid smoke evidence: {evidence_error}; log {log}") from evidence_error


def gate_smoke(h):
    """The native window smoke. It shows a window, so only `--smoke` reaches it."""
    with check_runner.exclusive("screen"):
        smoke(h)


def smoke(h):
    for mode in MODES:
        exe = build_exe(h, mode, "smoke", f"{PKG}/smoke", "smoke")
        check_otool(h, exe, f"smoke-{mode}", True)
        out, err = run_smoke(h, exe, mode)
        if not re.search(r"^SMOKE_FIRST_SUBMITTED pid=[1-9]\d*$", out, re.M) or not any(BANNER.search(stream) for stream in (out, err)):
            raise Gate(f"smoke-{mode}: missing foreground PID or Metal validation")
        if any(re.search(r"(?i)failed assertion|validation|mtldebug", BANNER.sub("", stream))
               for stream in (out, err)):
            raise Gate(f"smoke-{mode}: Metal validation diagnostics")
        m = re.search(r"^SMOKE ok frames=(\d+) submitted=(\d+) pid_samples=(\d+)", out, re.M)
        if not m or int(m.group(2)) < 3 or int(m.group(3)) < 2:
            raise Gate(f"smoke-{mode}: {m.group(0) if m else 'no SMOKE line'}")
        h.coverage[f"smoke_submitted_{mode}"] = int(m.group(2))


def gate_bench(h):
    """Offscreen only. The release timing takes the screen lock so that no window run disturbs it."""
    if check_modes.release():
        with check_runner.exclusive("screen"):
            bench(h)
    else:
        bench(h)


def bench(h):
    # Benchmarks: uninstrumented speed numbers (release check only), then a separate counted (hook) run.
    machine = machine_identity(h)
    bench_env = dict(h.env, BENCH_MACHINE=machine)

    def bench_rows(out):
        return [json.loads(ln[len("BENCH "):]) for ln in out.splitlines() if ln.startswith("BENCH ")]

    def counted_run():
        mode = list(MODES)[-1]
        counted = build_exe(h, mode, "bench-counted", f"{PKG}/bench", "bench", [HOOKS])
        out = h.run("bench-counted-run", [counted], mode=mode, timeout=900, env=bench_env)
        drain_fault_controls(h, "bench-teardown", [counted, "--iters", "2", "--warmup", "1"], mode)
        if "BENCH_DONE counted=1" not in out or "BENCH counted violation" in out:
            raise Gate("bench: counted run did not report ok")
        return out

    release = check_modes.release()
    if release:
        exe = build_exe(h, "speed", "bench", f"{PKG}/bench", "bench")
        out = h.run("bench-run", [exe], mode="speed", timeout=900, env=bench_env)
        done = "BENCH_DONE counted=0"
    else:
        print("scene_paint bench: timing runs only with ODIN_CHECK_RELEASE=1", flush=True)
        out = counted_run()
        done = "BENCH_DONE counted=1"
    rows = bench_rows(out)
    if len(rows) < 8 or done not in out:
        raise Gate(f"bench: only {len(rows)} BENCH rows or no completion marker")
    for row in rows:
        for field in ("machine", "device", "unified_memory", "scale", "width", "height", "quads", "labels",
                      "iterations", "median_us", "p95_us"):
            if field not in row:
                raise Gate(f"bench: row lacks {field}")
        if row["machine"] != machine or str(row["machine"]).strip().lower() in ("", "unknown"):
            raise Gate(f"bench: row reports machine {row['machine']!r}, expected {machine!r}")
        if not isinstance(row["device"], str) or not row["device"].strip():
            raise Gate("bench: row has no Metal device name")
        if not isinstance(row["unified_memory"], bool):
            raise Gate("bench: row has no unified_memory flag")
    devices = {(r["device"], r["unified_memory"]) for r in rows}
    if len(devices) != 1:
        raise Gate(f"bench: rows disagree on the device: {sorted(devices)}")
    device, unified = next(iter(devices))
    if release:
        (h.evidence / "bench" / "bench.json").write_text(json.dumps(rows, indent=1))
        h.coverage["bench_rows"] = len(rows)
    else:
        h.coverage["counted_rows"] = len(rows)
    # Hardware that this run cannot exercise is recorded, never implied: sprite upload takes the
    # shared path on unified memory and the managed path on discrete GPUs.
    h.notes["device_memory_architecture"] = {
        "machine": machine, "device": device, "unified_memory": unified,
        "exercised_sprite_upload": "text.upload shared texture" if unified else "managed shader-read texture",
    }
    h.notes["unexercised_hardware_paths"] = [
        "discrete_gpu_managed_sprite_upload (paint.upload_sprite .Managed branch)" if unified
        else "unified_gpu_shared_sprite_upload (text.upload)",
        "multi_gpu_or_external_gpu_renderer_mismatch",
    ]
    if release:
        counted_run()


# ---- baseline and targeted negative controls ------------------------------------------------------

def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    root.mkdir(parents=True)
    shutil.copytree(REPO / PKG, root / PKG, ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    # text/interleave_test.odin imports "../paths", so the sibling must resolve inside the copy too.
    for name in ("bridge", "ime", "metal", "paths", "text", "ui", "window", "vendor", "scripts", "lean-odin"):
        if (REPO / name).exists():
            (root / name).symlink_to(REPO / name)
    return root


def apply_once(root, rel, old, new):
    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {rel} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def copy_files(root):
    return {str(p.relative_to(root)): sha256(p) for p in (root / PKG).rglob("*") if p.is_file()}


def control(h, case, oracle, tests, edits, needle_file, baseline):
    """The unchanged copy passes first with the same flags and selection; then exactly one matched edit
    is applied and the very same selection must fail inside the test (not a build error, crash or
    timeout), with a diagnostic from the named test source."""
    base_root, base_binary = baseline
    root = mutation_copy(h, case)
    if copy_files(root) != copy_files(base_root):
        raise Gate(f"control {case}: the copy differs from the baseline copy")
    pkg = root / PKG
    names = [f"{PKG_NAME}.{t}" for t in tests]
    env = test_env(h, oracle)
    check_test_log(h.tests(f"control-{case}-baseline", base_binary, names, env=env), len(tests),
                   f"control-{case}-baseline")
    for rel, old, new in edits:
        apply_once(root, rel, old, new)
    # The mutant is built separately, so a build error is never mistaken for a detected control.
    mutant = build_tests(h, f"control-{case}-build-mutant", "debug", pkg, h.evidence / "bin" / f"control-{case}")
    log = h.tests(f"control-{case}-mutant", mutant, names, env=env, expect_fail=True)
    if needle_file not in log:
        raise Gate(f"control {case}: no diagnostic from {needle_file}")
    if re.search(r"(?i)segmentation|illegal instruction|fatal|panic", log):
        raise Gate(f"control {case}: crash instead of a test diagnostic")
    return case


def gate_controls(h, oracle, traces):
    d = "scene_paint/decide.odin"
    p = "scene_paint/paint.odin"
    n = "scene_paint/native.odin"
    base_root = mutation_copy(h, "baseline")
    baseline = base_root, build_tests(h, "control-build-baseline", "debug", base_root / PKG,
                                      h.evidence / "bin" / "control-baseline")
    cases = []

    def mutant(name, tests, edits, needle_file):
        cases.append((name, tests, edits, needle_file))

    mutant("layout-guard", ["oracle_layout"],
            [(d, "if o4 || o5 || staging > STAGING_LIMIT {", "if o4 || o5 {")], "contract_test.odin")
    mutant("admit-stale", ["oracle_generation", "stale_generation_rejected"],
            [(d, "if requested < published {", "if requested + 1 < published {")], "_test.odin")
    mutant("publish-on-failed-resize", ["lifecycle_resize_failure_preserves_publication"],
            [(n, "\tpublished := false\n", "\tst.pixel_w, st.pixel_h = req.pw, req.ph\n\tpublished := false\n")],
            "lifecycle_test.odin")
    mutant("widen-fractional-clip", ["oracle_clip", "pixels_clip_fractional_edges"],
            [(d, "out = metal.Rect{x0, y0, x1 - x0, y1 - y0}", "out = metal.Rect{x0 - 0.25, y0, x1 - x0 + 0.25, y1 - y0}")],
            "_test.odin")
    mutant("omit-label", ["pixels_labels_pairs_1x"],
            [(p, "\t\tif res != .Ok {\n\t\t\tcontinue\n\t\t}", "\t\tif res != .Ok || i == 0 {\n\t\t\tcontinue\n\t\t}")],
            "pixels_test.odin")
    mutant("reverse-labels", ["pixels_label_order"],
            [(p, "\t\tn += 1\n\t}\n\treturn n\n}",
              "\t\tn += 1\n\t}\n\tfor a, b := 0, n - 1; a < b; a, b = a + 1, b - 1 {\n"
              "\t\tst.draws[a], st.draws[b] = st.draws[b], st.draws[a]\n\t}\n\treturn n\n}")],
            "pixels_test.odin")
    mutant("bypass-cache-key", ["cache_key_tint_change_misses"],
            [(p, "a.size == b.size && a.tint == b.tint && a.scale == b.scale", "a.size == b.size && a.scale == b.scale"),
             # key_equal is guarded by the hash, so the tint must leave the hash too for the mutant to alias.
             (p, "\tfor c in k.tint {\n\t\th = mix(h, u64(transmute(u32)c))\n\t}\n", "")],
            "lifecycle_test.odin")
    mutant("leak-owned-allocation", ["leak_no_residue_after_destroy"],
            [(p, "\tdelete(s.key.text, st.allocator)\n", "")], "lifecycle_test.odin")

    jobs = [(c[0], lambda c=c: control(h, c[0], oracle, c[1], c[2], c[3], baseline)) for c in cases]
    jobs += [("theorem", lambda: control_theorem(h)), ("itf-expectation", lambda: control_itf(h, traces)),
             ("missing-oracle-row", lambda: control_oracle_row(h, oracle))]
    h.coverage["controls"] = check_runner.parallel(jobs, width=WIDTH)
    if len(h.coverage["controls"]) != 11:
        raise Gate(f"expected 11 negative controls, ran {h.coverage['controls']}")


def control_theorem(h):
    # Break a theorem: a private copy whose first theorem statement is falsified must not prove.
    ldir = h.evidence / "mut" / "theorem"
    (ldir / PKG).mkdir(parents=True)
    src = (REPO / PKG / "Contract.lean").read_text()
    # The header line itself ends the statement with `:= by`, so the captured name is the very
    # theorem whose proof the mutation breaks (never a name from an earlier, unrelated theorem).
    m = re.search(r"^theorem (\w+)\b[^\n]*:= by\n", src, re.M)
    if not m:
        raise Gate("control theorem: no theorem found to break")
    h.notes["broken_theorem"] = m.group(1)
    clean = ldir / PKG / "Contract.lean"
    clean.write_text(src)
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(ldir / "olean"), LEAN_PATH=str(ldir / "olean"))
    (ldir / "olean").mkdir()
    h.run("control-theorem-baseline", [".raven/raven", "lean", "prove", clean], env=env)
    broken = src.replace(m.group(0), m.group(0).replace(":= by\n", ":= by\n  exact (by decide : False).elim\n", 1), 1)
    if broken == src:
        raise Gate("control theorem: edit did not apply")
    clean.write_text(broken)
    out = h.run("control-theorem-mutant", [".raven/raven", "lean", "prove", clean], env=env, expect_fail=True)
    if not re.search(r"(?i)error|failed|unsolved|type mismatch", out):
        raise Gate("control theorem: the broken proof did not report a proof error")
    return "theorem"


def control_itf(h, traces):
    # Corrupt one expectation in a valid ITF trace; the unchanged copy replays first.
    directed = traces["directed"][0]
    base = next(q for q in directed if q.endswith(f"{BASE_TRACE}.itf.json"))
    cdir = h.evidence / "mut" / "itf-expectation"
    cdir.mkdir()
    shutil.copy(base, cdir / "unchanged.itf.json")
    exe = h.notes["replay_exe"]["debug"]
    h.run("control-itf-baseline", [exe, cdir / "unchanged.itf.json"])
    data = json.loads(Path(base).read_text())
    changed = False
    for state in reversed(data["states"]):
        for key in ("hits", "gen", "misses", "submitted"):
            if key in state:
                v = state[key]
                if isinstance(v, dict) and "#bigint" in v:
                    v["#bigint"] = str(int(v["#bigint"]) + 1)
                elif isinstance(v, int):
                    state[key] = v + 1
                else:
                    continue
                changed = True
                break
        if changed:
            break
    if not changed:
        raise Gate("control itf-expectation: no numeric expectation found to corrupt")
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    h.run("control-itf-mutant", [exe, cdir / "mutated.itf.json"], expect_fail=True)
    return "itf-expectation"


def control_oracle_row(h, oracle):
    # Delete one oracle row: the isolated oracle test fails naming the missing key.
    odir = h.evidence / "mut" / "missing-oracle-row"
    odir.mkdir()
    lines = Path(oracle).read_text().splitlines(keepends=True)
    keep = lines[:]
    idx = next((i for i, ln in enumerate(lines) if ln.startswith("ROW layout ")), None)
    if idx is None:
        raise Gate("control missing-oracle-row: no layout row")
    del keep[idx]
    corrupted = odir / "oracle.txt"
    corrupted.write_text("".join(keep))
    names = [f"{PKG_NAME}.oracle_layout"]
    binary = build_tests(h, "control-oracle-build", "debug")
    check_test_log(h.tests("control-oracle-baseline", binary, names, env=test_env(h, oracle)), 1,
                   "control-oracle-baseline")
    log = h.tests("control-oracle-mutant", binary, names, env=test_env(h, corrupted), expect_fail=True)
    if "missing oracle key" not in log:
        raise Gate("control missing-oracle-row: missing oracle key not reported")
    return "missing-oracle-row"


def headless(h):
    """Everything that needs no window: the default of `mise run test:scene-paint`."""
    oracle, traces, _ = check_runner.parallel(
        [("proof", lambda: gate_proof(h)), ("quint", lambda: gate_quint(h)), ("builds", lambda: gate_builds(h))],
        width=WIDTH)
    gate_tests_and_replay(h, oracle, traces)  # the unmodified baseline must pass first
    gate_setup_tests(h)
    h.run("background-smoke-contract", [sys.executable, "-B", f"{PKG}/test_background_smoke.py"], timeout=1800)
    gate_bench(h)
    gate_controls(h, oracle, traces)


def main(argv=()):
    if list(argv) not in ([], ["--smoke"]):
        print("usage: check.py [--smoke]", file=sys.stderr)
        return 2
    smoke_only = list(argv) == ["--smoke"]
    h = None
    ok, error, exit_status = False, None, None
    try:
        h = Harness(SMOKE_INDEX if smoke_only else LOG_INDEX)
        print(f"evidence: {h.evidence}", flush=True)
        print(f"log index: {h.index}", flush=True)
        pinned = {rel: sha256(REPO / rel) for rel in sorted(
            str(p.relative_to(REPO)) for p in (REPO / PKG).rglob("*")
            if p.is_file() and p.suffix in (".odin", ".metal", ".lean", ".qnt", ".py", ".json", ".c"))}
        gate_tools(h)
        check_hygiene(h)
        odin_root(h)
        if smoke_only:
            # The supervisor contract belongs to the headless lane, which the smoke task runs first.
            gate_smoke(h)
        else:
            headless(h)
        for rel, digest in pinned.items():
            if sha256(REPO / rel) != digest:
                raise Gate(f"{rel} changed while the gate ran (controls must stay in private copies)")
        h.coverage["pinned_sources"] = len(pinned)
        for key in () if smoke_only else ("device_memory_architecture", "unexercised_hardware_paths", "machine"):
            if not h.notes.get(key):
                raise Gate(f"missing evidence: {key} was not recorded in the manifest")
        ok = True
    except KeyboardInterrupt:
        exit_status, error = 130, "interrupted by SIGINT"
    except SystemExit as e:
        exit_status = e.code if type(e.code) is int else 1
        error = f"interrupted (exit {exit_status})"
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            h.finish(ok, error, exit_status)
            print(f"evidence: {h.evidence}")
            print(f"manifest: {h.manifest}")
    print("PASS" if ok else "FAIL")
    return exit_status if exit_status is not None else (0 if ok else 1)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
