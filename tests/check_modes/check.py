"""Only the release setting may compile an optimized check.

Usage: check.py [--root DIR] [--list]

Reads mise.toml, the shell files and every Python file outside vendor, .agents and
tests/check_modes. Compiles nothing. Every failure names a rule (R1 to R18) and a task or
file:line. R12 requires the fatal bad-memory define on every `odin test` in mise.toml.
ALLOWED lists the literals that stay, with their exact number per file.

R6 finds literal text only: a flag assembled from pieces gets past it, and review has to
catch that.
"""

import argparse
import ast
from functools import lru_cache
from hashlib import sha256
from pathlib import Path
import re
import subprocess
import sys
import tomllib

# A user starts these benchmarks; no check depends on them. They keep their optimized builds.
BENCHMARKS = ("bench:composite", "bench:interleave", "bench:quads", "bench:quad-pair")
# Benchmarks whose optimized build is written in mise.toml: exactly one each.
INLINE_BENCHMARKS = ("bench:composite", "bench:interleave")
# The entries of the verifiers that refuse to run outside the release check.
RELEASE_ONLY = tuple(f"pixel_buffer/{name}/check.py" for name in ("region", "optimization", "pass"))
BENCH = "benchmark"
ONLY = "release-only verifier or its modules"
DATA = "test data"
# file: (number of optimized-mode literals that stay, reason). The number must match exactly.
ALLOWED = {
    "bench/quads/compare.sh": (1, BENCH),
    "bench/quads/paired.py": (1, BENCH),
    "layout/check.py": (3, BENCH),
    "pixel_buffer/check.py": (1, BENCH),
    "pixel_buffer/optimization/check_benchmark.py": (1, ONLY),
    "pixel_buffer/optimization/check_common.py": (2, ONLY),
    "pixel_buffer/optimization/check_native.py": (3, ONLY),
    "pixel_buffer/optimization/check_traces.py": (4, ONLY),
    "pixel_buffer/optimization/check_vectors.py": (2, ONLY),
    "pixel_buffer/optimization/test_native.py": (4, DATA),
    "pixel_buffer/pass/check.py": (7, ONLY),
    "pixel_buffer/pass/region_evidence.py": (1, ONLY),
    "pixel_buffer/pass/test_check.py": (1, DATA),
    "pixel_buffer/pass/test_stages.py": (4, DATA),
    "pixel_buffer/region/check.py": (3, ONLY),
    "pixel_buffer/region/check_benchmark.py": (1, ONLY),
    "pixel_buffer/region/check_native.py": (2, ONLY),
    "pixel_buffer/region/check_vectors.py": (2, ONLY),
    "scene_paint/check.py": (2, BENCH),
    "scene_paint/test_check_smoke.py": (1, DATA),
    "text/emphasis/check.py": (1, BENCH),
    "text/sweep/check.py": (2, BENCH),
}
CHECK_PREFIXES = ("test", "verify:", "parity:", "smoke:", "live:", "build:check-")
VARIABLE = "ODIN_CHECK_RELEASE"
CONTROLS_VARIABLE = "ODIN_CHECK_CONTROLS"
VARIABLES = (VARIABLE, CONTROLS_VARIABLE)
HELPER = "scripts/check_modes.py"
EXEMPT = "tests/check_modes/"
# These name the variable: the runner forwards it, and its tests set it.
READERS = ("scripts/check_runner.py", "tests/check_runner/")
CONTROL_TASK = {"description": "Run the whole suite with every fault control",
                "env": {CONTROLS_VARIABLE: "1"}, "run": "mise run test"}
RELEASE_TASK = {"env": {VARIABLE: "1", "RAVEN_VERIFY_FRESH": "1"}, "run": "mise run test"}
OPTIMIZED = re.compile(r"(?<![\w-])speed(?![\w])|-o:size|-o:aggressive")
OPTIMIZED_TEXT = re.compile(r"-o:(speed|size|aggressive)")
SELECT_SHELL = re.compile(r"check_modes\.py select [\w.-]+ [\w.-]+")
ASSIGNMENT = re.compile(
    r"(\w+)=\$\(python3 -B scripts/check_modes\.py (modes|extra|binary|describe|controls|select [\w.-]+ [\w.-]+)\) \|\| exit 2")
LOOP = re.compile(r"\bfor (\w+) in ([^;\n]*?)\s*(?:;|$)", re.MULTILINE)
# One `odin test` command up to the end of its shell statement.
ODIN_TEST = re.compile(r"(?:^|[\s;&|(])odin test [^;&|\n]*")
BAD_MEMORY = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
ODIN = re.compile(r"(?:^|[\s;&|(])odin (build|test|run|check) +(\"[^\"]*\"|\S+)")


GATES = {
    name: 1 for name in (
        "atlas/check.py", "gputest/check.py", "image_codec/check.py", "images/check.py", "layout/check.py",
        "pasteboard/check.py", "pixel_buffer/check.py", "pixel_buffer/pass/lifetime/verify.py",
        "pixel_buffer/pass/lifetime/verify_traces.py", "pixel_buffer/pass/stalls/test_audit.py",
        "popup/check.py", "projected/controls.py", "quad_store/check.py", "region_blur/check.py",
        "scripts/check_atomic_access.py",
        "scene_paint/check.py", "status_item/check.py", "surface/check.py", "tests/check_runner/check.py",
        "tests/close_request/check.py", "tests/command_keys/check.py", "tests/consumer_gaps/check.py", "tests/dialogs/check.py",
        "tests/full_screen/check.py",
        "tests/draw_helpers/check.py", "tests/file_sheet/check.py", "tests/gekko_ax/check.py",
        "tests/gekko_input/check.py", "tests/gekko_side/check.py", "tests/geometry_startup/check.py",
        "tests/ime_answers/check.py", "tests/motion/check.py", "tests/nested_svg/check.py", "tests/resident_unattended/check.py",
        "tests/resident_window/check.py", "tests/rest_gekko/check.py", "tests/surface_region/check.py",
        "tests/svg_image/check.py", "tests/text_panes/check.py", "tests/unattended_status_item/check.py",
        "tests/unattended_window/check.py", "text/boundaries/check.py", "text/emphasis/check.py",
        "text_field/check.py", "window/backdrop/controls.py", "window/fixture/controls.py",
        "window/retirement/controls.py",
    )
}
GATES.update({"tests/fault_controls/test_fault_controls.py": 5, "tests/raven_output/test_output.py": 2,
              "tests/formal_part/test_formal_part.py": 1, "tests/odin_build/test_odin_build.py": 1})
FORMAL_CALLS = {
    "scene_paint/check.py": (2, "mutated copy and its staged baseline"),
    "status_item/check.py": (1, "mutated copy"),
    "tests/dialogs/check.py": (1, "mutated copy"),
    "tests/file_sheet/check.py": (2, "mutated copies"),
    "tests/resident_unattended/check.py": (1, "mutated copy"),
    "tests/resident_window/check.py": (2, "mutated copy and its staged baseline"),
    "tests/unattended_window/check.py": (1, "mutated copy"),
    "text/emphasis/check.py": (2, "mutated copy and its staged baseline"),
    **{f".riela/workflows/{workflow}/verify.py": (2, "Riela proof gate") for workflow in (
        "caret-boundaries", "copy-stalls", "projected-pass", "window-backdrop", "window-fixture", "window-retirement",
    )},
}
# Standalone diagnostics and test fixtures that do not invoke these checks in the suite.
FORMAL_FIXTURES = {
    **{f".riela/workflows/{workflow}/test_verify.py": (2, "stub command expectations") for workflow in (
         "projected-pass", "window-backdrop", "window-fixture", "window-retirement",
    )},
    ".riela/workflows/caret-boundaries/test_verify.py": (8, "stub command expectations"),
    "tests/driver_controls/test_drivers.py": (2, "stub command expectations"),
    "pixel_buffer/optimization/check_mutations.py": (1, "standalone optimization diagnostic"),
    "pixel_buffer/optimization/check_traces.py": (1, "standalone optimization diagnostic"),
    "pixel_buffer/optimization/check_vectors.py": (1, "standalone optimization diagnostic"),
    "pixel_buffer/optimization/test_mutations.py": (1, "stub command expectations"),
    "pixel_buffer/pass/check.py": (2, "standalone pass diagnostic"),
    **{f"pixel_buffer/pass/lifetime/verify_{name}.py": (1, "standalone lifetime diagnostic") for name in (
        "dual", "pool", "scoped", "scoped_dual",
    )},
    "pixel_buffer/region/check_traces.py": (1, "standalone region diagnostic"),
    "pixel_buffer/region/check_vectors.py": (1, "standalone region diagnostic"),
}
FORMAL_COMMANDS = {("lean", "prove"), ("quint", "check")}
PRIVATE_WORKERS = {"ThreadPoolExecutor", "BoundedSemaphore", "max_workers"}


def driver_rules(report, name, tree):
    gates, formal = 0, 0
    modules = {"check_modes"}
    for statement in tree.body:
        if isinstance(statement, ast.Import):
            modules.update(alias.asname for alias in statement.names if alias.name == "check_modes" and alias.asname)
        if isinstance(statement, ast.ImportFrom) and statement.module == "check_modes":
            if any(alias.name == "controls" for alias in statement.names) and name != "scripts/fault_controls.py":
                report.fail("R13", f"{name}:{statement.lineno}", "import fault_controls to run controls")
    for node in ast.walk(tree):
        if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
            if node.value.id in modules and node.attr == "controls" and name != "scripts/fault_controls.py":
                if name != "tests/fault_controls/test_fault_controls.py":
                    report.fail("R13", f"{name}:{node.lineno}", "controls must go through fault_controls.gate")
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
            function = node.func
            if isinstance(function.value, ast.Name) and function.value.id == "fault_controls" and function.attr == "gate":
                gates += 1
        if isinstance(node, (ast.List, ast.Tuple)):
            values = [item.value if isinstance(item, ast.Constant) else None for item in node.elts]
            if any(isinstance(a, str) and isinstance(b, str) and (a, b) in FORMAL_COMMANDS
                   for a, b in zip(values, values[1:])):
                formal += 1
        worker_name = None
        if isinstance(node, ast.Name):
            worker_name = node.id
        elif isinstance(node, ast.Attribute):
            worker_name = node.attr
        elif isinstance(node, ast.alias):
            worker_name = node.name
        elif isinstance(node, ast.keyword):
            worker_name = node.arg
        if worker_name in PRIVATE_WORKERS:
            report.fail("R15", f"{name}:{node.lineno}", f"{worker_name} bypasses the shared slot limit")
    if gates != GATES.get(name, 0):
        report.fail("R13", name, f"{gates} calls to fault_controls.gate, expected {GATES.get(name, 0)}")
    count, reason = FORMAL_CALLS.get(name, FORMAL_FIXTURES.get(name, (0, "covered by verify:formal")))
    if formal != count:
        report.fail("R14", name, f"{formal} formal calls, expected {count} ({reason})")


class Sources:
    """An inventory snapshot. A rejection fixture refreshes only the file it replaces."""

    def __init__(self, root):
        self.root = root
        self.names = files(root)
        self.text = {}
        for name in {"mise.toml", *(n for n in self.names if n.endswith((".py", ".sh")))}:
            self.refresh(name)

    def refresh(self, name):
        self.text[name] = (self.root / name).read_text()


@lru_cache(maxsize=2048)
def parsed_findings(name, digest, text):
    report = Report()
    try:
        tree = ast.parse(text, name)
    except SyntaxError as error:
        report.fail("R6", name, f"cannot be parsed: {error}")
        return tuple(report.failures), False
    python(report, name, tree)
    driver_rules(report, name, tree)
    return tuple(report.failures), guarded(tree) if name in RELEASE_ONLY else False



def files(root):
    """Tracked files and new files git does not ignore. A plain directory is walked."""
    if (root / ".git").exists():
        listed = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "-co", "--exclude-standard"],
                                check=True, capture_output=True).stdout.decode().split("\0")
    else:
        listed = [p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()]
    return sorted(n for n in listed if n and not n.startswith(("vendor/", ".raven/", ".agents/")) and (root / n).is_file())


def run_lines(task):
    run = task.get("run", [])
    return [run] if isinstance(run, str) else list(run)


def code_lines(script):
    """(line offset, text) of the non-comment lines."""
    return [(i, line) for i, line in enumerate(script.split("\n")) if not line.lstrip().startswith("#")]


def depends(task):
    value = task.get("depends", [])
    return [value] if isinstance(value, str) else [v.split()[0] for v in value]


def requested(task):
    text = "\n".join(line for script in run_lines(task) for _, line in code_lines(script))
    return depends(task) + re.findall(r"mise run (?:--?\S+(?: \d+)? )*([\w:.-]+)", text)


class Report:
    def __init__(self):
        self.failures = []

    def fail(self, rule, where, what):
        self.failures.append(f"{rule} {where}: {what}")


def optimized_lines(script):
    return [line.strip() for _, line in code_lines(script) if OPTIMIZED.search(SELECT_SHELL.sub("", line))]


def allow(report, rule, where, found):
    """Fail unless the file holds exactly the literals ALLOWED records for it."""
    expected, reason = ALLOWED.get(where, (0, None))
    if reason is None:
        for at, what in found:
            report.fail(rule, at, f"optimized mode outside the helper: {what[:100]}")
    elif len(found) != expected:
        report.fail(rule, where, f"{len(found)} optimized literals, ALLOWED records {expected} ({reason}) "
                                 f"at {', '.join(at for at, _ in found)}")


def shell(report, where, script):
    """R4 and R8 for one script."""
    text = "\n".join(line for _, line in code_lines(script))
    if "check_modes.py" in ASSIGNMENT.sub("", text):
        report.fail("R4", where, "a check_modes.py call is not name=$(...) || exit 2")
    assigned = [(m.start(), m.group(1)) for m in ASSIGNMENT.finditer(text)]
    for loop in LOOP.finditer(text):
        for name in re.findall(r"\$\{?(modes|extra)\b", loop.group(2)):
            if not any(at < loop.start() and var == name for at, var in assigned):
                report.fail("R4", where, f"loop over ${name} with no assignment before it")
    for variable in VARIABLES:
        if variable in text:
            report.fail("R8", where, f"only the helper reads {variable}")


def unconditional_odin(script):
    """True when some odin command is outside every `for ... in $extra` loop."""
    depth = []
    for _, line in code_lines(script):
        for part in line.split(";"):
            word = part.strip()
            if re.match(r"for \w+ in ", word):
                depth.append("$extra" in word)
            if not any(depth) and ODIN.search(" " + word.removeprefix("do ")):
                return True
            if word == "done" or word.startswith("done "):
                if depth:
                    depth.pop()
    return False


def bad_memory(report, name, scripts):
    for script in scripts:
        for _, line in code_lines(script):
            for command in ODIN_TEST.findall(line):
                if BAD_MEMORY not in command.split():
                    report.fail("R12", name, f"test without {BAD_MEMORY}: {command.strip()[:100]}")


def order_rules(report, text, all_tasks):
    current = None
    lines = text.splitlines()
    for index, line in enumerate(lines):
        match = re.fullmatch(r'\[tasks\.(?:"([^"]+)"|([\w-]+))\]', line.strip())
        if match:
            current = match[1] or match[2]
        if current in all_tasks and re.match(r"^\s*wait_for\s*=", line):
            prior = lines[index - 1] if index else ""
            waiting = all_tasks[current].get("wait_for", [])
            if len([waiting] if isinstance(waiting, str) else waiting) > 3 or not prior.lstrip().startswith("#"):
                report.fail("R16", current, "wait_for needs a preceding reason and may name at most three tasks")


def raven_rules(report, all_tasks):
    if all_tasks.get("verify:formal", {}).get("run") != "bin/raven verify":
        report.fail("R18", "verify:formal", "run must be exactly bin/raven verify")
    seen, pending = set(), ["test"]
    while pending:
        name = pending.pop()
        if name in seen:
            continue
        seen.add(name)
        task = all_tasks.get(name, {})
        pending.extend(requested(task))
        if name == "build:raven":
            continue
        for script in run_lines(task):
            for _, line in code_lines(script):
                for command in ODIN.finditer(line):
                    if command.group(1) not in ("build", "test"):
                        continue
                    prefix = line[:command.start()].rstrip()
                    if not re.search(r"(?:^|\s)bin/raven builds$", prefix):
                        report.fail("R17", name, f"direct {command.group(1)}: {line.strip()}")
                    elif "build:raven" not in depends(task):
                        report.fail("R17", name, "inline Raven build or test requires build:raven")


def tasks(report, text):
    data = tomllib.loads(text)
    all_tasks = data.get("tasks", {})
    for variable in VARIABLES:
        if variable in data.get("env", {}):
            report.fail("R8", "mise.toml [env]", f"sets {variable}")
    for name, task in all_tasks.items():
        scripts = run_lines(task)
        for allowed, variable in zip(("test:release", "test:controls"), VARIABLES):
            if name != allowed and variable in task.get("env", {}):
                report.fail("R8", name, f"sets {variable}")
        if name not in BENCHMARKS:
            for script in scripts:
                for line in optimized_lines(script):
                    if name == "build:raven" and "odin build vendor/raven/cli " in line:
                        line = line.replace("-o:size", "", 1)
                        if not OPTIMIZED.search(line):
                            continue
                    report.fail("R1", name, f"optimized build outside the helper: {line[:100]}")
                shell(report, name, script)
        bad_memory(report, name, scripts)
        for script in scripts:
            if re.search(r"\b(?:lean prove|quint check)\b", script):
                report.fail("R14", name, "tracked proofs and model checks go through verify:formal")
        uses_extra = any(m.group(2) == "extra" for s in scripts for m in ASSIGNMENT.finditer(s))
        if uses_extra and not any(unconditional_odin(s) for s in scripts):
            report.fail("R5", name, "uses extra but has no unconditional odin command")
    raven_build = run_lines(all_tasks.get("build:raven", {}))
    size_flags = sum(line.count("-o:size") for script in raven_build for _, line in code_lines(script)
                     if "odin build vendor/raven/cli " in line)
    other_size = sum(line.count("-o:size") for name, task in all_tasks.items() if name != "build:raven"
                     for script in run_lines(task) for _, line in code_lines(script))
    if other_size:
        report.fail("R1", "mise.toml", "only build:raven may request -o:size")
    if size_flags != 1:
        report.fail("R1", "build:raven", f"expected one -o:size Raven build, found {size_flags}")
    raven_rules(report, all_tasks)
    for name in INLINE_BENCHMARKS:
        builds = sum(line.count("-o:speed") for s in run_lines(all_tasks.get(name, {})) for _, line in code_lines(s))
        if builds != 1:
            report.fail("R2", name, f"expected exactly one -o:speed build, found {builds}")
    for name, task in all_tasks.items():
        if not (name == "test" or name.startswith(CHECK_PREFIXES[0] + ":") or name.startswith(CHECK_PREFIXES[1:])):
            continue
        if name in ("test:release", "test:controls"):
            continue
        seen, queue = {name}, [name]
        while queue:
            current = queue.pop()
            for wanted in requested(all_tasks.get(current, {})):
                if wanted in BENCHMARKS:
                    report.fail("R3", name, f"reaches the benchmark {wanted}")
                elif wanted not in seen:
                    seen.add(wanted)
                    queue.append(wanted)
    release = all_tasks.get("test:release", {})
    if {k: release.get(k) for k in ("env", "run")} != RELEASE_TASK or set(release) - {"env", "run", "description"}:
        report.fail("R9", "test:release", "must set exactly ODIN_CHECK_RELEASE=1 and RAVEN_VERIFY_FRESH=1 and run `mise run test`")
    if all_tasks.get("test:controls") != CONTROL_TASK:
        report.fail("R9", "test:controls", "must run test with only fault controls enabled")
    order_rules(report, text, all_tasks)
    if "verify:check-modes" not in depends(all_tasks.get("test", {})):
        report.fail("R9", "test", "does not depend on verify:check-modes")
    return all_tasks


def docstring_ids(tree):
    found = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant):
                found.add(id(first.value))
    return found


def is_select(node):
    return (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "select"
            and isinstance(node.func.value, ast.Name) and node.func.value.id == "check_modes")


def python(report, name, tree):
    """R6 and R8 for one Python file."""
    found = []
    ignored = docstring_ids(tree)
    for node in ast.walk(tree):
        if is_select(node):
            ignored.update(id(child) for argument in node.args for child in ast.walk(argument))
        elif isinstance(node, ast.Compare):
            ignored.update(id(child) for child in [node.left, *node.comparators])
            ignored.update(id(e) for c in node.comparators if isinstance(c, (ast.Tuple, ast.List, ast.Set))
                           for e in c.elts)
        elif isinstance(node, ast.Dict):
            ignored.update(id(key) for key in node.keys if key is not None)
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Constant) and isinstance(node.value, str)):
            continue
        if node.value in VARIABLES and not name.startswith(READERS):
            report.fail("R8", f"{name}:{node.lineno}", f"only the helper reads {node.value}")
        if id(node) not in ignored and (node.value == "speed" or OPTIMIZED_TEXT.search(node.value)):
            found.append((f"{name}:{node.lineno}", repr(node.value[:60])))
    allow(report, "R6", name, sorted(found, key=lambda hit: int(hit[0].rsplit(":", 1)[1])))


def guarded(tree):
    """True when the first statement under __main__ exits unless this is the release check."""
    for node in tree.body:
        if isinstance(node, ast.If) and ast.unparse(node.test) == "__name__ == '__main__'":
            first = node.body[0]
            return (isinstance(first, ast.If) and ast.unparse(first.test) == "not check_modes.release()"
                    and len(first.body) == 1 and ast.unparse(first.body[0]).startswith("sys.exit("))
    return False


def check(root, sources=None):
    """(failures, counts) for the tree at root."""
    if sources is None:
        sources = Sources(root)
    report = Report()
    all_tasks = tasks(report, sources.text["mise.toml"])
    commands, flagless, users = 0, 0, 0
    scripts = [(name, s) for name, task in all_tasks.items() for s in run_lines(task)]
    users += any("check_modes.py" in script for _, script in scripts)
    release_guards = set()
    for name in sources.names:
        if name == HELPER or name.startswith(EXEMPT):
            continue
        if name.endswith(".sh"):
            text = sources.text[name]
            shell(report, name, text)
            allow(report, "R7", name, [(name, line) for line in optimized_lines(text)])
            users += "check_modes.py" in text
            scripts.append((name, text))
        elif name.endswith(".py"):
            text = sources.text[name]
            findings, release_guard = parsed_findings(name, sha256(text.encode()).digest(), text)
            report.failures.extend(findings)
            if release_guard:
                release_guards.add(name)
            users += bool(re.search(r"^\s*import check_modes\b", text, re.MULTILINE))
    present = set(sources.names)
    for name in ALLOWED:
        if name not in present:
            report.fail("R7" if name.endswith(".sh") else "R6", name, "listed in ALLOWED and not found")
    for rule, entries in (("R13", GATES), ("R14", FORMAL_CALLS)):
        for name in sorted(set(entries) - present):
            report.fail(rule, name, "listed script is missing")
    for name in RELEASE_ONLY:
        if name not in release_guards:
            report.fail("R11", name, "does not stop first when this is not the release check")
    for _, script in scripts:
        for _, line in code_lines(script):
            found = len(ODIN.findall(line))
            commands += found
            if found and "-o:" not in line:
                flagless += found
    counts = {"tasks": len(all_tasks), "odin commands": commands, "helper users": users, "no mode flag": flagless}
    for key, floor in (("tasks", 55), ("odin commands", 20), ("helper users", 45)):
        if counts[key] < floor:
            report.fail("R10", "scan", f"saw {counts[key]} {key}, expected at least {floor}")
    return report.failures, counts


def assignments(script, release):
    """Variable name -> the words a check_modes.py assignment gives it in one setting."""
    found = {}
    for match in ASSIGNMENT.finditer(script):
        name, kind = match.groups()
        words = kind.split()
        pair = words[1:] if words[0] == "select" else ["none", "speed"]
        chosen = pair if release else pair[:1]
        found[name] = {"extra": pair[1:] if release else [], "binary": chosen[-1:], "controls": ["1"] if release else []}.get(words[0], chosen)
    return found


def expand(items, assigned):
    words = []
    for word in items.split():
        variable = re.fullmatch(r'"?\$\{?(\w+)\}?"?', word)
        words += assigned.get(variable.group(1), [word]) if variable else [word]
    return words


def modes_of(line, loops, assigned, script):
    """The modes of one command. A variable is read from the innermost loop that sets it, and
    inside a shell function, where no loop is open, from every loop over that name."""
    flag = re.search(r'-o:("?)\$?\{?([\w]+)\}?\1', line)
    if not flag:
        return ["-"]
    if "$" not in flag.group(0):
        return [flag.group(2)]
    name = flag.group(2)
    for loop_name, items in reversed(loops):
        if loop_name == name:
            return expand(items, assigned)
    if name in assigned:
        return assigned[name]
    words = [w for loop in LOOP.finditer(script) if loop.group(1) == name for w in expand(loop.group(2), assigned)]
    return list(dict.fromkeys(words)) or ["$" + name]


def listing(root):
    """One row per odin command in mise.toml and the shell files, with its modes."""
    all_tasks = tomllib.loads((root / "mise.toml").read_text())["tasks"]
    scripts = [(name, s) for name, task in all_tasks.items() for s in run_lines(task)]
    scripts += [(n, (root / n).read_text()) for n in files(root) if n.endswith(".sh")]
    rows = []
    for name, script in scripts:
        default, release = assignments(script, False), assignments(script, True)
        loops = []
        for _, line in code_lines(script):
            for part in line.split(";"):
                word = part.strip().removeprefix("do ")
                loop = re.fullmatch(r"for (\w+) in (.*)", word)
                if loop:
                    loops.append(loop.groups())
                for command in ODIN.finditer(" " + word):
                    # A command in a loop over nothing does not run.
                    off = any(not expand(items, default) for _, items in loops)
                    package = command.group(2).strip('"')
                    rows.append((name, command.group(1), package,
                                 [] if off else modes_of(word, loops, default, script),
                                 modes_of(word, loops, release, script)))
                if word == "done" or word.startswith("done "):
                    if loops:
                        loops.pop()
    return rows


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    if args.list:
        for name, verb, package, default, release in listing(args.root):
            print(f"{name}\t{verb}\t{package}\tdefault={','.join(default) or 'not run'}\trelease={','.join(release)}")
        return 0
    failures, counts = check(args.root)
    for failure in failures:
        print(failure)
    summary = ", ".join(f"{value} {key}" for key, value in counts.items())
    print(f"check-modes: {'FAIL ' + str(len(failures)) + ' findings' if failures else 'PASS'}: {summary}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
