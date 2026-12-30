#!/usr/bin/env python3
"""Fail-closed verification gate for the pasteboard package.

Run from the repository root:

    mise exec -- python3 -B pasteboard/check.py

Every executable test is built from a disposable staged copy under
`pasteboard.<unique>/stage/` under Raven home so that the user's general pasteboard cannot be
selected (see pasteboard/design.md, "Native acceptance and isolation"). Evidence (logs,
binaries, Lean output, ITF traces, manifest.json) stays in that evidence directory, whose
absolute path is printed at the start and again on exit, including on failure.
Scratch space lives under `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*` and only that run
directory is removed on exit. Nothing here writes to git or edits build files.
"""

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.append(str(REPO / "scripts"))
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODES = check_modes.modes()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
TEST_DEFINES = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_CLIPBOARD=false",
]
UNIT_TESTS = 10
CASE_NAMES = [
    "absent", "ownership_churn", "empty_and_values", "oracle_interop", "png", "mutation_independence", "lifetime",
    "allocation", "read_balance", "invalid_and_caps", "thread_rejection", "failed_publication",
    "classifier_probes", "nil_board",
]
LENGTHS = [0, 1, 16777215, 16777216, 16777217, 2**63 - 1, 2**63, 2**64 - 1]
CAP = 1 << 24
# The measured rows of the native fixture, written from the read and write contracts, not from
# Bounds.lean: (step, acquired, freed, transferred) per read case, and per publication step
# (err, cleared, published, contents, other type).
BALANCE_ROWS = [(0, 1, 0, 1), (1, 0, 0, 0), (2, 0, 0, 0), (5, 0, 0, 0), (5, 0, 0, 0), (5, 1, 1, 0), (6, 1, 1, 0)]
PUBLISH_ROWS = [(2, 0, 0, 1, 1), (5, 1, 0, 0, 0), (0, 1, 1, 3, 0)]
BALANCE_COLUMNS = ("step", "acq", "freed", "trans")
PUBLISH_COLUMNS = ("err", "cleared", "published", "contents", "other")
MEASURED = ("balance", "publish")
DIRECTED_SEED = 1
RANDOM_SEED = 12345
RANDOM_TRACES = 60
RANDOM_STEPS = 40
DIRECTED_STEPS = 20

# Stage layout.
FILES = [
    "pasteboard/pasteboard.odin",
    "pasteboard/pasteboard_test.odin",
    "pasteboard/consumer/main.odin",
    "pasteboard/native/main.odin",
    "pasteboard/compare/main.odin",
    "pasteboard/replay/main.odin",
]
TEMPLATES = {
    "pasteboard/fixture_stage.odin": "pasteboard/fixture/probe.odin.tmpl",
    "pasteboard/consumer/fixture_stage.odin": "pasteboard/fixture/consumer.odin.tmpl",
}
LINKS = ["text", "metal", "paths", "ime", "vendor/raven/quint-odin"]

ACQ_OLD = "\treturn (^NS.Object)(AK.Pasteboard.generalPasteboard())\n"
ACQ_NEW = "\treturn fixture_lookup()\n"
SET_OLD = '\treturn intrinsics.objc_send(bool, board, "setData:forType:", data, type)\n'
SET_NEW = "\tif fixture_take_suppress() {\n\t\treturn false\n\t}\n" + SET_OLD
MAIN_OLD = "main :: proc() {\n\tos.exit(0 if exercise() else 1)\n}\n"
MAIN_NEW = "main :: proc() {\n\tos.exit(fixture_main(exercise))\n}\n"
STANDARD_EDITS = {
    "pasteboard/pasteboard.odin": [(ACQ_OLD, ACQ_NEW), (SET_OLD, SET_NEW)],
    "pasteboard/consumer/main.odin": [(MAIN_OLD, MAIN_NEW)],
}

# Reviewed direct imports per source file.
IMPORTS = {
    "pasteboard/pasteboard.odin": {
        "base:intrinsics", "base:runtime", "core:c", "core:sys/darwin/Foundation",
        "vendor:darwin/AppKit", "../text",
    },
    "pasteboard/pasteboard_test.odin": {"base:runtime", "core:testing", "core:thread", "../text"},
    "pasteboard/consumer/main.odin": {"core:fmt", "core:os", "core:thread", ".."},
    "pasteboard/native/main.odin": {
        "base:intrinsics", "base:runtime", "core:fmt", "core:mem", "core:os", "core:strings",
        "core:thread", "core:c", "core:sys/darwin/Foundation", "../../ime", "../../text", "..",
    },
    "pasteboard/compare/main.odin": {"core:fmt", "core:mem", "core:os", ".."},
    "pasteboard/replay/main.odin": {
        "base:intrinsics", "base:runtime", "core:fmt", "core:mem", "core:os",
        "core:sys/darwin/Foundation", "../../vendor/raven/quint-odin", "..",
    },
    "pasteboard/fixture/probe.odin.tmpl": {"base:intrinsics", "core:c", "core:sys/darwin/Foundation"},
    "pasteboard/fixture/consumer.odin.tmpl": {
        "base:intrinsics", "core:fmt", "core:mem", "core:sys/darwin/Foundation", "..",
    },
}
FORBIDDEN_PRODUCTION = ("ime", "vendor/raven", "window", "bridge", "ui", "paths")
ALLOWED_LIB_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Harness:
    def __init__(self):
        self.started = time.time()
        os.chdir(REPO)
        # Raven resolves Lean through mise (vendor/raven/cli/lean.odin use_mise_lean). A bare `lean` on
        # PATH may be an elan shim without a toolchain, so put the pinned mise toolchain first.
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                os.environ["PATH"] = raven_output.lean_path(os.environ)["PATH"]
        for tool in ("odin", "quint", "lean", "otool"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        scratch_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not scratch_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("pasteboard.")
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp))
        for sub in ("logs", "bin", "stages", "lean", "quint", "neg"):
            (self.evidence / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0

    # ---- command runner ------------------------------------------------------------
    def run(self, name, argv, mode=None, seed=None, expect_fail=False, env=None, timeout=3600):
        self.counter += 1
        log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        try:
            done = subprocess.run(
                argv, cwd=REPO, env=env or self.env, capture_output=True, timeout=timeout
            )
            rc, out = done.returncode, (done.stdout + done.stderr).decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            rc, out = 124, f"timeout after {timeout}s\n"
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + "\n")
            f.write(out)
            f.write(f"\n--- EXIT {rc} ---\n")
        record = {"name": name, "argv": argv, "mode": mode, "seed": seed, "log": str(log),
                  "exit": rc, "expected_failure": expect_fail}
        self.commands.append(record)
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc}, log {log}")
        if not log.read_text().rstrip().endswith(f"--- EXIT {rc} ---"):
            raise Gate(f"{name}: incomplete log {log}")
        return out

    def finish(self, ok, error):
        manifest = {
            "overall_exit": 0 if ok else 1,
            "error": error,
            "started": self.started,
            "evidence": str(self.evidence),
            "coverage": self.coverage,
            "notes": self.notes,
            "commands": self.commands,
        }
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


# ---- source hygiene -----------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def check_hygiene(h):
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
    for rel in ("pasteboard/pasteboard.odin", "pasteboard/pasteboard_test.odin", "pasteboard/consumer/main.odin"):
        text = (REPO / rel).read_text()
        for bad in FORBIDDEN_PRODUCTION:
            if re.search(r'import\s+(?:\w+\s+)?"[^"]*(?:/|:|^)' + re.escape(bad) + r'["/]', text):
                raise Gate(f"{rel}: forbidden import {bad}")
    prod = (REPO / "pasteboard/pasteboard.odin").read_text()
    if prod.count("generalPasteboard") != 1 or ACQ_OLD not in prod:
        raise Gate("the sole general-board lookup must be exactly the reviewed acquire_board body")
    public = []
    lines = prod.split("\n")
    for i, line in enumerate(lines):
        m = re.match(r"^([A-Za-z_]\w*)\s*::", line)
        if m and not (i > 0 and lines[i - 1].strip().startswith("@(private")):
            public.append(m.group(1))
    if sorted(public) != ["Error", "read_text", "write_png", "write_text"]:
        raise Gate(f"public surface must be Error, read_text, write_png, write_text; found {public}")
    # No source under pasteboard/ may name the user's board other than the one reviewed
    # lookup, and no source may ask for a named (non-unique) board.
    for path in sorted((REPO / "pasteboard").rglob("*")):
        if path.suffix not in (".odin", ".tmpl") or not path.is_file():
            continue
        body = path.read_text()
        rel = path.relative_to(REPO)
        if str(rel) != "pasteboard/pasteboard.odin" and "generalPasteboard" in body:
            raise Gate(f"{rel}: names the general pasteboard")
        for token in ("NSPasteboardNameGeneral", "pasteboardWithName"):
            if token in body:
                raise Gate(f"{rel}: selects a named board via {token}")
    # The unit gate's expected count is derived from the source, not only hand-written.
    declared = len(re.findall(r"^@\(test\)", (REPO / "pasteboard/pasteboard_test.odin").read_text(), re.M))
    if declared != UNIT_TESTS:
        raise Gate(f"pasteboard_test.odin declares {declared} tests but check.py expects {UNIT_TESTS}")
    # Every native case named by check.py is run by native/main.odin, in order.
    native = (REPO / "pasteboard/native/main.odin").read_text()
    ran = re.findall(r'^\s*run_case\("(\w+)"', native, re.M) + re.findall(r"^\s*ctx\.current = \"(\w+)\"", native, re.M)
    if ran != CASE_NAMES:
        raise Gate(f"native cases {ran} differ from the expected list {CASE_NAMES}")
    lean = (REPO / "pasteboard/Bounds.lean").read_text()
    if re.search(r"\b(sorry|axiom|admit)\b", re.sub(r"/-.*?-/", "", lean, flags=re.S)):
        raise Gate("Bounds.lean contains sorry, axiom or admit")
    # The read-ownership obligations from review must stay proved: fail closed if a named
    # theorem disappears or is renamed.
    for theorem in (
        "read_balance",
        "read_transfer_iff",
        "read_no_allocation_before_alloc",
        "read_missing_allocator_no_allocation",
        "read_rejected_block_freed",
        "read_short_block_freed_once",
        "read_invalid_after_copy_freed_once",
        "read_acquired_rejection_is_one_free",
    ):
        if not re.search(rf"^theorem {theorem}\b", lean, re.M):
            raise Gate(f"Bounds.lean no longer proves {theorem}")
    if "= 3 ∨" not in lean.split("theorem read_no_allocation_before_alloc", 1)[1].split("theorem", 1)[0] and \
            ".step = 3" not in lean.split("theorem read_no_allocation_before_alloc", 1)[1].split("theorem", 1)[0]:
        raise Gate("read_no_allocation_before_alloc must cover step 3 (native failure)")
    # The nil-types fallback must keep its classifier and the production caller.
    prod = (REPO / "pasteboard/pasteboard.odin").read_text()
    if "classify_meta(" not in prod.split("observe_meta", 1)[1]:
        raise Gate("observe_meta must delegate to classify_meta")
    # text may reach paths only through its interleave test.
    for f in sorted((REPO / "text").glob("*.odin")):
        if re.search(r'import\s+(?:\w+\s+)?"[^"]*paths"', f.read_text()) and f.name != "interleave_test.odin":
            raise Gate(f"text/{f.name} imports paths")
    check_static_ownership(prod)
    h.coverage["reviewed_import_files"] = len(IMPORTS)


def proc_span(src, start, end):
    """Text from the first `start` to the next `end` after it; both must exist."""
    i = src.find(start)
    j = src.find(end, i + len(start)) if i >= 0 else -1
    if i < 0 or j < 0:
        raise Gate(f"ownership audit: cannot delimit {start!r}")
    return src[i:j]


def check_static_ownership(prod):
    """Independent source-level audit of the ownership and ordering invariants.

    This does not replace the native churn case; it pins the structure that case relies
    on: every owned object has a paired deferred release, each public call owns exactly
    one autorelease pool opened after the thread check and before any native object, the
    validation precedes the only clear, and no state or implicit allocator exists.
    """
    src = "\n".join(re.sub(r"//.*", "", line) for line in prod.split("\n"))
    if re.search(r"\bcontext\.", src):
        raise Gate("ownership audit: production must use only the explicit allocator, not `context.`")
    stateful = [ln for ln in src.split("\n") if re.match(r"^[A-Za-z_]\w*\s*:(?!:)", ln)]
    if stateful:
        raise Gate(f"ownership audit: package-level mutable state {stateful}")
    pairs = (
        ("make_type(", "defer release(typ)", 2),
        ("make_data(value)", "defer release(data)", 1),
        ('"retain"', "defer release(nsdata)", 1),
    )
    for created, released, want in pairs:
        if src.count(created) != want or src.count(released) != want:
            raise Gate(f"ownership audit: {created!r} x{src.count(created)} vs {released!r} x{src.count(released)}, want {want}")
    if src.count("scoped_autoreleasepool()") != 2 or src.count("clearContents") != 1:
        raise Gate("ownership audit: expected exactly two pools and one clear")
    reader = proc_span(src, "read_text :: proc(", "write_text :: proc(")
    writer = proc_span(src, "write_text :: proc(", "@(private)\nUTF8_TYPE")
    for name, body, order in (
        ("read_text", reader, ["pthread_main_np()", "scoped_autoreleasepool()", "acquire_board()", "read_from("]),
        ("write_payload", writer, ["write_payload(value,false)", "write_payload(string(bytes),true)",
                                "pthread_main_np()", "cap_ok(", "png_framed(value)", "utf8_strict_valid(", "scoped_autoreleasepool()",
                                "acquire_board()", 'make_type("public.png" if png else UTF8_TYPE)', "make_data(", "clear_permitted(", "clearContents",
                                "pb_set_data("]),
    ):
        at = [body.find(token) for token in order]
        if -1 in at or at != sorted(at):
            raise Gate(f"ownership audit: {name} order differs from the reviewed sequence: {dict(zip(order, at))}")
    # Native objects are released before the pool drains: the releases are `defer`red inside
    # the procedures that own the pool, so they run first (Odin defers run in reverse order).
    for body in (reader, writer):
        if body.count("scoped_autoreleasepool()") != 1:
            raise Gate("ownership audit: each public procedure owns exactly one pool")


# ---- staging ---------------------------------------------------------------------------

class Stage:
    def __init__(self, root, edits):
        self.root = root  # evidence/stages/<name>/stage
        self.pkg = root / "pasteboard"
        self.edits = edits  # list of (relfile, old, new) in application order, including mutants


def build_stage(h, name, mutation=None):
    root = h.evidence / "stages" / name / "stage"
    edits = {rel: list(e) for rel, e in STANDARD_EDITS.items()}
    if mutation:
        rel, old, new = mutation
        edits.setdefault(rel, []).append((old, new))
    for rel in FILES:
        text = (REPO / rel).read_text()
        for old, new in edits.get(rel, []):
            if text.count(old) != 1:
                raise Gate(f"{name}: {rel}: reviewed span must match exactly once: {old!r}")
            text = text.replace(old, new, 1)
        dest = root / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(text.encode())
    for dest_rel, tmpl in TEMPLATES.items():
        dest = root / dest_rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(REPO / tmpl, dest)
    for link in LINKS:
        dest = root / link
        dest.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(REPO / link, dest)
    stage = Stage(root, edits)
    verify_stage(stage, name)
    return stage


def verify_stage(stage, name):
    expected_files = set(FILES) | set(TEMPLATES)
    expected_links = set(LINKS)
    files, links = set(), set()
    for dirpath, dirnames, filenames in os.walk(stage.root):
        for entry in list(dirnames) + filenames:
            full = Path(dirpath) / entry
            rel = str(full.relative_to(stage.root))
            if full.is_symlink():
                links.add(rel)
            elif full.is_file():
                files.add(rel)
    if files != expected_files:
        raise Gate(f"{name}: staged files differ: extra {sorted(files - expected_files)} missing {sorted(expected_files - files)}")
    if links != expected_links:
        raise Gate(f"{name}: staged links differ: {sorted(links ^ expected_links)}")
    for link in LINKS:
        full = stage.root / link
        target = Path(os.readlink(full))
        if target != REPO / link or not full.is_dir() or Path(os.path.realpath(full)) != Path(os.path.realpath(REPO / link)):
            raise Gate(f"{name}: link {link} does not point at the canonical checkout directory")
    for rel in FILES:
        text = (stage.root / rel).read_text()
        for old, new in reversed(stage.edits.get(rel, [])):
            if text.count(new) < 1:
                raise Gate(f"{name}: {rel}: replacement vanished")
            text = text.replace(new, old, 1)
        if text.encode() != (REPO / rel).read_bytes():
            raise Gate(f"{name}: {rel}: not byte-identical after restoring the recorded edits")
    for dest_rel, tmpl in TEMPLATES.items():
        if (stage.root / dest_rel).read_bytes() != (REPO / tmpl).read_bytes():
            raise Gate(f"{name}: {dest_rel} differs from its template")
    for dirpath, _dirs, filenames in os.walk(stage.root, followlinks=True):
        for fn in filenames:
            p = Path(dirpath) / fn
            try:
                if p.stat().st_size < 64 * 1024 * 1024 and b"generalPasteboard" in p.read_bytes():
                    raise Gate(f"{name}: generalPasteboard selector present in staged tree: {p}")
            except OSError:
                continue


# ---- compiler source lists and native dependencies ---------------------------------

def check_sources(depfile, entry_rel, stage, extras, label):
    if not Path(depfile).is_file():
        raise Gate(f"{label}: no dependency export {depfile}")
    sources = json.loads(Path(depfile).read_text())["source_files"]
    repo_real = Path(os.path.realpath(REPO))
    stage_real = Path(os.path.realpath(stage.root)) if stage else None
    original_pkg = repo_real / "pasteboard"
    dirs, mapped = set(), set()
    for src in sources:
        real = Path(os.path.realpath(src))
        if stage_real and real.is_relative_to(stage_real):
            rel = real.relative_to(stage_real)
        elif real.is_relative_to(repo_real):
            if stage_real and real.is_relative_to(original_pkg):
                raise Gate(f"{label}: compiled a source from the original package: {real}")
            rel = real.relative_to(repo_real)
            if str(rel).startswith(".raven/"):
                raise Gate(f"{label}: unexpected evidence source {rel}")
        else:
            continue  # toolchain sources
        dirs.add(str(rel.parent))
        mapped.add(str(rel))
    allowed = {"pasteboard", entry_rel, "text", "metal"} | set(extras)
    if "paths" in dirs:
        if "text/interleave_test.odin" not in mapped:
            raise Gate(f"{label}: paths compiled without text/interleave_test.odin")
        allowed.add("paths")
    if not dirs <= allowed or entry_rel not in dirs or "text" not in dirs:
        raise Gate(f"{label}: local source dirs {sorted(dirs)} outside allowed {sorted(allowed)}")
    for forbidden in ("window", "bridge", "ui"):
        if forbidden in dirs:
            raise Gate(f"{label}: forbidden dependency {forbidden}")
    if "ime" in dirs and "ime" not in extras:
        raise Gate(f"{label}: ime is allowed only in the native harness")
    return sorted(dirs)


def check_otool(h, binary, label):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(ALLOWED_LIB_PREFIXES)]
    if not libs or bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    frameworks = sorted({lib for lib in libs if lib.startswith("/System/Library/Frameworks/")})
    h.notes.setdefault("system_frameworks", {})[label] = frameworks
    return libs


def odin_build(h, name, pkg, mode, out, stage, entry_rel, extras=(), obj=False, test=False, vet_packages=None):
    out = Path(out)
    dep = out.with_suffix(".deps.json")
    for stale in (out, dep):
        if stale.exists():
            stale.unlink()
    cmd = ["odin", "test" if test else "build", pkg, "-vet", f"-o:{mode}"]
    if vet_packages:
        cmd.append(f"-vet-packages:{vet_packages}")
    if test:
        cmd += TEST_DEFINES
    if obj:
        cmd += ["-build-mode:obj", "-no-entry-point"]
    cmd += [f"-out:{out}", "-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    log = h.run(name, cmd, mode=mode)
    if not obj and not test and (not out.is_file() or out.stat().st_mtime < h.started):
        raise Gate(f"{name}: stale or missing output {out}")
    dirs = check_sources(dep, entry_rel, stage, extras, name)
    h.notes.setdefault("source_dirs", {})[name] = dirs
    return log


# ---- Lean / Odin table comparison --------------------------------------------------

def expected_keys():
    keys = set()
    for n in LENGTHS:
        keys.add(("cap", f"n={n}"))
    for mask in range(64):
        f = [(mask >> i) & 1 for i in range(6)]
        keys.add(("gate", f"main={f[0]} bounded={f[1]} valid={f[2]} board={f[3]} type={f[4]} data={f[5]}"))
    for main in (0, 1):
        for n in LENGTHS:
            for v in (0, 1):
                for bo in (0, 1):
                    for ty in (0, 1):
                        for dt in (0, 1):
                            keys.add(("write", f"main={main} n={n} valid={v} board={bo} type={ty} data={dt}"))
    for meta in range(3):
        for dn in (0, 1):
            for n in LENGTHS:
                for bn in (0, 1):
                    for hp in (0, 1):
                        for al in range(4):
                            for v in (0, 1):
                                keys.add(("classify_read", f"meta={meta} dnil={dn} n={n} bnil={bn} proc={hp} alloc={al} valid={v}"))
    keys |= measured_keys()
    return keys


def measured_keys():
    return ({("balance", f"case={i}") for i in range(len(BALANCE_ROWS))}
            | {("publish", f"step={i}") for i in range(len(PUBLISH_ROWS))})


def parse_rows(text, label):
    rows = {}
    for line in text.splitlines():
        if not line.startswith("ROW "):
            continue
        m = re.fullmatch(r"ROW (\w+) (.*?) \| (.*)", line)
        if not m:
            raise Gate(f"{label}: malformed row {line!r}")
        key = (m.group(1), m.group(2))
        vals = {}
        for item in m.group(3).split():
            k, _, v = item.partition("=")
            if not v.isdigit():
                raise Gate(f"{label}: malformed value in {line!r}")
            vals[k] = int(v)
        if key in rows:
            raise Gate(f"{label}: duplicate row {key}")
        rows[key] = vals
    return rows


STEP_ERR = {0: 0, 1: 0, 2: 0, 3: 5, 4: 3, 5: 4, 6: 2}


def read_model(kv):
    """Independent reference for one read row: (step, acquired, freed, transferred).

    Written from the documented read contract (design.md and the `read_text` comment), not
    from Bounds.lean or the classifiers, so a shared mistake in those two cannot hide.
    Steps: 0 Go, 1 Absent, 2 Empty, 3 Native, 4 Too_Large, 5 Allocation, 6 Invalid_UTF8.
    """
    meta, n, alloc = int(kv["meta"]), int(kv["n"]), int(kv["alloc"])
    if meta == 0:
        return (3, 0, 0, 0)  # metadata unavailable
    if meta == 1:
        return (1, 0, 0, 0)  # the type is not advertised: absent
    if int(kv["dnil"]):
        return (3, 0, 0, 0)  # advertised but no data object
    if n > CAP:
        return (4, 0, 0, 0)  # too large, nothing allocated
    if n == 0:
        return (2, 0, 0, 0)  # present and empty, nothing allocated
    if int(kv["bnil"]):
        return (3, 0, 0, 0)  # nonempty length with no bytes
    if not int(kv["proc"]):
        return (5, 0, 0, 0)  # no allocator procedure: nothing to allocate with
    if alloc in (1, 2):
        return (5, 0, 0, 0)  # allocator error, or a nil block without an error
    if alloc == 3:
        return (5, 1, 1, 0)  # short block: freed locally with its own length
    if int(kv["valid"]):
        return (0, 1, 0, 1)  # success: the one block is transferred
    return (6, 1, 1, 0)  # invalid after the copy: freed locally


def check_table_shape(rows, label, measured=True):
    """`measured` is false for the classifier table of the compare driver."""
    keys = expected_keys() if measured else expected_keys() - measured_keys()
    got = set(rows)
    if got != keys:
        raise Gate(f"{label}: row keys differ: missing {len(keys - got)}, extra {len(got - keys)}")
    # Independent expectations for the simple families.
    for (kind, key), vals in rows.items():
        kv = dict(item.split("=") for item in key.split())
        if kind == "cap":
            n = int(kv["n"])
            want = {"ok": int(n <= CAP), "signed": int(n < 2**63), "last": int(n <= CAP and n + 1 < 2**63)}
            if vals != want:
                raise Gate(f"{label}: cap row {key}: {vals} != {want}")
        elif kind == "gate":
            want = {"clear": int(all(int(v) for v in kv.values()))}
            if vals != want:
                raise Gate(f"{label}: gate row {key}: {vals} != {want}")
        elif kind == "write":
            n = int(kv["n"])
            if not int(kv["main"]):
                err = 1
            elif n > CAP:
                err = 3
            elif not int(kv["valid"]):
                err = 2
            elif not (int(kv["board"]) and int(kv["type"]) and int(kv["data"])):
                err = 5
            else:
                err = 0
            want = {"err": err, "clear": int(err == 0)}
            if vals != want:
                raise Gate(f"{label}: write row {key}: {vals} != {want}")
        elif kind == "balance":
            want = dict(zip(BALANCE_COLUMNS, BALANCE_ROWS[int(kv["case"])]))
            if vals != want:
                raise Gate(f"{label}: balance row {key}: {vals} != {want}")
        elif kind == "publish":
            want = dict(zip(PUBLISH_COLUMNS, PUBLISH_ROWS[int(kv["step"])]))
            if vals != want:
                raise Gate(f"{label}: publish row {key}: {vals} != {want}")
        elif kind == "classify_read":
            if vals["acq"] != vals["freed"] + vals["trans"] or vals["trans"] != int(vals["step"] == 0):
                raise Gate(f"{label}: read row {key} violates ownership balance: {vals}")
            want = read_model(kv)
            got = (vals["step"], vals["acq"], vals["freed"], vals["trans"])
            if got != want:
                raise Gate(f"{label}: read row {key}: {got} != independent model {want}")


def compare_measured(lean_rows, native_rows, label):
    """The measured rows of one native run that differ from the Lean rows. Every measured row
    must be present."""
    want = {k: v for k, v in lean_rows.items() if k[0] in MEASURED}
    if set(native_rows) != set(want):
        raise Gate(f"{label}: measured row keys {sorted(native_rows)} differ from {sorted(want)}")
    return [(key, value, native_rows[key]) for key, value in want.items() if native_rows[key] != value]


def compare_tables(lean_rows, odin_rows, label):
    problems = []
    for key, lv in lean_rows.items():
        if key[0] in MEASURED:
            continue
        ov = odin_rows[key]
        if key[0] == "classify_read":
            step = ov["step"]
            if ov.get("err") != STEP_ERR[step] or ov.get("present") != int(step in (0, 2)):
                problems.append((key, "derived", ov))
            ov = {k: ov[k] for k in ("step", "acq", "freed", "trans")}
        if ov != lv:
            problems.append((key, lv, ov))
    return problems


# ---- ITF traces ----------------------------------------------------------------------

def itf_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


def load_trace(path):
    states = json.loads(Path(path).read_text())["states"]
    out = []
    for s in states:
        row = {"op": s["op"]}
        for k in ("arg", "cur", "pcur", "res", "rpres", "rdata", "pc"):
            row[k] = itf_int(s[k])
        out.append(row)
    return out


def check_traces(files, directed):
    total = 0
    ops = set()
    seen = set()
    for f in files:
        t = load_trace(f)
        total += len(t)
        if len(t) < 2 or t[0]["op"] != "init" or any(s["op"] == "init" for s in t[1:]):
            raise Gate(f"{f}: malformed trace")
        if t[0]["cur"] != 0:
            raise Gate(f"{f}: invalid initial state")
        failed_publication = False
        for prev, s in zip(t, t[1:]):
            ops.add(s["op"])
            if s["pcur"] != prev["cur"]:
                raise Gate(f"{f}: pcur does not follow the previous state")
            if s["op"] == "read":
                seen.add("read_absent" if s["rpres"] == 0 else "read_empty" if s["rdata"] == 1 else "read_value")
            if s["op"] == "write_bad":
                seen.add(f"write_bad{s['arg']}")
            if s["op"] == "write_fail":
                seen.add("write_fail")
                failed_publication = True
                if s["cur"] != 0:
                    raise Gate(f"{f}: failed publication left contents")
            if s["op"] == "read_fail":
                seen.add("read_fail")
            if s["op"] == "external":
                seen.add("external_clear" if s["arg"] == 0 else "external_value")
            if s["op"] == "write":
                seen.add("write_empty" if s["arg"] == 1 else "write_value")
                if failed_publication and s["res"] == 0 and s["cur"] == s["arg"]:
                    seen.add("write_after_failure")
                    failed_publication = False
    return total, ops, seen


DIRECTED_REQUIRED = {
    "read_absent", "read_empty", "read_value", "write_bad0", "write_bad1", "write_fail", "read_fail",
    "external_clear", "external_value", "write_empty", "write_value", "write_after_failure",
}


# ---- gates ---------------------------------------------------------------------------

def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")
    if not (REPO / "vendor/raven/quint-odin/replay.odin").is_file():
        raise Gate("missing pinned vendor/raven sources")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_normal_builds(h):
    for mode in MODES:
        out = h.evidence / "bin" / f"pasteboard-{mode}.o"
        odin_build(h, f"normal-package-{mode}", "pasteboard", mode, out, None, "pasteboard", obj=True)
        binary = h.evidence / "bin" / f"consumer-normal-{mode}"
        odin_build(h, f"normal-consumer-{mode}", "pasteboard/consumer", mode, binary, None, "pasteboard/consumer")
        check_otool(h, binary, f"consumer-normal-{mode}")  # linked, never executed
    for entry, extra in (("pasteboard", []), ("pasteboard/consumer", ["--require", "pasteboard"])):
        h.run(
            "deps-" + entry.replace("/", "-"),
            [sys.executable, "-B", DEPS, entry, "--require", "text", "--forbid", "ime", "--forbid", "window",
             "--forbid", "bridge", "--forbid", "ui", *extra],
        )
    # The Raven home can be outside the checkout. Resolve both probes from
    # Harness.run's repository cwd, never by walking up from generated code.
    probe = h.evidence / "neg"
    source = probe / "main.odin"
    public = 'package main\n\nimport pb "gekko:pasteboard"\n\nmain :: proc() {\n\t_ = pb.write_text("")\n}\n'
    argv = ["odin", "build", probe, "-collection:gekko=.", "-vet", "-o:none"]
    source.write_text(public)
    h.run("positive-public-consumer", [*argv, f"-out:{probe}/public"])
    source.write_text(public.replace('write_text("")', 'acquire_board()'))
    out = h.run("negative-private-consumer", [*argv, f"-out:{probe}/private"], expect_fail=True)
    errors = [line.strip() for line in out.splitlines() if "Error:" in line]
    if (h.commands[-1]["exit"] != 1 or len(errors) != 1 or
            not errors[0].endswith("main.odin(6:6) Error: 'acquire_board' is not exported by 'pb'")):
        raise Gate("negative consumer did not fail with the specific private-visibility diagnostic")


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    (olean / "pasteboard").mkdir(parents=True)
    source = REPO / "pasteboard/Bounds.lean"
    digest = sha256(source)
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean))
    out = h.run("lean-prove", ["bin/raven", "lean", "prove", "pasteboard/Bounds.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.run("lean-olean", ["lean", "-DwarningAsError=true", "--root=.", "-o", olean / "pasteboard/Bounds.olean",
                         "pasteboard/Bounds.lean"], env=env)
    shutil.copyfile(REPO / "pasteboard/fixture/Eval.lean.tmpl", lean_dir / "Eval.lean")
    if sha256(source) != digest:
        raise Gate("Bounds.lean changed during proof")
    env_eval = dict(env, LEAN_PATH=str(olean))
    out = h.run("lean-eval", ["lean", "--run", lean_dir / "Eval.lean"], env=env_eval)
    rows = parse_rows(out, "lean")
    check_table_shape(rows, "lean")
    h.coverage["lean_rows"] = len(rows)
    return rows


def gate_quint(h):
    spec = "pasteboard/pasteboard.qnt"
    h.run("quint-typecheck", ["bin/raven", "quint", "check", spec])
    qdir = h.evidence / "quint"
    plans = (
        ("directed", ["--init", "init", "--step", "directedStep", "--max-samples", "1", "--n-traces", "1",
                      "--max-steps", str(DIRECTED_STEPS)], DIRECTED_SEED),
        ("random", ["--init", "init", "--step", "step", "--max-samples", str(RANDOM_TRACES), "--n-traces",
                    str(RANDOM_TRACES), "--max-steps", str(RANDOM_STEPS)], RANDOM_SEED),
    )
    result = {}
    for kind, args, seed in plans:
        (qdir / kind).mkdir()
        h.run(f"quint-run-{kind}", ["quint", "run", spec, "--backend", "rust", *args, "--invariant", "safe",
                                    "--seed", str(seed), "--out-itf", f"{qdir}/{kind}/{{seq}}.itf.json",
                                    "--verbosity", "1"], seed=seed)
        files = sorted(str(p) for p in (qdir / kind).glob("*.itf.json"))
        want = 1 if kind == "directed" else RANDOM_TRACES
        if len(files) != want:
            raise Gate(f"{kind}: {len(files)} traces, requested {want}")
        total, ops, seen = check_traces(files, kind == "directed")
        if kind == "directed":
            if total != DIRECTED_STEPS + 1 or not DIRECTED_REQUIRED <= seen:
                raise Gate(f"directed coverage incomplete: {sorted(DIRECTED_REQUIRED - seen)}, states {total}")
        else:
            nontrivial = sum(1 for f in files if len(load_trace(f)) >= 10)
            if nontrivial < RANDOM_TRACES // 2 or len(ops) < 5:
                raise Gate(f"random traces are trivial: {nontrivial} long traces, ops {sorted(ops)}")
        result[kind] = (files, total)
        h.coverage[f"{kind}_traces"] = len(files)
        h.coverage[f"{kind}_states"] = total
    return result


def write_negative_traces(h, directed_file):
    base = json.loads(Path(directed_file).read_text())
    ndir = h.evidence / "quint" / "negative"
    ndir.mkdir(exist_ok=True)
    cases = {}

    def variant(name, mutate, expect):
        data = json.loads(json.dumps(base))
        mutate(data)
        path = ndir / f"{name}.itf.json"
        path.write_text(json.dumps(data))
        cases[name] = (str(path), expect)

    def first(data, op):
        return next(i for i, s in enumerate(data["states"]) if s["op"] == op)

    def column(data):
        i = first(data, "read")
        data["states"][i]["rdata"] = {"#bigint": "4"}

    variant("column", column, "field rdata")
    variant("unknown", lambda d: d["states"][2].__setitem__("op", "bogus"), "action bogus")
    variant("empty", lambda d: d.__setitem__("states", []), "missing states")
    variant("no-init", lambda d: d["states"].pop(0), "invalid row selector 0")
    variant("bad-initial", lambda d: d["states"][0].__setitem__("cur", {"#bigint": "3"}), "field cur")
    short = ndir / "malformed.itf.json"
    short.write_text('{"states": [')
    cases["malformed"] = (str(short), "")
    return cases


def run_native(h, stage, mode, lean_rows):
    exe = h.evidence / "bin" / f"native-{mode}"
    odin_build(h, f"native-build-{mode}", stage.pkg / "native", mode, exe, stage, "pasteboard/native", extras=["ime"])
    out = h.run(f"native-run-{mode}", [exe], mode=mode)
    check_native_output(out, f"native-{mode}")
    problems = compare_measured(lean_rows, parse_rows(out, f"native-{mode}"), f"native-{mode}")
    if problems:
        raise Gate(f"Lean and the measured native rows differ in {mode}: {problems}")
    h.coverage[f"measured_rows_{mode}"] = len(BALANCE_ROWS) + len(PUBLISH_ROWS)
    check_otool(h, exe, f"native-{mode}")


def check_native_output(out, label):
    cases = re.findall(r"^CASE (\w+) (PASS|FAIL)$", out, re.M)
    if [c for c, _ in cases] != CASE_NAMES or any(r != "PASS" for _, r in cases):
        raise Gate(f"{label}: case list/results {cases}")
    c = re.search(r"^CHURN iterations=(\d+) bytes=(\d+) growth=(-?\d+) limit=(\d+) retain_delta=(-?\d+)$", out, re.M)
    if not c:
        raise Gate(f"{label}: no ownership churn evidence")
    iterations, size, growth, limit, retain_delta = map(int, c.groups())
    if iterations < 1000 or size < 4096 or growth >= limit or limit * 2 > iterations * size or retain_delta != 0:
        raise Gate(f"{label}: ownership churn evidence {c.group(0)}")
    m = re.search(r"^NATIVE cases=(\d+) failures=(\d+) boards=(\d+) released=(\d+) allocations=(\d+) frees=(\d+) outstanding=(\d+) code=(\d+)$", out, re.M)
    if not m:
        raise Gate(f"{label}: no summary line")
    cases_n, failures, boards, released, allocs, frees, outstanding, code = map(int, m.groups())
    if cases_n != len(CASE_NAMES) or failures or boards != released or boards < len(CASE_NAMES) - 1 \
            or outstanding or code or allocs == 0 or frees == 0:
        raise Gate(f"{label}: summary {m.group(0)}")


def run_consumer(h, stage, mode):
    exe = h.evidence / "bin" / f"consumer-staged-{mode}"
    odin_build(h, f"consumer-build-{mode}", stage.pkg / "consumer", mode, exe, stage, "pasteboard/consumer")
    out = h.run(f"consumer-run-{mode}", [exe], mode=mode)
    m = re.search(r"^CONSUMER allocations=(\d+) frees=(\d+) outstanding=(\d+) code=(\d+)$", out, re.M)
    if not m or int(m.group(1)) == 0 or int(m.group(2)) == 0 or m.group(3) != "0" or m.group(4) != "0":
        raise Gate(f"consumer-{mode}: allocator evidence {m.group(0) if m else None}")
    check_otool(h, exe, f"consumer-staged-{mode}")


def run_compare(h, stage, mode, label=None):
    label = label or f"compare-{mode}"
    exe = h.evidence / "bin" / label
    odin_build(h, f"{label}-build", stage.pkg / "compare", mode, exe, stage, "pasteboard/compare")
    out = h.run(f"{label}-run", [exe], mode=mode)
    rows = parse_rows(out, label)
    m = re.search(r"^ROWS total=(\d+)$", out, re.M)
    if not m or int(m.group(1)) != len(rows):
        raise Gate(f"{label}: positive execution marker missing")
    return rows


def run_replay(h, stage, mode, traces):
    exe = h.evidence / "bin" / f"replay-{mode}"
    odin_build(h, f"replay-build-{mode}", stage.pkg / "replay", mode, exe, stage, "pasteboard/replay",
               extras=["vendor/raven/quint-odin"], vet_packages="main,pasteboard")
    for kind, (files, total) in traces.items():
        out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode, seed=DIRECTED_SEED if kind == "directed" else RANDOM_SEED)
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+)$", out, re.M)
        if not m or int(m.group(1)) != len(files) or int(m.group(2)) != total:
            raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {total} steps, got {m.group(0) if m else None}")
        h.coverage[f"replayed_{kind}_{mode}"] = total
    for name, (path, expect) in h.negative.items():
        out = h.run(f"replay-negative-{name}-{mode}", [exe, path], mode=mode, expect_fail=True)
        if expect and expect not in out:
            raise Gate(f"replay-negative-{name}-{mode}: expected diagnostic {expect!r}")


# mutant: (the one measured row it changes, a column of it, the faulty value)
MEASURED_MUTANTS = {
    "short-unfreed": (("balance", "case=5"), "freed", 0),
    "invalid-unfreed": (("balance", "case=6"), "freed", 0),
    "publish-ignored": (("publish", "step=1"), "err", 0),
}


def gate_mutations(h, lean_rows):
    mutants = (
        ("strict-cap", "pasteboard/pasteboard.odin",
         "return n <= u64(text.MAX_TEXT_BYTES)", "return n < u64(text.MAX_TEXT_BYTES)"),
        ("empty-as-absent", "pasteboard/pasteboard.odin",
         "return .Empty if n == 0 else .Go", "return .Absent if n == 0 else .Go"),
        ("leaked-retain", "pasteboard/pasteboard.odin",
         '\tintrinsics.objc_send(^NS.Object, nsdata, "retain")\n\tdefer release(nsdata)\n',
         '\tintrinsics.objc_send(^NS.Object, nsdata, "retain")\n'),
        # The replacement must be nonempty: verify_stage restores edits by reversing them.
        ("leaked-data", "pasteboard/pasteboard.odin",
         "\tdefer release(data)\n", "\t// mutant: the data object is never released\n"),
        ("short-unfreed", "pasteboard/pasteboard.odin",
         "\t\tif raw_data(buf) != nil {\n\t\t\truntime.mem_free_with_size(raw_data(buf), len(buf), allocator)\n\t\t}\n",
         "\t\t// mutant: the rejected block is never freed\n"),
        ("invalid-unfreed", "pasteboard/pasteboard.odin",
         "s != .Go {\n\t\truntime.mem_free_with_size(raw_data(buf), len(buf), allocator)\n",
         "s != .Go {\n\t\t// mutant: the invalid block is never freed\n"),
        ("publish-ignored", "pasteboard/pasteboard.odin",
         "if !pb_set_data(board, data, typ) {\n\t\treturn .Native\n",
         "if !pb_set_data(board, data, typ) {\n\t\treturn .None\n"),
    )
    killed = 0
    for name, rel, old, new in mutants:
        stage = build_stage(h, f"mutant-{name}", (rel, old, new))
        if name == "strict-cap":
            rows = run_compare(h, stage, "none", label=f"mutant-{name}-compare")
            problems = compare_tables(lean_rows, rows, name)
            hit = [p for p in problems if p[0] == ("cap", "n=16777216")]
            if not hit:
                raise Gate("strict-cap mutant was not killed by the exact cap comparison")
        elif name in MEASURED_MUTANTS:
            # The classifier table cannot see these three: it must still agree.
            if compare_tables(lean_rows, run_compare(h, stage, "none", label=f"mutant-{name}-compare"), name):
                raise Gate(f"{name}: the classifier comparison was expected to miss this fault")
            exe = h.evidence / "bin" / f"mutant-{name}-native"
            odin_build(h, f"mutant-{name}-build", stage.pkg / "native", "none", exe, stage,
                       "pasteboard/native", extras=["ime"])
            out = h.run(f"mutant-{name}-run", [exe], mode="none", expect_fail=True)
            key, column, value = MEASURED_MUTANTS[name]
            problems = compare_measured(lean_rows, parse_rows(out, name), name)
            if "NATIVE cases=" not in out or [p[0] for p in problems] != [key] or problems[0][2][column] != value:
                raise Gate(f"{name} mutant: expected only row {key} with {column}={value}, got {problems}")
            case = "failed_publication" if key[0] == "publish" else "read_balance"
            if f"CASE {case} FAIL" not in out:
                raise Gate(f"{name} mutant: the {case} case did not fail")
        else:
            exe = h.evidence / "bin" / f"mutant-{name}-native"
            odin_build(h, f"mutant-{name}-build", stage.pkg / "native", "none", exe, stage,
                       "pasteboard/native", extras=["ime"])
            out = h.run(f"mutant-{name}-run", [exe], mode="none", expect_fail=True)
            if "NATIVE cases=" not in out:
                raise Gate(f"{name} mutant did not reach the native summary")
            if name == "empty-as-absent":
                if "CASE empty_and_values FAIL" not in out or "FAIL empty_and_values: present empty" not in out:
                    raise Gate("empty-as-absent mutant was not killed by the present-empty assertion")
            elif "CASE ownership_churn FAIL" not in out or "FAIL ownership_churn: peak RSS grew" not in out:
                raise Gate(f"{name} mutant was not killed by the independent ownership churn case")
        killed += 1
    h.coverage["mutants_killed"] = killed


def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = {rel: sha256(REPO / rel) for rel in FILES + sorted(TEMPLATES.values()) + ["pasteboard/Bounds.lean",
                                                                                       "pasteboard/pasteboard.qnt"]}
        gate_tools(h)
        check_hygiene(h)
        gate_normal_builds(h)
        lean_rows = gate_proof(h)
        traces = gate_quint(h)
        h.negative = write_negative_traces(h, traces["directed"][0][0])
        base = build_stage(h, "base")
        for mode in MODES:
            odin_build(h, f"unit-{mode}", stage_pkg(base), mode, h.evidence / "bin" / f"unit-{mode}", base,
                       "pasteboard", test=True)
        for mode in MODES:
            # The unit run output is checked from the build+run log of `odin test`.
            log = [c for c in h.commands if c["name"] == f"unit-{mode}"][-1]["log"]
            m = re.search(r"Finished (\d+) tests?", Path(log).read_text())
            if not m or int(m.group(1)) != UNIT_TESTS:
                raise Gate(f"unit-{mode}: expected {UNIT_TESTS} tests, saw {m.group(0) if m else None}")
            if re.search(r"(?i)memory leak|bad free|incorrect free|\bfailed\b", Path(log).read_text()):
                raise Gate(f"unit-{mode}: memory or failure diagnostics in {log}")
            h.coverage[f"unit_tests_{mode}"] = UNIT_TESTS
            run_native(h, base, mode, lean_rows)
            run_consumer(h, base, mode)
            rows = run_compare(h, base, mode)
            check_table_shape(rows, f"odin-{mode}", measured=False)
            problems = compare_tables(lean_rows, rows, mode)
            if problems:
                raise Gate(f"Lean and Odin tables differ in {mode}: {problems[:3]}")
            h.coverage[f"compared_rows_{mode}"] = len(rows)
            run_replay(h, base, mode, traces)
        gate_mutations(h, lean_rows)
        for rel, digest in pinned.items():
            if sha256(REPO / rel) != digest:
                raise Gate(f"{rel} changed while the gate ran (mutants must stay in staged copies)")
        h.coverage["pinned_sources"] = len(pinned)
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            h.finish(ok, error)
            print(f"evidence: {h.evidence}")
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def stage_pkg(stage):
    return stage.pkg


if __name__ == "__main__":
    sys.exit(main())
