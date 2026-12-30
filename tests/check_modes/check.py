"""Only the release setting may compile an optimized check.

Usage: check.py [--root DIR] [--list]

Reads mise.toml, the shell files and every Python file outside vendor, .agents and
tests/check_modes. Compiles nothing. Every failure names a rule (R1 to R12) and a task or
file:line. R12 requires the fatal bad-memory define on every `odin test` in mise.toml.
ALLOWED lists the literals that stay, with their exact number per file.

R6 finds literal text only: a flag assembled from pieces gets past it, and review has to
catch that.
"""

import argparse
import ast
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
HELPER = "scripts/check_modes.py"
EXEMPT = "tests/check_modes/"
# These name the variable: the runner forwards it, and its tests set it.
READERS = ("scripts/check_runner.py", "tests/check_runner/")
RELEASE_TASK = {"env": {VARIABLE: "1", "RAVEN_VERIFY_FRESH": "1"}, "run": "mise run test"}
OPTIMIZED = re.compile(r"(?<![\w-])speed(?![\w])|-o:size|-o:aggressive")
OPTIMIZED_TEXT = re.compile(r"-o:(speed|size|aggressive)")
SELECT_SHELL = re.compile(r"check_modes\.py select [\w.-]+ [\w.-]+")
ASSIGNMENT = re.compile(
    r"(\w+)=\$\(python3 -B scripts/check_modes\.py (modes|extra|binary|describe|select [\w.-]+ [\w.-]+)\) \|\| exit 2")
LOOP = re.compile(r"\bfor (\w+) in ([^;\n]*?)\s*(?:;|$)", re.MULTILINE)
# One `odin test` command up to the end of its shell statement.
ODIN_TEST = re.compile(r"(?:^|[\s;&|(])odin test [^;&|\n]*")
BAD_MEMORY = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
ODIN = re.compile(r"(?:^|[\s;&|(])odin (build|test|run|check) +(\"[^\"]*\"|\S+)")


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
    if VARIABLE in text:
        report.fail("R8", where, f"only the helper reads {VARIABLE}")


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


def tasks(report, root):
    data = tomllib.loads((root / "mise.toml").read_text())
    all_tasks = data.get("tasks", {})
    if VARIABLE in data.get("env", {}):
        report.fail("R8", "mise.toml [env]", f"sets {VARIABLE}")
    for name, task in all_tasks.items():
        scripts = run_lines(task)
        if name != "test:release" and VARIABLE in task.get("env", {}):
            report.fail("R8", name, f"sets {VARIABLE}")
        if name not in BENCHMARKS:
            for script in scripts:
                for line in optimized_lines(script):
                    report.fail("R1", name, f"optimized build outside the helper: {line[:100]}")
                shell(report, name, script)
        for script in scripts:
            for _, line in code_lines(script):
                for command in ODIN_TEST.findall(line):
                    if BAD_MEMORY not in command.split():
                        report.fail("R12", name, f"test without {BAD_MEMORY}: {command.strip()[:100]}")
        uses_extra = any(m.group(2) == "extra" for s in scripts for m in ASSIGNMENT.finditer(s))
        if uses_extra and not any(unconditional_odin(s) for s in scripts):
            report.fail("R5", name, "uses extra but has no unconditional odin command")
    for name in INLINE_BENCHMARKS:
        builds = sum(line.count("-o:speed") for s in run_lines(all_tasks.get(name, {})) for _, line in code_lines(s))
        if builds != 1:
            report.fail("R2", name, f"expected exactly one -o:speed build, found {builds}")
    for name, task in all_tasks.items():
        if not (name == "test" or name.startswith(CHECK_PREFIXES[0] + ":") or name.startswith(CHECK_PREFIXES[1:])):
            continue
        if name == "test:release":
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
        if node.value == VARIABLE and not name.startswith(READERS):
            report.fail("R8", f"{name}:{node.lineno}", f"only the helper reads {VARIABLE}")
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


def check(root):
    """(failures, counts) for the tree at root."""
    report = Report()
    all_tasks = tasks(report, root)
    commands, flagless, users = 0, 0, 0
    scripts = [(name, s) for name, task in all_tasks.items() for s in run_lines(task)]
    users += any("check_modes.py" in s for _, s in scripts)
    for name in files(root):
        if name == HELPER or name.startswith(EXEMPT):
            continue
        if name.endswith(".sh"):
            text = (root / name).read_text()
            shell(report, name, text)
            allow(report, "R7", name, [(name, line) for line in optimized_lines(text)])
            users += "check_modes.py" in text
            scripts.append((name, text))
        elif name.endswith(".py"):
            text = (root / name).read_text()
            try:
                tree = ast.parse(text, name)
            except SyntaxError as error:
                report.fail("R6", name, f"cannot be parsed: {error}")
                continue
            python(report, name, tree)
            users += bool(re.search(r"^\s*import check_modes\b", text, re.MULTILINE))
    present = set(files(root))
    for name in ALLOWED:
        if name not in present:
            report.fail("R7" if name.endswith(".sh") else "R6", name, "listed in ALLOWED and not found")
    for name in RELEASE_ONLY:
        if name not in present or not guarded(ast.parse((root / name).read_text(), name)):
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
        found[name] = {"extra": pair[1:] if release else [], "binary": chosen[-1:]}.get(words[0], chosen)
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
